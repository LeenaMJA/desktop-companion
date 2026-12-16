import AppKit
import SwiftUI

@main
@MainActor
struct DesktopCompanion {
    static func main() {
        let application = NSApplication.shared
        let delegate = CompanionApplication()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
private final class CompanionApplication: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store = CompanionStore()
    private var panel: NSPanel!
    private var character: CompanionCharacter!
    private var chatWindow: NSWindow!
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeChatWindow()
        makeCharacter()
        makeMenus()
        store.onNameChange = { [weak self] name in
            self?.chatWindow.title = name
            self?.character.setAccessibilityLabel(name)
            self?.statusItem.button?.toolTip = name
        }
        store.onMoodChange = { [weak self] mood in self?.character.mood = mood }
        store.onReviewRequested = { [weak self] in self?.showChat() }
        store.loadKeyStatuses()
        showChat()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        store.refreshDesktopAccess()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showChat()
        return true
    }

    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        UserDefaults.standard.set(NSStringFromPoint(window.frame.origin), forKey: "petPosition")
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === chatWindow else { return }
        store.cancelVoice()
        store.stopSpeech()
        store.stopRequest()
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.cancelVoice()
        store.stopRequest()
        store.stopSpeech()
    }

    private func makeChatWindow() {
        chatWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 610, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        chatWindow.title = store.displayName
        chatWindow.isReleasedWhenClosed = false
        chatWindow.contentMinSize = NSSize(width: 510, height: 510)
        chatWindow.delegate = self
        chatWindow.contentView = NSHostingView(rootView: CompanionView(store: store))
        chatWindow.center()
    }

    private func makeCharacter() {
        let size = NSSize(width: 76, height: 86)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.delegate = self
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        character = CompanionCharacter(frame: NSRect(origin: .zero, size: size))
        character.setAccessibilityLabel(store.displayName)
        character.onClick = { [weak self] in self?.showChat() }
        panel.contentView = character
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.maxX - size.width - 18, y: frame.minY + 18))
        }
        if let saved = UserDefaults.standard.string(forKey: "petPosition") {
            let origin = NSPointFromString(saved)
            let rect = NSRect(origin: origin, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(rect) }) { panel.setFrameOrigin(origin) }
        }
        if !UserDefaults.standard.bool(forKey: "hideCharacter") { panel.orderFrontRegardless() }
    }

    private func makeMenus() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let url = Bundle.main.url(forResource: "MenuIcon", withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 19, height: 19)
            statusItem.button?.image = icon
        } else {
            statusItem.button?.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Desktop Companion")
        }
        statusItem.button?.toolTip = store.displayName
        let statusMenu = NSMenu()
        add("Open chat", to: statusMenu, action: #selector(showChat))
        add("Settings…", to: statusMenu, action: #selector(showSettings))
        add("Show or hide companion", to: statusMenu, action: #selector(toggleCharacter))
        add("Stop speaking", to: statusMenu, action: #selector(stopSpeech))
        statusMenu.addItem(.separator())
        add("Quit", to: statusMenu, action: #selector(NSApplication.terminate(_:)), key: "q", target: NSApp)
        statusItem.menu = statusMenu

        let main = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: "Desktop Companion")
        add("Settings…", to: applicationMenu, action: #selector(showSettings), key: ",")
        applicationMenu.addItem(.separator())
        add("Quit", to: applicationMenu, action: #selector(NSApplication.terminate(_:)), key: "q", target: NSApp)
        applicationItem.submenu = applicationMenu
        main.addItem(applicationItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        let commands = [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                        ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")]
        for (title, action, key) in commands {
            editMenu.addItem(NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: key))
        }
        editItem.submenu = editMenu
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func add(_ title: String, to menu: NSMenu, action: Selector, key: String = "", target: AnyObject? = nil) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        menu.addItem(item)
    }

    @objc private func showChat() {
        NSApp.activate(ignoringOtherApps: true)
        if chatWindow.isMiniaturized { chatWindow.deminiaturize(nil) }
        chatWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func showSettings() {
        if !store.isBusy {
            store.cancelVoice()
            store.showSettings = true
        }
        showChat()
    }

    @objc private func toggleCharacter() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        UserDefaults.standard.set(!panel.isVisible, forKey: "hideCharacter")
    }

    @objc private func stopSpeech() { store.stopSpeech() }
}
