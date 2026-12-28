import AppKit

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: SpeedView.width)
    private let settings = RefreshSettings()
    private lazy var network = NetworkMonitor(interval: settings.intervals[.network])
    private let speed = SpeedView(frame: .zero)
    private let fans = FanControl()
    private lazy var model = StatusModel(network: network, fans: fans, intervals: settings.intervals)
    private var panel: StatusPanel?
    private var outsideClick: Any?

    static func main() {
        if #available(macOS 13, *), let action = CommandLine.arguments.dropFirst().first,
           action == "--check-fan-service" || action == "--repair-fan-service" {
            Task { @MainActor in
                let result = await FanRegistration.check(repair: action == "--repair-fan-service")
                exit(result)
            }
            dispatchMain()
        }
        let application = NSApplication.shared
        let delegate = App()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        speed.frame = button.bounds
        speed.autoresizingMask = [.width, .height]
        button.addSubview(speed)
        // A non-nil image lets AppKit dim the custom content on inactive displays.
        button.image = NSImage()
        button.target = self
        button.action = #selector(statusButtonPressed(_:))
        // Let the right click finish before the menu takes over mouse tracking.
        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        button.toolTip = "mstats"
        button.setAccessibilityLabel("mstats 系统监测")
        button.setAccessibilityValue(speed.descriptionForAccessibility)
        settings.onChange = { [weak self] intervals in
            guard let self else { return }
            self.model.setIntervals(intervals)
            self.network.setInterval(intervals[.network])
        }
        network.onChange = { [weak self] reading in
            self?.displaySpeed(reading)
            self?.model.updateNetwork(reading)
        }
        model.start()
        NotificationCenter.default.addObserver(self, selector: #selector(dismiss),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(applicationChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(dismiss), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    private func displaySpeed(_ reading: NetworkReading) {
        if speed.update(reading.speed) {
            item.button?.setAccessibilityValue(speed.descriptionForAccessibility)
        }
    }

    @objc private func statusButtonPressed(_ button: NSStatusBarButton) {
        if let event = NSApp.currentEvent, let menu = SpeedView.contextMenu(for: event) {
            dismiss()
            // AppKit positions a status menu directly below the clicked item.
            menu.delegate = self
            item.menu = menu
            button.performClick(nil)
            return
        }
        if let panel, !panel.isDismissing {
            dismiss()
            return
        }
        let mouse = NSEvent.mouseLocation
        let clickedScreen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        let keyboard = NSApp.currentEvent?.type == .keyDown
        guard let screen = (keyboard ? nil : clickedScreen) ?? button.window?.screen else { return }
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
                                       menuBarHeight: button.bounds.height)
        if let panel, panel.screen != screen {
            panel.orderOut(nil)
            self.panel = nil
            model.collapse()
        }
        let panel = self.panel ?? StatusPanel(model: model, placement: placement, settings: settings) { [weak self] in
            self?.dismiss()
        }
        self.panel = panel
        button.highlight(true)
        panel.present()
        // AppKit can resign the panel before dispatching the status button's action.
        // Only the button toggles it. Dismiss separately on clicks outside mstats.
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self, weak button] _ in
            if let button, let window = button.window,
               button.bounds.contains(button.convert(window.mouseLocationOutsideOfEventStream, from: nil)) { return }
            self?.dismiss()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        item.menu = nil
    }

    @objc private func applicationChanged(_ notification: Notification) {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app != .current { dismiss() }
    }

    @objc private func dismiss() {
        guard let panel, !panel.isDismissing else { return }
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        item.button?.highlight(false)
        panel.fadeOut { [weak self, weak panel] in
            guard let self, self.panel === panel else { return }
            self.panel = nil
            self.model.collapse()
        }
    }

    @objc private func sleep() {
        dismiss()
        network.pause()
        model.stop()
        fans.disconnect()
    }

    @objc private func wake() {
        network.resume()
        model.start()
    }

    func applicationWillTerminate(_ notification: Notification) { sleep() }
}
