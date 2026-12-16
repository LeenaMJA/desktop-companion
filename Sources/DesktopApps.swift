import AppKit
import Foundation

struct AppOpenPlan {
    let name: String
    let url: URL?
    let applicationURL: URL
    let bundleIdentifier: String
    fileprivate let canonicalApplicationURL: URL

    fileprivate init(name: String, url: URL?, applicationURL: URL, bundleIdentifier: String, canonicalApplicationURL: URL) {
        self.name = name
        self.url = url
        self.applicationURL = applicationURL
        self.bundleIdentifier = bundleIdentifier
        self.canonicalApplicationURL = canonicalApplicationURL
    }
}

@MainActor
enum DesktopApps {
    private struct AppCandidate {
        let title: String
        let names: Set<String>
        let url: URL
        let canonicalURL: URL
        let identifier: String

        init?(url: URL, runningName: String? = nil) {
            let url = url.standardizedFileURL
            guard url.isFileURL, url.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
                  let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier,
                  identifier != Bundle.main.bundleIdentifier, bundle.executableURL != nil else { return nil }

            let fileName = url.deletingPathExtension().lastPathComponent
            let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            let bundleName = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            let resolvedName = url.resolvingSymlinksInPath().deletingPathExtension().lastPathComponent
            self.title = [runningName, displayName, bundleName, resolvedName].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? fileName
            self.names = Set([runningName, displayName, bundleName, fileName].compactMap { $0 }.map(DesktopApps.normalizedName))
            self.url = url
            self.canonicalURL = url.resolvingSymlinksInPath()
            self.identifier = identifier
        }
    }

    private static let browserAliases: [String: String] = [
        "safari": "com.apple.Safari", "safari technology preview": "com.apple.SafariTechnologyPreview",
        "chrome": "com.google.Chrome", "google chrome": "com.google.Chrome",
        "chrome canary": "com.google.Chrome.canary", "chromium": "org.chromium.Chromium",
        "firefox": "org.mozilla.firefox", "firefox developer edition": "org.mozilla.firefoxdeveloperedition",
        "firefox nightly": "org.mozilla.nightly",
        "edge": "com.microsoft.edgemac", "microsoft edge": "com.microsoft.edgemac",
        "brave": "com.brave.Browser", "brave browser": "com.brave.Browser",
        "opera": "com.operasoftware.Opera", "vivaldi": "com.vivaldi.Vivaldi",
        "arc": "company.thebrowser.Browser", "orion": "com.kagi.kagimacOS"
    ]
    private static let defaultBrowserNames: Set<String> = ["browser", "default browser", "web browser"]
    private static let browserIDs = Set(browserAliases.values.map { $0.lowercased() })

    static func prepareOpen(name: String, url: String) throws -> AppOpenPlan {
        let key = try checkedAppName(name)
        let webURL = try checkedWebURL(url)
        let app = try resolve(name: key, explicitName: name.trimmingCharacters(in: .whitespacesAndNewlines))
        if webURL != nil, !defaultBrowserNames.contains(key), !browserIDs.contains(app.identifier.lowercased()) {
            throw DesktopAppError.webURLRequiresBrowser
        }
        return AppOpenPlan(name: app.title, url: webURL, applicationURL: app.url, bundleIdentifier: app.identifier,
                           canonicalApplicationURL: app.canonicalURL)
    }

    static func open(_ plan: AppOpenPlan) async throws -> String {
        try Task.checkCancellation()
        guard let app = AppCandidate(url: plan.applicationURL), app.identifier == plan.bundleIdentifier,
              app.canonicalURL == plan.canonicalApplicationURL else { throw DesktopAppError.appChanged }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.allowsRunningApplicationSubstitution = false
        let workspace = NSWorkspace.shared
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let complete: (NSRunningApplication?, Error?) -> Void = { opened, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if opened != nil {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: DesktopAppError.appDidNotOpen)
                }
            }
            if let page = plan.url {
                workspace.open([page], withApplicationAt: app.url, configuration: configuration, completionHandler: complete)
            } else {
                workspace.openApplication(at: app.url, configuration: configuration, completionHandler: complete)
            }
        }
        if let page = plan.url { return "Opened \(page.absoluteString) in \(plan.name)." }
        return "Opened \(plan.name)."
    }

    static func running(name: String) throws -> NSRunningApplication {
        let key = try checkedAppName(name)
        let workspace = NSWorkspace.shared
        let resolvedID = defaultBrowserNames.contains(key) ? try resolve(name: key).identifier : browserAliases[key]
        let matches = workspace.runningApplications.filter { app in
            guard !app.isTerminated, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  let id = app.bundleIdentifier, let url = app.bundleURL,
                  let candidate = AppCandidate(url: url, runningName: app.localizedName), candidate.identifier == id else { return false }
            if let resolvedID { return id.caseInsensitiveCompare(resolvedID) == .orderedSame }
            return id.lowercased() == key || candidate.names.contains(key)
        }
        guard !matches.isEmpty else { throw DesktopAppError.appNotRunning(name) }
        if let frontmost = workspace.frontmostApplication,
           matches.contains(where: { $0.processIdentifier == frontmost.processIdentifier }) {
            guard isControlAllowed(frontmost) else { throw DesktopAppError.ineligibleApp }
            return frontmost
        }
        guard matches.count == 1 else { throw DesktopAppError.ambiguousApp(name) }
        guard isControlAllowed(matches[0]) else { throw DesktopAppError.ineligibleApp }
        return matches[0]
    }

    static func checkedWebURL(_ string: String) throws -> URL? {
        let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        guard value.utf8.count <= 4_096,
              !value.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.contains("\\"),
              let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              let url = parts.url else { throw DesktopAppError.invalidURL }
        return url
    }

    private static func resolve(name: String, explicitName: String? = nil) throws -> AppCandidate {
        let workspace = NSWorkspace.shared
        if defaultBrowserNames.contains(name) {
            guard let samplePage = URL(string: "https://example.com/"),
                  let url = workspace.urlForApplication(toOpen: samplePage),
                  let app = AppCandidate(url: url) else { throw DesktopAppError.appNotFound("the default browser") }
            return app
        }
        if let browserID = browserAliases[name], let url = workspace.urlForApplication(withBundleIdentifier: browserID),
           let app = AppCandidate(url: url) {
            return app
        }

        let foregroundCandidates = workspace.runningApplications.compactMap { app -> AppCandidate? in
            guard !app.isTerminated, let url = app.bundleURL else { return nil }
            return AppCandidate(url: url, runningName: app.localizedName)
        }
        let runningMatches = matching(name: name, from: foregroundCandidates)
        if runningMatches.count == 1, let app = runningMatches.first { return app }
        if runningMatches.count > 1 { throw DesktopAppError.ambiguousApp(name) }

        if isBundleIdentifier(name), let url = workspace.urlForApplication(withBundleIdentifier: explicitName ?? name),
           let app = AppCandidate(url: url), app.identifier.lowercased() == name {
            return app
        }
        let diskMatches = matching(name: name, from: installedApplications(explicitName: explicitName ?? name))
        if let match = diskMatches.first, diskMatches.count == 1 { return match }
        if diskMatches.count > 1 { throw DesktopAppError.ambiguousApp(name) }
        throw DesktopAppError.appNotFound(name)
    }

    private static func installedApplications(explicitName: String) -> [AppCandidate] {
        let fm = FileManager.default
        let system = URL(fileURLWithPath: "/System/Applications", isDirectory: true)
        let local = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let roots = fm.urls(for: .applicationDirectory, in: .userDomainMask) + [
            local, system, URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true)
        ]
        var candidates: [AppCandidate] = []
        let fileName = explicitName.lowercased().hasSuffix(".app") ? explicitName : explicitName + ".app"
        for root in roots {
            let direct = [root, root.appendingPathComponent("Utilities", isDirectory: true)].map {
                $0.appendingPathComponent(fileName, isDirectory: true)
            }
            candidates.append(contentsOf: direct.compactMap { AppCandidate(url: $0) })
            let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: [.skipsHiddenFiles])) ?? []
            for entry in entries {
                if entry.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                    if let app = AppCandidate(url: entry) { candidates.append(app) }
                } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    let children = (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil,
                                                                 options: [.skipsHiddenFiles])) ?? []
                    candidates.append(contentsOf: children.compactMap { AppCandidate(url: $0) })
                }
            }
        }
        return candidates
    }

    private static func matching(name: String, from applications: [AppCandidate]) -> [AppCandidate] {
        var seen = Set<URL>()
        let registeredID = browserAliases[name]?.lowercased()
        return applications.filter { app in
            (app.identifier.lowercased() == (registeredID ?? name) || app.names.contains(name))
                && seen.insert(app.canonicalURL).inserted
        }
    }

    private static func checkedAppName(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 160, !value.contains("/"), !value.contains("\\"),
              !value.contains(":"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw DesktopAppError.invalidAppName
        }
        let name = normalizedName(value)
        guard !name.isEmpty, name != ".", name != ".." else { throw DesktopAppError.invalidAppName }
        return name
    }

    private nonisolated static func normalizedName(_ value: String) -> String {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cleaned.hasSuffix(".app") ? String(cleaned.dropLast(4)) : cleaned
    }

    private static func isBundleIdentifier(_ name: String) -> Bool {
        name.range(of: #"^[a-z][a-z0-9-]*(\.[a-z0-9-]+){2,}$"#, options: .regularExpression) != nil
    }

    static func isControlAllowed(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated, app.activationPolicy != .prohibited,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let identifier = app.bundleIdentifier, identifier != Bundle.main.bundleIdentifier else { return false }
        let id = identifier.lowercased()
        let restricted: Set<String> = [
            "com.apple.terminal", "com.apple.scripteditor2", "com.apple.systempreferences",
            "com.apple.keychainaccess", "com.apple.passwords", "com.apple.installer",
            "com.apple.automator", "com.apple.shortcuts", "com.apple.console", "com.apple.screensharing",
            "com.apple.remotedesktop", "com.apple.diskutility", "com.apple.securityagent",
            "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable",
            "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "co.zeit.hyper",
            "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92",
            "dev.zed.zed", "com.brandonwilliams.sublimetext", "com.sublimetext.4",
            "com.google.android.studio", "com.agilebits.onepassword7", "com.1password.1password",
            "com.bitwarden.desktop", "org.keepassx.keepassxc", "com.lastpass.lastpassmacdesktop",
            "com.teamviewer.teamviewer", "com.philandro.anydesk", "com.microsoft.rdc.macos",
            "com.microsoft.windowsapp"
        ]
        return !restricted.contains(id) && !id.hasPrefix("com.apple.dt.") && !id.hasPrefix("com.jetbrains.")
    }
}

private enum DesktopAppError: LocalizedError {
    case invalidAppName, invalidURL, appNotFound(String), appNotRunning(String), ambiguousApp(String)
    case ineligibleApp, webURLRequiresBrowser, appChanged, appDidNotOpen

    var errorDescription: String? {
        switch self {
        case .invalidAppName: return "Give the installed app’s name or bundle identifier."
        case .invalidURL: return "Use a full HTTP or HTTPS link without credentials."
        case .appNotFound(let name): return "Couldn’t find \(name) on this Mac."
        case .appNotRunning(let name): return "Open \(name) and bring up the window you want to use first."
        case .ambiguousApp(let name): return "More than one app or process matches \(name). Bring the intended window forward or choose its bundle identifier."
        case .ineligibleApp: return "This app requires direct interaction."
        case .webURLRequiresBrowser: return "Choose a browser to open a web link."
        case .appChanged: return "The selected app changed after review. Request a new preview."
        case .appDidNotOpen: return "macOS did not confirm that the app opened."
        }
    }
}
