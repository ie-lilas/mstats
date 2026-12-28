import AppKit
import Combine
import ScreenCaptureKit
import XCTest

final class PanelTests: XCTestCase {
    @MainActor
    func testOnlySecondaryClicksOfferQuitOnStatusButton() throws {
        let app = NSApplication.shared
        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                               windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        XCTAssertNil(SpeedView.contextMenu(for: click(.leftMouseDown)))
        XCTAssertNil(SpeedView.contextMenu(for: click(.leftMouseDown, .shift)))
        XCTAssertNil(SpeedView.contextMenu(for: click(.rightMouseDown)))
        for event in [click(.rightMouseUp), click(.leftMouseDown, .control)] {
            let menu = try XCTUnwrap(SpeedView.contextMenu(for: event))
            XCTAssertEqual(menu.items.map(\.title), ["退出 mstats"])
            let item = try XCTUnwrap(menu.items.first)
            XCTAssertEqual(item.action, #selector(NSApplication.terminate(_:)))
            XCTAssertTrue(item.target === app)
            XCTAssertEqual(item.keyEquivalent, "q")
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        }
    }

    @MainActor
    func testFocusLossDoesNotConsumeTheSecondStatusButtonClick() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 24)
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        var dismissals = 0
        let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: { dismissals += 1 })
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.ignoresMouseEvents = true
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        XCTAssertTrue(panel.isVisible)
        panel.resignKey()
        XCTAssertEqual(dismissals, 0)
        panel.cancelOperation(nil)
        XCTAssertEqual(dismissals, 1)
    }

    @MainActor
    func testPanelFadesWithoutMovingAndCanReverseDismissal() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 24)
        let panel = StatusPanel(model: StatusModel(network: NetworkReading(), fans: FanControl()),
                                placement: placement, settings: RefreshSettings(), onDismiss: {})
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        defer { panel.orderOut(nil) }
        let rect = panel.frame
        var dismissals = 0
        panel.present()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 1)
        XCTAssertEqual(panel.frame, rect)
        panel.fadeOut { dismissals += 1 }
        XCTAssertTrue(panel.ignoresMouseEvents)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try await Task.sleep(nanoseconds: 55_000_000)
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(dismissals, 0)
            panel.present()
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertEqual(panel.alphaValue, 1)
            XCTAssertEqual(panel.frame, rect)
            XCTAssertEqual(dismissals, 0)
            panel.fadeOut { dismissals += 1 }
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(dismissals, 1)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 0)
    }

    @MainActor
    func testWindowReceivesClicksAcrossEntirePanelAsItResizes() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Requires current-process window capture") }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 24)
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: {})
        // Query WindowServer below this marker so the test stays behind the desktop.
        let marker = NSPanel(contentRect: panel.frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        let desktop = Int(CGWindowLevelForKey(.desktopWindow))
        panel.level = NSWindow.Level(rawValue: desktop - 2)
        marker.level = NSWindow.Level(rawValue: desktop - 1)
        panel.orderFront(nil)
        marker.orderFront(nil)
        defer {
            marker.orderOut(nil)
            panel.orderOut(nil)
        }

        func receivesClick(x: CGFloat, top: CGFloat) -> Bool {
            let point = NSPoint(x: panel.frame.minX + x, y: panel.frame.maxY - top)
            return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: marker.windowNumber) == panel.windowNumber
        }
        // An occluded panel can retain its previous hit map until the compositor draws it.
        func renderPanel() async throws {
            try await Task.sleep(nanoseconds: 420_000_000)
            _ = try await capture(panel)
        }
        try await renderPanel()
        let collapsed = panel.frame.height
        XCTAssertTrue(receivesClick(x: 95, top: 104), "Gap between GPU and memory")
        XCTAssertTrue(receivesClick(x: 1, top: 1), "Transparent corner")
        XCTAssertTrue(receivesClick(x: 50, top: collapsed - 21), "Space beside the footer buttons")
        XCTAssertFalse(receivesClick(x: -24, top: 104))
        XCTAssertFalse(receivesClick(x: 100, top: collapsed + 5))

        model.toggle(.cpu)
        try await renderPanel()
        XCTAssertTrue(receivesClick(x: 150, top: 123), "Blank area in CPU details")
        XCTAssertTrue(receivesClick(x: 100, top: collapsed + 5), "Newly exposed area")
        XCTAssertTrue(receivesClick(x: panel.frame.width - 1, top: panel.frame.height - 1))
        XCTAssertFalse(receivesClick(x: 100, top: panel.frame.height + 5))

        model.collapse()
        try await renderPanel()
        XCTAssertFalse(receivesClick(x: 100, top: collapsed + 5))
    }

    @MainActor
    private func sidebarSnapshot(background: NSColor) async throws -> NSBitmapImageRep {
        guard #available(macOS 26, *), let screen = NSScreen.screens.first else {
            throw XCTSkip("Liquid Glass requires a macOS 26 display session")
        }
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        model[.cpu].readings.overview.cpuUsage = 0.25
        model[.gpu].readings.overview.gpuUsage = 0.42
        model[.memory].readings.overview = StatusOverview(usedMemory: 12e9, totalMemory: 32e9)
        model[.power].readings.overview = StatusOverview(temperature: 35, systemWatts: 25.65)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 28)
        let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: {})
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = background
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(nanoseconds: 400_000_000)
        return try await capture(panel)
    }

    @available(macOS 14.4, *)
    @MainActor
    private func capture(_ panel: StatusPanel) async throws -> NSBitmapImageRep {
        // In-memory view snapshots miss the window compositor's glass pass. Capture only this test panel.
        let windows = try await SCShareableContent.currentProcess.windows
        let window = try XCTUnwrap(windows.first { $0.windowID == CGWindowID(panel.windowNumber) })
        let config = SCStreamConfiguration()
        config.width = Int(panel.frame.width * 2)
        config.height = Int(panel.frame.height * 2)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        return NSBitmapImageRep(cgImage: image)
    }

    @MainActor
    func testGlassKeepsDarkBackdropVisible() async throws {
        let workspace = NSWorkspace.shared
        guard !workspace.accessibilityDisplayShouldReduceTransparency,
              !workspace.accessibilityDisplayShouldIncreaseContrast else {
            throw XCTSkip("Accessibility settings override clear glass")
        }
        let pixels = try await sidebarSnapshot(background: NSColor(srgbRed: 0.20, green: 0.08, blue: 0.65, alpha: 1))
        // Measure the empty part of the CPU header and both edges in the same 2x capture.
        func green(_ y: Int) -> CGFloat {
            pixels.colorAt(x: 300, y: y)!.usingColorSpace(.sRGB)!.greenComponent
        }
        let backdrop = green(8)
        let center = green(56)
        let edge = (15...18).map(green) + (93...96).map(green)
        XCTAssertLessThan(center - backdrop, 0.10)
        XCTAssertLessThan(edge.max()! - backdrop, 0.55)
    }

    @MainActor
    func testGlassDoesNotObscureSidebarContent() async throws {
        let pixels = try await sidebarSnapshot(background: .white)

        func assertInk(_ x: Range<Int>, at y: Int, _ name: String) {
            let values = (y * 2 - 12 ..< y * 2 + 12).flatMap { row in
                (x.lowerBound * 2 ..< x.upperBound * 2).map { column in
                    pixels.colorAt(x: column, y: row)!.usingColorSpace(.sRGB)!.greenComponent
                }
            }
            XCTAssertGreaterThan(values.max()! - values.min()!, 0.28, name)
        }
        for section in StatusSection.allCases {
            let y = 28 + section.rawValue * 51
            assertInk(46..<75, at: y, "\(section) title")
            assertInk(262..<286, at: y, "\(section) reading")
        }
        assertInk(249..<265, at: 280, "Activity Monitor")
        assertInk(282..<298, at: 280, "Settings")
    }

    func testPanelStaysAtRightEdgeOfChosenDisplayThroughResize() {
        for screen in [NSRect(x: 0, y: 0, width: 1920, height: 1080),
                       NSRect(x: -1600, y: 106, width: 1600, height: 900),
                       NSRect(x: 1920, y: -360, width: 2560, height: 1440)] {
            let visible = NSRect(x: screen.minX, y: screen.minY + 60,
                                 width: screen.width, height: screen.height - 84)
            let placement = PanelPlacement(screenFrame: screen, visibleFrame: visible, menuBarHeight: 24)
            for height: CGFloat in [301, 495, 645, 469, 301] {
                let panel = placement.frame(width: 312, height: height)
                XCTAssertEqual(panel.maxX, screen.maxX)
                XCTAssertEqual(panel.maxY, visible.maxY - 2)
                XCTAssertEqual(panel.height, height)
                XCTAssertTrue(screen.contains(panel))
            }
        }
    }

    func testPanelRespectsHiddenMenuBarAndShortDisplay() {
        let screen = NSRect(x: 800, y: -430, width: 1000, height: 430)
        let placement = PanelPlacement(screenFrame: screen, visibleFrame: screen, menuBarHeight: 24)
        let panel = placement.frame(width: 312, height: 660)
        XCTAssertEqual(panel.maxX, 1800)
        XCTAssertEqual(panel.maxY, -26)
        XCTAssertEqual(panel.minY, -430)
    }

    func testPanelUsesPhysicalRightEdgeAndAvoidsTallerMenuBar() {
        let screen = NSRect(x: 1400, y: 0, width: 1512, height: 982)
        let visible = NSRect(x: 1400, y: 0, width: 1452, height: 944)
        let placement = PanelPlacement(screenFrame: screen, visibleFrame: visible, menuBarHeight: 24)
        let panel = placement.frame(width: 312, height: 301)
        XCTAssertEqual(panel.maxX, screen.maxX)
        XCTAssertEqual(panel.maxY, visible.maxY - 2)
    }

    func testSwitchInterpolatesOnlyVisibleDetails() {
        XCTAssertEqual(CardHeights.zero.total, 0)
        let start = CardHeights.showing(.network, height: 359)
        let end = CardHeights.showing(.power, height: 245)
        var change = end - start
        change.scale(by: 0.5)
        let middle = start + change
        XCTAssertEqual(middle[.network], 179.5)
        XCTAssertEqual(middle[.power], 122.5)
        XCTAssertEqual(middle[.cpu], 0)
        XCTAssertEqual(middle.total, 302)
        var redirect = CardHeights.showing(.cpu, height: 232) - middle
        redirect.scale(by: 0.5)
        let interrupted = middle + redirect
        XCTAssertEqual(interrupted.total, 267)
        XCTAssertEqual(interrupted[.gpu], 0)
        XCTAssertEqual(interrupted[.memory], 0)
        XCTAssertGreaterThanOrEqual(interrupted[.network], 0)
    }

    func testDetailRevealsFollowHeightWithoutRotatingOnResize() {
        let start = CardHeights.showing(.memory, height: 238)
        let end = CardHeights.showing(.power, height: 281)
        var change = end.reveals - start.reveals
        change.scale(by: 0.25)
        let reveals = start.reveals + change
        XCTAssertEqual(reveals[.memory], 0.75)
        XCTAssertEqual(reveals[.power], 0.25)
        XCTAssertEqual(reveals.total, 1)
        XCTAssertEqual(end.reveals, CardHeights.showing(.power, height: 355).reveals)
    }

    @MainActor
    func testInterruptedSwitchEndsAtCurrentCardThenCollapses() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 26)
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: {})
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.ignoresMouseEvents = true
        panel.orderFront(nil)
        model.start()
        defer {
            model.stop()
            panel.orderOut(nil)
        }
        let initial = panel.frame
        model.toggle(.memory)
        try await Task.sleep(nanoseconds: 500_000_000)
        let expanded = panel.frame
        XCTAssertGreaterThan(expanded.height, initial.height)
        for section in [StatusSection.cpu, .memory, .gpu, .network, .memory] {
            model.toggle(section)
            try await Task.sleep(nanoseconds: 55_000_000)
            XCTAssertEqual(panel.frame.maxX, initial.maxX)
            XCTAssertEqual(panel.frame.maxY, initial.maxY)
        }
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(panel.frame, expanded)
        model.toggle(.memory)
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(panel.frame, initial)
    }

    @MainActor
    func testInlineSettingsStayInTheSamePanelAtTheScreenEdge() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 26)
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: {})
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.ignoresMouseEvents = true
        panel.orderFront(nil)
        model.start()
        defer {
            model.stop()
            panel.orderOut(nil)
        }
        let initial = panel.frame
        model.toggleSettings()
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(panel.frame.maxY, initial.maxY)
        XCTAssertEqual(panel.frame.maxX, initial.maxX)
        XCTAssertGreaterThan(panel.frame.height, initial.height)
        XCTAssertNil(model.expanded)
        model.toggleSettings()
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(panel.frame, initial)
    }

    func testAccordion() {
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        XCTAssertNil(model.expanded)
        for section in StatusSection.allCases {
            model.toggle(section)
            XCTAssertEqual(model.expanded, section)
        }
        model.toggle(.power)
        XCTAssertNil(model.expanded)
        model.stop()
    }

    @MainActor
    func testCachedDetailsSurviveSettingsSwitchesAndReopening() {
        let model = StatusModel(network: NetworkReading(speed: Traffic(upload: 4000)), fans: FanControl())
        model[.cpu].readings.power.cpu = 8
        model[.gpu].readings.power.gpu = 2
        model[.memory].readings.overview = StatusOverview(usedMemory: 12e9, totalMemory: 32e9)
        model[.power].readings.overview = StatusOverview(temperature: 39, systemWatts: 25.65, usesDCInput: true)
        for section in StatusSection.allCases {
            model.toggle(section)
            XCTAssertEqual(model.expanded, section)
            model.toggleSettings()
            XCTAssertEqual(model.selection, .settings)
            XCTAssertNil(model.expanded)
            model.toggleSettings()
            XCTAssertEqual(model.selection, .overview)
            model.collapse()
        }
        XCTAssertEqual(model[.cpu].readings.power.cpu, 8)
        XCTAssertEqual(model[.gpu].readings.power.gpu, 2)
        XCTAssertEqual(model[.memory].readings.overview.memoryUsage, 0.375)
        XCTAssertEqual(model[.power].readings.overview.systemWatts, 25.65)
        XCTAssertTrue(model[.power].readings.overview.usesDCInput)
        XCTAssertEqual(model.network.reading.speed.upload, 4000)
    }

    @MainActor
    private func startAndWaitForBaseline(_ model: StatusModel) async {
        let ready = expectation(description: "first background sample")
        let token = model[.memory].$readings.dropFirst().prefix(1).sink { _ in ready.fulfill() }
        model.start()
        await fulfillment(of: [ready], timeout: 3)
        token.cancel()
    }

    @MainActor
    func testOpenCloseAndRapidSwitchesNeverAddSamples() async throws {
        var settings = RefreshIntervals()
        for section in StatusSection.allCases { settings[section] = .five }
        let model = StatusModel(network: NetworkReading(), fans: FanControl(), intervals: settings)
        var counts: [StatusSection: Int] = [:]
        let tokens = StatusSection.hardware.map { section in
            model[section].$readings.dropFirst().sink { _ in counts[section, default: 0] += 1 }
        }
        await startAndWaitForBaseline(model)
        model.start()
        defer { tokens.forEach { $0.cancel() }; model.stop() }
        try await Task.sleep(nanoseconds: 450_000_000)
        let memory = try XCTUnwrap(model[.memory].readings.memory)
        XCTAssertNotNil(model[.power].readings.timing)
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 26)
        for _ in 0..<3 {
            let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: {})
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            panel.ignoresMouseEvents = true
            panel.orderFront(nil)
            for section in StatusSection.allCases {
                model.toggle(section)
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            panel.orderOut(nil)
            panel.contentView = nil
            model.collapse()
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        for section in StatusSection.hardware { XCTAssertEqual(counts[section], 1) }
        XCTAssertEqual(model[.memory].readings.memory?.used, memory.used)
        XCTAssertNil(model.expanded)
    }

    func testOneTickContainsTheDetailsOfOnlyTheDueCards() throws {
        let sampler = HardwareSampler()
        for section in StatusSection.hardware {
            let samples = sampler.read(section.mask)
            XCTAssertEqual(Array(samples.keys), [section])
            let data = try XCTUnwrap(samples[section])
            XCTAssertEqual(data.timing != nil, section == .power)
            XCTAssertEqual(data.gpu != nil, section == .gpu)
            XCTAssertEqual(data.memory != nil, section == .memory)
            if section != .cpu { XCTAssertTrue(data.groups.isEmpty) }
            if section != .power { XCTAssertTrue(data.fans.isEmpty) }
        }
        XCTAssertTrue(sampler.read(StatusSection.network.mask).isEmpty)
    }

    func testSharedReadingsAndIndependentComponentPower() throws {
        let sampler = HardwareSampler()
        let mask = StatusSection.hardware.reduce(UInt32(0)) { $0 | $1.mask }
        let initial = sampler.read(mask)
        let uptime = try XCTUnwrap(initial[.power]?.timing?.uptime)
        XCTAssertNil(initial[.cpu]?.power.cpu)
        Thread.sleep(forTimeInterval: 0.25)
        let samples = sampler.read(mask)
        let cpu = try XCTUnwrap(samples[.cpu])
        let gpu = try XCTUnwrap(samples[.gpu])
        let memory = try XCTUnwrap(samples[.memory])
        let power = try XCTUnwrap(samples[.power])
        XCTAssertTrue(try XCTUnwrap(power.timing?.uptime) > uptime)
        if let battery = power.timing?.battery, !battery.onBattery { XCTAssertNil(battery.remaining) }
        XCTAssertNotNil(cpu.overview.cpuUsage)
        XCTAssertEqual(cpu.temperatures.cpu, power.temperatures.cpu)
        XCTAssertEqual(cpu.power.cpu, power.power.cpu)
        XCTAssertEqual(gpu.power.gpu, power.power.gpu)
        XCTAssertEqual(gpu.power.ane, power.power.ane)
        XCTAssertEqual(gpu.temperatures.gpu, power.temperatures.gpu)
        XCTAssertEqual(memory.temperatures.memory, power.temperatures.memory)
        XCTAssertEqual(memory.power.memory, power.power.memory)
        XCTAssertEqual(memory.overview.usedMemory, memory.memory?.used)
        XCTAssertEqual(memory.overview.totalMemory, Double(ProcessInfo.processInfo.physicalMemory))
        XCTAssertNil(cpu.power.gpu)
        XCTAssertNil(gpu.power.memory)
        XCTAssertNil(memory.power.ane)
        XCTAssertNil(power.cpu)
    }

    func testMonitorStopsImmediatelyAndDiscardsInFlightResult() {
        let queue = DispatchQueue(label: "test.sampling")
        let started = expectation(description: "read started")
        let unexpected = expectation(description: "result after sleep")
        unexpected.isInverted = true
        let gate = DispatchSemaphore(value: 0)
        var monitor: Monitor? = Monitor(queue: queue, intervals: RefreshIntervals(), read: { _ in
            started.fulfill()
            gate.wait()
            return [:]
        }, receive: { _ in unexpected.fulfill() })
        wait(for: [started], timeout: 3)
        XCTAssertNotNil(monitor)
        monitor = nil
        gate.signal()
        wait(for: [unexpected], timeout: 0.25)
    }

    func testRefreshIntervalsPersistIndependentlyAndReset() {
        let suite = "mstats.refresh.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = RefreshSettings(defaults: defaults)
        var changes: [RefreshIntervals] = []
        settings.onChange = { changes.append($0) }
        for section in StatusSection.allCases { XCTAssertEqual(settings.intervals[section], .one) }

        settings.intervals[.network] = .five
        settings.intervals[.power] = .three
        let reopened = RefreshSettings(defaults: defaults)
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.last, reopened.intervals)
        XCTAssertEqual(reopened.intervals[.network], .five)
        XCTAssertEqual(reopened.intervals[.power], .three)
        XCTAssertEqual(reopened.intervals[.cpu], .one)
        settings.intervals = RefreshIntervals()
        XCTAssertEqual(RefreshSettings(defaults: defaults).intervals, RefreshIntervals())
        XCTAssertEqual(changes.last, RefreshIntervals())
    }

    func testRenamedAppImportsTheNewestAvailableSettingsOnlyOnce() {
        let suite = "mstats.refresh.tests.\(UUID().uuidString)"
        let older = suite + ".original"
        let recent = suite + ".recent"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            for domain in [suite, older, recent] { defaults.removePersistentDomain(forName: domain) }
        }
        defaults.setPersistentDomain(["refreshIntervals": ["cpu": 3]], forName: older)
        defaults.setPersistentDomain(["refreshIntervals": ["cpu": 2, "network": 5]], forName: recent)
        let previous = [recent, older]
        let settings = RefreshSettings(defaults: defaults, previousDomains: previous)
        XCTAssertEqual(settings.intervals[.cpu], .two)
        XCTAssertEqual(settings.intervals[.network], .five)
        defaults.removePersistentDomain(forName: recent)
        XCTAssertEqual(RefreshSettings(defaults: defaults, previousDomains: previous).intervals, settings.intervals)
        settings.intervals = RefreshIntervals()
        XCTAssertEqual(RefreshSettings(defaults: defaults, previousDomains: previous).intervals, RefreshIntervals())
        defaults.removePersistentDomain(forName: suite)
        XCTAssertEqual(RefreshSettings(defaults: defaults, previousDomains: previous).intervals[.cpu], .three)
    }

    func testLongRefreshIntervalsMigrateToFiveSecondsAndPersist() {
        let suite = "mstats.refresh.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["cpu": 2, "gpu": 10, "memory": 30, "network": 60, "power": 3], forKey: "refreshIntervals")

        let settings = RefreshSettings(defaults: defaults)
        XCTAssertEqual(StatusSection.allCases.map { settings.intervals[$0].rawValue }, [2, 5, 5, 5, 3])
        XCTAssertEqual(defaults.dictionary(forKey: "refreshIntervals") as? [String: Int],
                       ["cpu": 2, "gpu": 5, "memory": 5, "network": 5, "power": 3])
        XCTAssertEqual(RefreshSettings(defaults: defaults).intervals, settings.intervals)
    }

    func testEveryRefreshChoiceSchedulesHardwareAtTheConfiguredInterval() {
        XCTAssertEqual(RefreshInterval.allCases.map(\.rawValue), [1, 2, 3, 5])
        for interval in RefreshInterval.allCases {
            var settings = RefreshIntervals()
            for section in StatusSection.allCases { settings[section] = interval }
            var panel = SamplingSchedule(panel: settings)
            let start = panel.deadline
            for tick in 0...2 {
                let time = start + .seconds(tick * interval.rawValue)
                XCTAssertEqual(panel.deadline, time)
                XCTAssertEqual(panel.takeDue(at: time), StatusSection.cpu.mask | StatusSection.gpu.mask |
                               StatusSection.memory.mask | StatusSection.power.mask)
            }
        }
    }

    func testChangingOneIntervalPreservesOtherHardwareDeadlines() {
        var intervals = RefreshIntervals()
        for section in StatusSection.allCases { intervals[section] = .five }
        var schedule = SamplingSchedule(panel: intervals)
        let start = schedule.deadline
        let gpu = StatusSection.gpu.mask
        let others = StatusSection.cpu.mask | StatusSection.memory.mask | StatusSection.power.mask
        XCTAssertEqual(schedule.takeDue(at: start), others | gpu)

        intervals[.gpu] = .two
        let change = start + .milliseconds(1250)
        schedule.update(panel: intervals, at: change)
        XCTAssertEqual(schedule.deadline, change)
        XCTAssertEqual(schedule.takeDue(at: change), gpu)
        XCTAssertEqual(schedule.deadline, change + .seconds(2))
        XCTAssertEqual(schedule.takeDue(at: change + .seconds(2)), gpu)
        XCTAssertEqual(schedule.deadline, start + .seconds(5))
        XCTAssertEqual(schedule.takeDue(at: start + .seconds(5)), others)
        XCTAssertEqual(schedule.deadline, change + .seconds(4))
        XCTAssertEqual(schedule.takeDue(at: change + .seconds(4)), gpu)

        intervals[.network] = .one
        schedule.update(panel: intervals, at: start + .seconds(6))
        XCTAssertEqual(schedule.deadline, change + .seconds(6))
    }

    func testNonUniformIntervalsCombineOnlyDueHardwareReads() {
        var intervals = RefreshIntervals()
        intervals[.cpu] = .two
        intervals[.gpu] = .three
        intervals[.memory] = .five
        intervals[.power] = .one
        var schedule = SamplingSchedule(panel: intervals)
        let start = schedule.deadline
        let cpu = StatusSection.cpu.mask, gpu = StatusSection.gpu.mask
        let memory = StatusSection.memory.mask, power = StatusSection.power.mask
        let all = cpu | gpu | memory | power
        let expected: [(Int, UInt32)] = [(0, all), (1, power), (2, cpu | power), (3, gpu | power),
                                         (4, cpu | power), (5, memory | power), (6, cpu | gpu | power),
                                         (7, power), (8, cpu | power), (9, gpu | power), (10, cpu | memory | power)]
        for (second, mask) in expected {
            let time = start + .seconds(second)
            XCTAssertEqual(schedule.deadline, time)
            XCTAssertEqual(schedule.takeDue(at: time), mask)
        }
        XCTAssertEqual(schedule.takeDue(at: start + .seconds(31)), all)
        XCTAssertEqual(schedule.deadline, start + .seconds(32))
    }

    @MainActor
    func testBackgroundTimerWorksWithoutAnyPanelAndKeepsCadenceAcrossClicks() async throws {
        var settings = RefreshIntervals()
        settings[.memory] = .two
        settings[.gpu] = .three
        settings[.power] = .five
        let model = StatusModel(network: NetworkReading(), fans: FanControl(), intervals: settings)
        var ticks = [StatusSection: [TimeInterval]]()
        let tokens = StatusSection.hardware.map { section in
            model[section].$readings.dropFirst().sink { _ in
                ticks[section, default: []].append(ProcessInfo.processInfo.systemUptime)
            }
        }
        await startAndWaitForBaseline(model)
        defer { tokens.forEach { $0.cancel() }; model.stop() }
        try await Task.sleep(nanoseconds: 1_350_000_000)
        let usage = try XCTUnwrap(model[.cpu].readings.cpu?.totalUsage)
        model.toggle(.cpu)
        model.toggle(.gpu)
        model.collapse()
        model.toggle(.cpu)
        XCTAssertEqual(model[.cpu].readings.cpu?.totalUsage, usage)
        model.collapse()
        try await Task.sleep(nanoseconds: 1_050_000_000)
        let cpu = try XCTUnwrap(ticks[.cpu])
        XCTAssertEqual(cpu.count, 3)
        for (before, after) in zip(cpu, cpu.dropFirst()) {
            XCTAssertEqual(after - before, 1, accuracy: 0.25)
        }
        XCTAssertEqual(ticks[.memory]?.count, 2)
        XCTAssertEqual(ticks[.gpu]?.count, 1)
        XCTAssertEqual(ticks[.power]?.count, 1)
    }

    @MainActor
    func testChangingOneModuleInBackgroundAndSleepReset() async throws {
        var settings = RefreshIntervals()
        for section in StatusSection.hardware { settings[section] = .five }
        let model = StatusModel(network: NetworkReading(), fans: FanControl(), intervals: settings)
        await startAndWaitForBaseline(model)
        defer { model.stop() }
        try await Task.sleep(nanoseconds: 150_000_000)
        let uptime = try XCTUnwrap(model[.power].readings.timing?.uptime)
        let before = try XCTUnwrap(model[.memory].readings.memory?.used)
        settings[.cpu] = .two
        model.setIntervals(settings)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNotNil(model[.cpu].readings.cpu)
        XCTAssertEqual(model[.power].readings.timing?.uptime, uptime)
        XCTAssertEqual(model[.memory].readings.memory?.used, before)
        model.stop()
        XCTAssertNil(model[.power].readings.timing)
        XCTAssertNil(model[.cpu].readings.cpu)
        await startAndWaitForBaseline(model)
        XCTAssertNil(model[.cpu].readings.overview.cpuUsage)
        XCTAssertNotNil(model[.memory].readings.memory)
    }

    func testStatusBarRefreshesEverySecond() {
        let samples = expectation(description: "three updates")
        samples.expectedFulfillmentCount = 3
        var times: [TimeInterval] = []
        let monitor = NetworkMonitor()
        monitor.onChange = { _ in
            times.append(ProcessInfo.processInfo.systemUptime)
            samples.fulfill()
        }
        withExtendedLifetime(monitor) { wait(for: [samples], timeout: 4) }
        for (before, after) in zip(times, times.dropFirst()) {
            XCTAssertEqual(after - before, 1, accuracy: 0.25)
        }
    }

}
