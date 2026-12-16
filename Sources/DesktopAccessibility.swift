import AppKit
import ApplicationServices

struct DesktopAccessibilitySnapshot {
    fileprivate let application: NSRunningApplication
    fileprivate let window: AXUIElement
    fileprivate let identity: DesktopWindowIdentity
    fileprivate let controls: [DesktopControl]
    fileprivate let sensitiveFieldContexts: Set<URL?>
    fileprivate let truncated: Bool

    var modelDescription: String {
        let title = identity.title.isEmpty ? "Untitled window" : identity.title
        var lines = ["\(identity.appName) — \(title)"]
        if let destination = identity.destination { lines.append("Page: \(destination)") }
        lines.append("Available controls:")
        for control in controls {
            let operations = [control.canPress ? "press" : nil, control.canSetValue ? "set text" : nil].compactMap { $0 }
            let site = control.context == identity.destination ? nil : control.context
            let context = site.map { " at \($0)" } ?? ""
            lines.append("\(control.id): \(control.label) [\(control.role.dropFirst(2)); \(operations.joined(separator: ", "))]\(context)")
        }
        if controls.isEmpty { lines.append("No supported visible controls. Bring the intended screen into view and inspect it again.") }
        if truncated { lines.append("The window has more controls. Scroll to the intended control and inspect it again.") }
        return lines.joined(separator: "\n")
    }
}

struct DesktopVisibleField: Equatable {
    let label: String
    let text: String
}

struct DesktopActionReview {
    enum Kind { case press, setValue }

    let kind: Kind
    let appName: String
    let windowTitle: String
    let controlLabel: String
    let destination: String?
    let text: String?
    let visibleFields: [DesktopVisibleField]
    fileprivate let snapshot: DesktopAccessibilitySnapshot
    fileprivate let control: DesktopControl
    fileprivate let targetState: DesktopControlState
    fileprivate let inspectedFields: [DesktopReviewedField]
}

fileprivate struct DesktopWindowIdentity: Equatable {
    let appName: String
    let title: String
    let rawTitle: String
    let destination: String?
    let rawContext: URL?
}

fileprivate struct DesktopControl {
    let id: String
    let element: AXUIElement
    let path: [Int]
    let role: String
    let label: String
    let rawContext: URL?
    let rawDestination: URL?
    let canPress: Bool
    let canSetValue: Bool
    let anonymous: Bool

    var context: String? { DesktopControlPolicy.displayURL(rawContext) }
    var destination: String? { DesktopControlPolicy.displayURL(rawDestination ?? rawContext) }
}

fileprivate struct DesktopControlState: Equatable {
    let role: String
    let label: String
    let originalText: String?
    let originalSelection: NSNumber?
}

fileprivate struct DesktopReviewedField: Equatable {
    let id: String
    let label: String
    let text: String
}

@MainActor
enum DesktopAccessibility {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    static func inspect(app: String) throws -> DesktopAccessibilitySnapshot {
        try inspect(application: DesktopApps.running(name: app))
    }

    static func inspect(application: NSRunningApplication) throws -> DesktopAccessibilitySnapshot {
        try checkAccess()
        try verifyRunning(application)
        let (window, identity, bounds) = try focusedWindow(for: application)
        var controls: [DesktopControl] = []
        var sensitiveFieldContexts = Set<URL?>()
        var remaining = 240
        var truncated = false
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        let allowsAnonymousTextArea = application.bundleIdentifier == "com.apple.TextEdit"

        func visit(_ node: AXUIElement, path: [Int], context: URL?) {
            guard remaining > 0, controls.count < 48, ProcessInfo.processInfo.systemUptime < deadline else {
                truncated = true
                return
            }
            remaining -= 1
            let attributes = metadata(node)
            guard attributes["AXHidden"] as? Bool != true else { return }
            let role = attributes["AXRole"] as? String ?? ""
            if role == "AXWebArea", rejectedWebArea(attributes) { return }
            let context = role == "AXWebArea" ? webURL(attributes["AXURL"]) ?? context : context
            if DesktopControlPolicy.textRoles.contains(role), let frame = frame(attributes),
               bounds?.intersects(frame) != false, sensitiveControl(attributes) {
                sensitiveFieldContexts.insert(context)
            }
            if let control = describe(node, attributes: attributes, id: "c\(controls.count)",
                                      path: path, context: context, windowBounds: bounds,
                                      allowsAnonymousTextArea: allowsAnonymousTextArea) {
                controls.append(control)
            }
            guard path.count < 14 else {
                if !children(node, limit: 1).isEmpty { truncated = true }
                return
            }
            let children = children(node, limit: 54)
            if children.count == 54 { truncated = true }
            for (index, child) in children.enumerated() {
                guard remaining > 0, controls.count < 48, ProcessInfo.processInfo.systemUptime < deadline else {
                    truncated = true
                    break
                }
                visit(child, path: path + [index], context: context)
            }
        }

        visit(window, path: [], context: identity.rawContext)
        if truncated || controls.filter(\.anonymous).count > 1 {
            controls.removeAll(where: \.anonymous)
        }
        return DesktopAccessibilitySnapshot(application: application, window: window, identity: identity,
                                            controls: controls, sensitiveFieldContexts: sensitiveFieldContexts,
                                            truncated: truncated)
    }

    static func preparePress(control id: String, on snapshot: DesktopAccessibilitySnapshot) throws -> DesktopActionReview {
        guard let original = snapshot.controls.first(where: { $0.id == id && $0.canPress }) else {
            throw DesktopAXError.unsupported
        }
        let current = try revalidate(original, in: snapshot)
        let fields = try reviewedFields(for: current, snapshot: snapshot)
        return review(kind: .press, snapshot: snapshot, control: current, text: nil, fields: fields)
    }

    static func prepareSetValue(control id: String, text: String, on snapshot: DesktopAccessibilitySnapshot) throws -> DesktopActionReview {
        guard let original = snapshot.controls.first(where: { $0.id == id && $0.canSetValue }) else {
            throw DesktopAXError.unsupported
        }
        guard DesktopControlPolicy.validInput(text, label: original.label) else { throw DesktopAXError.invalidText }
        let current = try revalidate(original, in: snapshot)
        return review(kind: .setValue, snapshot: snapshot, control: current, text: text, fields: [])
    }

    static func commit(_ review: DesktopActionReview) throws -> String {
        let current = try revalidate(review.control, in: review.snapshot)
        guard state(current) == review.targetState else { throw DesktopAXError.stale }
        let result: AXError
        switch review.kind {
        case .press:
            guard current.canPress else { throw DesktopAXError.unsupported }
            guard try reviewedFields(for: current, snapshot: review.snapshot) == review.inspectedFields else {
                throw DesktopAXError.stale
            }
            result = AXUIElementPerformAction(current.element, "AXPress" as CFString)
        case .setValue:
            guard current.canSetValue, let text = review.text else { throw DesktopAXError.unsupported }
            result = AXUIElementSetAttributeValue(current.element, "AXValue" as CFString, text as CFString)
        }
        guard result == .success else {
            if result == .cannotComplete && review.kind == .press { throw DesktopAXError.uncertainPress }
            throw DesktopAXError.actionFailed(result.rawValue)
        }
        switch review.kind {
        case .press: return "Activated \(current.label) in \(review.appName). Check the app for the result."
        case .setValue: return "Entered the approved text in \(current.label) in \(review.appName)."
        }
    }

    private static func review(kind: DesktopActionReview.Kind, snapshot: DesktopAccessibilitySnapshot,
                               control: DesktopControl, text: String?, fields: [DesktopReviewedField]) -> DesktopActionReview {
        DesktopActionReview(kind: kind, appName: snapshot.identity.appName, windowTitle: snapshot.identity.title,
                            controlLabel: control.label, destination: control.destination, text: text,
                            visibleFields: fields.map { DesktopVisibleField(label: $0.label, text: $0.text) },
                            snapshot: snapshot, control: control, targetState: state(control), inspectedFields: fields)
    }

    private static func revalidate(_ old: DesktopControl, in snapshot: DesktopAccessibilitySnapshot) throws -> DesktopControl {
        try checkAccess()
        try verifyRunning(snapshot.application)
        let (window, identity, bounds) = try focusedWindow(for: snapshot.application)
        guard CFEqual(window, snapshot.window), identity == snapshot.identity else { throw DesktopAXError.stale }
        return try currentControl(old, window: window, identity: identity, bounds: bounds)
    }

    private static func currentControl(_ old: DesktopControl, window: AXUIElement, identity: DesktopWindowIdentity,
                                       bounds: CGRect?) throws -> DesktopControl {
        var node = window
        var context = identity.rawContext
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        for index in old.path {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw DesktopAXError.stale }
            guard let child = children(node, start: index, limit: 1).first else { throw DesktopAXError.stale }
            node = child
            let meta = metadata(node)
            guard meta["AXHidden"] as? Bool != true else { throw DesktopAXError.stale }
            if meta["AXRole"] as? String == "AXWebArea" {
                guard !rejectedWebArea(meta) else { throw DesktopAXError.stale }
                context = webURL(meta["AXURL"]) ?? context
            }
        }
        guard CFEqual(old.element, node),
              let current = describe(node, attributes: metadata(node), id: old.id, path: old.path,
                                     context: context, windowBounds: bounds, allowsAnonymousTextArea: old.anonymous),
              old.role == current.role, old.label == current.label, old.rawContext == current.rawContext,
              old.rawDestination == current.rawDestination,
              old.canPress == current.canPress, old.canSetValue == current.canSetValue
        else { throw DesktopAXError.stale }
        return current
    }

    private static func reviewedFields(for control: DesktopControl, snapshot: DesktopAccessibilitySnapshot) throws -> [DesktopReviewedField] {
        guard DesktopControlPolicy.looksLikeSubmission(control.label) else { return [] }
        let current = try inspect(application: snapshot.application)
        guard CFEqual(current.window, snapshot.window), current.identity == snapshot.identity,
              !current.sensitiveFieldContexts.contains(control.rawContext) else { throw DesktopAXError.sensitiveWindow }
        if DesktopControlPolicy.browserIdentifiers.contains(snapshot.application.bundleIdentifier?.lowercased() ?? ""),
           control.rawContext == nil { throw DesktopAXError.unviewableFields }
        let candidates = current.controls.filter { $0.canSetValue && $0.rawContext == control.rawContext }
        guard candidates.count <= 12 else { throw DesktopAXError.tooManyFields }
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        return try candidates.compactMap { field in
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw DesktopAXError.unviewableFields }
            guard let value = attribute(field.element, "AXValue") as? String, !value.isEmpty else { return nil }
            guard value.utf8.count <= 4_096, DesktopControlPolicy.readableText(value) else {
                throw DesktopAXError.unviewableFields
            }
            return DesktopReviewedField(id: field.id, label: field.label, text: value)
        }
    }

    private static func state(_ control: DesktopControl) -> DesktopControlState {
        let value = control.canSetValue || ["AXCheckBox", "AXRadioButton", "AXToggle"].contains(control.role)
            ? attribute(control.element, "AXValue") : nil
        return DesktopControlState(role: control.role, label: control.label,
                                   originalText: value as? String, originalSelection: value as? NSNumber)
    }

    private static func describe(_ node: AXUIElement, attributes: [String: Any], id: String, path: [Int],
                                 context: URL?, windowBounds: CGRect?, allowsAnonymousTextArea: Bool) -> DesktopControl? {
        guard let role = attributes["AXRole"] as? String, DesktopControlPolicy.supports(role: role),
              attributes["AXEnabled"] as? Bool != false, attributes["AXHidden"] as? Bool != true,
              !sensitiveControl(attributes),
              let bounds = frame(attributes), windowBounds?.intersects(bounds) != false else { return nil }
        let namedLabel = ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp"].lazy
            .compactMap { attributes[$0] as? String }
            .map { DesktopControlPolicy.displayLabel($0) }
            .first { !$0.isEmpty }
        let anonymous = namedLabel == nil && allowsAnonymousTextArea && context == nil && role == "AXTextArea"
        guard let label = namedLabel ?? (anonymous ? "Text area" : nil) else { return nil }
        let destination = webURL(attributes["AXURL"])
        if role == "AXLink", destination == nil { return nil }
        if let context, DesktopControlPolicy.sensitive([context.path]) { return nil }
        if let destination, DesktopControlPolicy.sensitive([destination.path]) { return nil }
        let canPress = DesktopControlPolicy.pressRoles.contains(role) && supportsPress(node)
        let canSet = DesktopControlPolicy.textRoles.contains(role) && supportsSetValue(node)
        guard canPress || canSet else { return nil }
        return DesktopControl(id: id, element: node, path: path, role: role, label: label,
                              rawContext: context, rawDestination: destination, canPress: canPress, canSetValue: canSet,
                              anonymous: anonymous)
    }

    private static func sensitiveControl(_ attributes: [String: Any]) -> Bool {
        let labels = ["AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXIdentifier",
                      "AXDOMIdentifier", "AXHelp", "AXRoleDescription"].compactMap { attributes[$0] as? String }
        return DesktopControlPolicy.sensitive(labels) || attributes["AXProtectedContent"] as? Bool == true
    }

    private static func rejectedWebArea(_ attributes: [String: Any]) -> Bool {
        let raw = attributes["AXURL"]
        let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
        if let url { return webURL(url) == nil || DesktopControlPolicy.sensitive([url.path]) }
        return false
    }

    private static func focusedWindow(for application: NSRunningApplication) throws -> (AXUIElement, DesktopWindowIdentity, CGRect?) {
        let app = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.4)
        guard let window = elementAttribute(app, "AXFocusedWindow") ?? elementAttribute(app, "AXMainWindow"),
              attribute(window, "AXMinimized") as? Bool != true else {
            throw DesktopAXError.noWindow
        }
        let attributes = metadata(window)
        let raw = attributes["AXTitle"] as? String ?? ""
        let context = webURL(attributes["AXURL"]) ?? webURL(attributes["AXDocument"])
        guard !DesktopControlPolicy.sensitive([raw, context?.path ?? ""]) else { throw DesktopAXError.sensitiveWindow }
        let name = application.localizedName ?? application.bundleIdentifier ?? "Selected app"
        let identity = DesktopWindowIdentity(appName: name, title: DesktopControlPolicy.displayLabel(raw), rawTitle: raw,
                                             destination: DesktopControlPolicy.displayURL(context), rawContext: context)
        return (window, identity, frame(attributes))
    }

    private static func checkAccess() throws {
        guard isTrusted else { throw DesktopAXError.permission }
    }

    private static func verifyRunning(_ application: NSRunningApplication) throws {
        guard !application.isTerminated, let bundleID = application.bundleIdentifier,
              let live = NSRunningApplication(processIdentifier: application.processIdentifier),
              live.bundleIdentifier == bundleID, live.launchDate == application.launchDate, !live.isTerminated
        else { throw DesktopAXError.stale }
        guard DesktopApps.isControlAllowed(live) else { throw DesktopAXError.sensitiveWindow }
    }

    private static let metadataNames = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXIdentifier", "AXDOMIdentifier",
        "AXHelp", "AXRoleDescription", "AXEnabled", "AXHidden", "AXProtectedContent", "AXURL", "AXDocument", "AXPosition", "AXSize"
    ]

    private static func metadata(_ node: AXUIElement) -> [String: Any] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, metadataNames as CFArray, [], &values) == .success,
              let values = values as? [Any] else { return [:] }
        return Dictionary(uniqueKeysWithValues: zip(metadataNames, values))
    }

    private static func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func elementAttribute(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func children(_ node: AXUIElement, start: Int = 0, limit: Int) -> [AXUIElement] {
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(node, "AXChildren" as CFString, start, limit, &values) == .success else { return [] }
        return values as? [AXUIElement] ?? []
    }

    private static func supportsPress(_ node: AXUIElement) -> Bool {
        var actions: CFArray?
        guard AXUIElementCopyActionNames(node, &actions) == .success, let names = actions as? [String] else { return false }
        return names.contains("AXPress")
    }

    private static func supportsSetValue(_ node: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(node, "AXValue" as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    private static func frame(_ attributes: [String: Any]) -> CGRect? {
        guard let position = axValue(attributes["AXPosition"]), let size = axValue(attributes["AXSize"]) else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &dimensions),
              origin.x.isFinite, origin.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width >= 1, dimensions.height >= 1 else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private static func axValue(_ object: Any?) -> AXValue? {
        guard let value = object as AnyObject?, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXValue.self)
    }

    private static func webURL(_ object: Any?) -> URL? {
        let url = (object as? URL) ?? (object as? String).flatMap(URL.init(string:))
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
}

enum DesktopControlPolicy {
    static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXLink", "AXTab", "AXToggle", "AXDisclosureTriangle"
    ]
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let browserIdentifiers: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "org.mozilla.firefox",
        "com.microsoft.edgemac", "com.brave.browser", "com.operasoftware.opera", "company.thebrowser.browser",
        "com.vivaldi.vivaldi"
    ]
    private static let restricted = patterns(
        #"\b(password|passcode|passphrase|secret|client secret|api key|apikey|one time|otp|verification code|security code|access token|accesstoken|refresh token|auth token|social security|credit card|creditcard|debit card|card number|cardholder|cash advance|cvv|cvc|pin code|wallet seed|recovery phrase|secure text)\b"#,
        #"\b(checkout|payment|pay now|place order|confirm purchase|buy now|bank transfer|send money|security settings|unlock|run code|execute|terminal|command line|run script|shell|reset password|change password|disable protection|allow access|grant access|delete account|trash permanently|empty trash)\b"#,
        #"^\s*(run|eval|install|axsecure text field)\s*$"#
    )
    private static let submission = patterns(#"\b(submit|send|publish|post|save|apply|register|upload|book|confirm|continue)\b"#)
    private static let addressBar = patterns(#"\b(address bar|smart search|address and search)\b"#)

    static func supports(role: String) -> Bool { pressRoles.contains(role) || textRoles.contains(role) }
    static func sensitive(_ values: [String]) -> Bool {
        values.contains { value in matches(restricted, normalized(value)) }
    }
    static func looksLikeSubmission(_ label: String) -> Bool { matches(submission, normalized(label)) }
    static func validInput(_ value: String, label: String) -> Bool {
        guard value.utf8.count <= 8_192, readableText(value) else { return false }
        if matches(addressBar, normalized(label)),
           let components = URLComponents(string: value), let scheme = components.scheme?.lowercased() {
            return ["http", "https"].contains(scheme) && components.user == nil && components.password == nil
        }
        return true
    }
    static func readableText(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            (!CharacterSet.controlCharacters.contains(scalar) || [9, 10, 13].contains(scalar.value))
                && !(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value)
        }
    }
    static func displayLabel(_ value: String) -> String {
        let flattened = value.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard readableText(flattened) else { return "" }
        return String(flattened.prefix(180))
    }
    static func displayURL(_ url: URL?) -> String? {
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        components.path = components.path.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.count > 36 ? "…" : String($0) }
            .joined(separator: "/")
        return components.string.map { String($0.prefix(240)) }
    }
    private static func normalized(_ value: String) -> String {
        let withBoundaries = value.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
        return withBoundaries.lowercased().replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
    }
    private static func patterns(_ values: String...) -> [NSRegularExpression] {
        values.compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }
    private static func matches(_ patterns: [NSRegularExpression], _ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return patterns.contains { $0.firstMatch(in: value, range: range) != nil }
    }
}

enum DesktopAXError: LocalizedError {
    case permission, noWindow, stale, unsupported, invalidText, sensitiveWindow, tooManyFields, unviewableFields
    case uncertainPress
    case actionFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .permission: return "Allow this app in System Settings → Privacy & Security → Accessibility, then try again."
        case .noWindow: return "Open the intended window in that app, then ask again."
        case .stale: return "The app, window, page, or control changed. Inspect it again before making this change."
        case .unsupported: return "That control is unavailable for the requested action. Inspect the window again."
        case .invalidText: return "The text or address cannot be entered in that field."
        case .sensitiveWindow: return "Complete this security-sensitive screen directly in the target app."
        case .tooManyFields, .unviewableFields: return "Review and submit this screen directly in the target app."
        case .uncertainPress: return "The app did not confirm the click. Check its screen before trying again."
        case let .actionFailed(code): return "The target app could not complete that action (Accessibility error \(code))."
        }
    }
}
