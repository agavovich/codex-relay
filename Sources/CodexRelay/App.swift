import AppKit
import SwiftUI
import Darwin

@main
enum CodexRelayMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            runSelfTest()
            return
        }

        if CommandLine.arguments.contains("--probe") {
            runProbe()
            return
        }

        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }

    @MainActor
    private static func runSelfTest() {
        L10n.configure("en")
        let failures = RateLimitWindowSelfTest.run()
            + AccountManagementSelfTest.run()
            + UpdateCheckerSelfTest.run()
            + MenuBarIconSelfTest.run()
            + LocalizationSelfTest.run()
        if failures.isEmpty {
            print("Codex Relay self-test: passed")
            exit(EXIT_SUCCESS)
        }

        for failure in failures {
            FileHandle.standardError.write(Data(("FAIL: \(failure)\n").utf8))
        }
        exit(EXIT_FAILURE)
    }

    private static func runProbe() {
        do {
            let result = try CodexAppServerClient().fetchAccountUsage()
            guard let limit = result.rateLimits.codexLimit else {
                throw CodexClientError.malformedResponse
            }

            let planType = limit.planType ?? result.account?.planType ?? "unknown"
            let windows = limit.displayWindows
                .map {
                    let duration = $0.windowDurationMins.map { "\($0)m" } ?? "unknown"
                    return "\(duration):\(Int($0.remainingPercent.rounded()))%"
                }
                .joined(separator: ",")
            print("plan=\(planType) windows=\(windows.isEmpty ? "none" : windows)")
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: LimitStore?
    private var panelController: DockPanelController?
    private var statusItem: NSStatusItem?
    private var accountsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = LimitStore()
        let panelController = DockPanelController(store: store)
        self.store = store
        self.panelController = panelController
        store.onNotificationOpen = { [weak store, weak panelController] destination in
            panelController?.show()
            store?.requestHUDPopover(destination)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: L10n.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        configureStatusItem()
        panelController.show()
        if CommandLine.arguments.contains("--expanded-preview") || CommandLine.arguments.contains("--settings-preview") {
            panelController.showExpandedPreview()
        } else if !Self.isBackgroundLaunch {
            showAccounts()
        }
    }

    private static var isBackgroundLaunch: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let source = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        return source == keyAELaunchedAsLogInItem || source == keyAELaunchedAsServiceItem
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The edge strip counts as a visible window even with its detail panel collapsed.
        showAccounts()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @objc private func languageChanged() {
        configureStatusItem()
        store?.objectWillChange.send()
    }

    private func configureStatusItem() {
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = MenuBarIcon.make()
        item.button?.toolTip = "Codex Relay"

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: L10n.tr("Accounts…"), action: #selector(showAccounts), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L10n.tr("Show / Hide"), action: #selector(togglePanel), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L10n.tr("Refresh Now"), action: #selector(refresh), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(
            title: L10n.tr("Check for Updates…"),
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        ))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L10n.tr("Quit Codex Relay"), action: #selector(quit), keyEquivalent: "q"))

        menu.items.forEach { $0.target = self }
        item.menu = menu
        statusItem = item
    }

    @objc private func togglePanel() {
        panelController?.toggle()
    }

    @objc private func showAccounts() {
        guard let store else { return }
        let window: NSWindow
        if let existing = accountsWindow {
            window = existing
        } else {
            window = NSWindow(
                contentRect: .zero,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Codex Relay"
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            accountsWindow = window
        }

        if !window.isVisible {
            let content = NSHostingView(rootView: AccountPopoverView(store: store) { [weak window] in
                window?.close()
            })
            window.contentView = content
            window.setContentSize(content.fittingSize)
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func refresh() {
        store?.refresh()
        panelController?.show()
    }

    @objc private func checkForUpdates() {
        store?.updateChecker.check()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
