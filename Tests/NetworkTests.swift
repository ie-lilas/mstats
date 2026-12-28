import AppKit
import Combine
import XCTest

final class NetworkTests: XCTestCase {
    @MainActor
    func testMenuDotsFollowEachDirectionIndependently() throws {
        let view = SpeedView(frame: NSRect(x: 0, y: 0, width: SpeedView.width, height: 22))
        let pixels = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        func checkDots(_ upload: NSColor, _ download: NSColor, line: UInt = #line) throws {
            view.cacheDisplay(in: view.bounds, to: pixels)
            for (row, expected) in [(0.25, upload), (0.75, download)] {
                let y = Int(Double(pixels.pixelsHigh) * row)
                let actual = try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 10, y: y)?.usingColorSpace(.sRGB))
                let color = try XCTUnwrap(expected.usingColorSpace(.sRGB))
                XCTAssertEqual(actual.redComponent, color.redComponent, accuracy: 0.03, line: line)
                XCTAssertEqual(actual.greenComponent, color.greenComponent, accuracy: 0.03, line: line)
                XCTAssertEqual(actual.blueComponent, color.blueComponent, accuracy: 0.03, line: line)
            }
        }
        try checkDots(.white, .white)
        XCTAssertEqual(view.descriptionForAccessibility, "上传 0 B/s，下载 0 B/s")
        XCTAssertTrue(view.update(Traffic(upload: 1)))
        try checkDots(.systemRed, .white)
        XCTAssertEqual(view.descriptionForAccessibility, "上传 1 B/s，下载 0 B/s")
        XCTAssertTrue(view.update(Traffic(download: 1)))
        try checkDots(.white, .systemBlue)
        XCTAssertEqual(view.descriptionForAccessibility, "上传 0 B/s，下载 1 B/s")
        XCTAssertTrue(view.update(Traffic(upload: 1000, download: 2000)))
        try checkDots(.systemRed, .systemBlue)
        XCTAssertFalse(view.update(Traffic(upload: 1001, download: 2001)))
        XCTAssertTrue(view.update(Traffic()))
        try checkDots(.white, .white)
        XCTAssertEqual(view.descriptionForAccessibility, "上传 0 B/s，下载 0 B/s")
        XCTAssertFalse(view.update(Traffic()))
    }

    func testInterfaceRowCombinesTypeAndDeviceNameOnce() {
        var details = NetworkDetails()
        XCTAssertNil(details.interfaceName(nil))
        XCTAssertEqual(details.interfaceName("en0"), "en0")
        details.info = InterfaceInfo(name: "以太网", enabled: true, dns: "")
        XCTAssertEqual(details.interfaceName("en0"), "以太网 (en0)")
        details.info?.name = "Wi-Fi"
        XCTAssertEqual(details.interfaceName("en1"), "Wi-Fi (en1)")
        details.info?.name = "utun12"
        XCTAssertEqual(details.interfaceName("utun12"), "utun12")
    }

    func testActiveInterfaceAndInvalidRoute() {
        let net = ms_network_create()!
        defer { ms_network_destroy(net) }
        XCTAssertFalse(ms_network_read(net).valid)
        let state = ["State:/Network/Global/IPv4": ["PrimaryInterface": "lo0"],
                     "State:/Network/Global/IPv6": ["PrimaryInterface": "en0"]] as CFDictionary
        XCTAssertEqual(String(cString: ms_network_route(net, state, NetworkMonitor.routes, false)), "lo0")
        let sample = ms_network_read(net)
        XCTAssertTrue(sample.valid)
        XCTAssertEqual(sample.up, 0)
        XCTAssertEqual(sample.down, 0)
        let ipv6 = ["State:/Network/Global/IPv6": ["PrimaryInterface": "lo0"]] as CFDictionary
        XCTAssertEqual(String(cString: ms_network_route(net, ipv6, NetworkMonitor.routes, false)), "lo0")
        XCTAssertNil(ms_network_route(net, nil, NetworkMonitor.routes, false))
        let missing = ms_network_read(net)
        XCTAssertFalse(missing.valid)
        XCTAssertEqual(missing.uploaded, 0)
        XCTAssertEqual(missing.downloaded, 0)
    }

    func testSlowNetworkSamplesStartAtRouteChangeAndWake() {
        let net = NetworkMonitor(interval: .five)
        var baselines: [NetworkReading] = []
        net.onChange = { baselines.append($0) }
        net.updateRoute(nil, reset: true)
        let loopback = ["State:/Network/Global/IPv4": ["PrimaryInterface": "lo0"]] as CFDictionary
        net.updateRoute(loopback)
        net.updateRoute(loopback)
        XCTAssertEqual(baselines.count, 2)
        XCTAssertEqual(net.reading.interface, "lo0")
        XCTAssertEqual(net.reading.speed, Traffic())
        net.reset()
        XCTAssertEqual(baselines.count, 3)
        net.setInterval(.two)
        net.setInterval(.two)
        XCTAssertEqual(baselines.count, 4)
    }

    func testWakeResetsTheRateAndResumesWithOneBaseline() {
        let net = NetworkMonitor()
        var ticks = 0
        net.onChange = { _ in ticks += 1 }
        net.pause()
        net.reset()
        XCTAssertEqual(ticks, 0)
        net.resume()
        XCTAssertEqual(ticks, 1)
        XCTAssertEqual(net.reading.speed, Traffic())
    }

    func testTotalBytesUseDecimalUnitsWithoutSpeedSuffix() {
        XCTAssertEqual(Traffic.amount(0), "0 B")
        XCTAssertEqual(Traffic.amount(999), "999 B")
        XCTAssertEqual(Traffic.amount(1_000), "1.00 KB")
        XCTAssertEqual(Traffic.amount(999_994), "999.99 KB")
        XCTAssertEqual(Traffic.amount(999_995), "1.00 MB")
        XCTAssertEqual(Traffic.amount(932_040_000), "932.04 MB")
        XCTAssertEqual(Traffic.amount(3_030_000_000), "3.03 GB")
        XCTAssertEqual(Traffic.amount(23_670_000_000_000), "23.67 TB")
        XCTAssertEqual(Traffic.amount(.max), "9.22 EB")
    }

    func testTrafficMeterIsSharedAndDoesNotRefreshLiveSpeedOnReset() {
        let monitor = NetworkMonitor(interval: .five)
        let model = StatusModel(network: monitor, fans: FanControl(), intervals: RefreshIntervals())
        let totals = Traffic(upload: 5800, download: 8912)
        let speed = Traffic(upload: 700, download: 1100)
        model.network.reading = NetworkReading(speed: speed)
        var ticks = 0
        monitor.onChange = { _ in ticks += 1 }
        monitor.meter.updateTotals(totals)
        model.toggle(.network)
        model.collapse()
        model.toggle(.network)
        XCTAssertEqual(model.network.meter.totals, totals)
        model.network.meter.clearTotals()
        XCTAssertEqual(monitor.meter.totals, Traffic())
        XCTAssertEqual(model.network.reading.speed, speed)
        XCTAssertEqual(monitor.interval, .five)
        XCTAssertEqual(ticks, 0)
        XCTAssertEqual(model.expanded, .network)
        let next = Traffic(download: 67)
        monitor.meter.updateTotals(next)
        XCTAssertEqual(model.network.meter.totals, next)
    }

    @MainActor
    func testResetButtonClearsOnlyTheExpandedCardTotals() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let placement = PanelPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 24)
        let speed = Traffic(upload: 844, download: 2000)
        let model = StatusModel(network: NetworkReading(speed: speed), fans: FanControl())
        let panel = StatusPanel(model: model, placement: placement, settings: RefreshSettings(), onDismiss: {})
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        let totals = Traffic(upload: 932_040_000, download: 3_030_000_000)
        model.network.meter.updateTotals(totals)
        try await Task.sleep(nanoseconds: 300_000_000)
        func click(trailing: CGFloat, top: CGFloat) {
            let location = NSPoint(x: panel.frame.width - trailing, y: panel.frame.height - top)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1)!
                panel.sendEvent(event)
            }
        }
        click(trailing: 29, top: 181)
        try await Task.sleep(nanoseconds: 420_000_000)
        XCTAssertEqual(model.expanded, .network)
        XCTAssertEqual(model.network.meter.totals, totals)
        click(trailing: 38, top: 220)
        XCTAssertEqual(model.network.meter.totals, Traffic())
        XCTAssertEqual(model.expanded, .network)
        XCTAssertEqual(model.network.reading.speed, speed)
        model.network.meter.updateTotals(totals)
        click(trailing: 29, top: 181)
        XCTAssertNil(model.expanded)
        XCTAssertEqual(model.network.meter.totals, totals)
    }

    func testSpeedUnits() {
        XCTAssertEqual(Traffic.speed(0), "0 B/s")
        XCTAssertEqual(Traffic.speed(350), "350 B/s")
        XCTAssertEqual(Traffic.speed(999), "999 B/s")
        XCTAssertEqual(Traffic.speed(1_000), "1 KB/s")
        XCTAssertEqual(Traffic.speed(999_499), "999 KB/s")
        XCTAssertEqual(Traffic.speed(999_500), "1.0 MB/s")
        XCTAssertEqual(Traffic.speed(1_600_000), "1.6 MB/s")
        XCTAssertEqual(Traffic.speed(99_999_999), "100 MB/s")
        XCTAssertEqual(Traffic.speed(999_999_999), "1.0 GB/s")
    }

    func testOnlyVisibleSpeedChangesRefreshLabels() {
        let model = NetworkModel(NetworkReading(interface: "en0", speed: Traffic(upload: 1500)))
        var titles = 0
        var details = 0
        let labels = model.speeds.objectWillChange.sink { titles += 1 }
        let info = model.objectWillChange.sink { details += 1 }
        defer { labels.cancel(); info.cancel() }

        model.reading = NetworkReading(interface: "en0", speed: Traffic(upload: 2500))
        XCTAssertEqual(titles, 0)
        model.reading = NetworkReading(interface: "en0", speed: Traffic(upload: 2501))
        XCTAssertEqual(model.speeds.rates.up.text, "3 KB/s")
        XCTAssertEqual(titles, 1)
        XCTAssertEqual(details, 0)
        model.details.publicIP = "203.0.113.16"
        XCTAssertEqual(titles, 1)
        XCTAssertEqual(details, 1)
    }

    func testLocalInterfaceInfoCanBeReadRepeatedly() {
        let interface = ms_interface_create("lo0")!
        defer { ms_interface_destroy(interface) }
        let first = ms_interface_read(interface)
        let enabled = first.enabled
        XCTAssertEqual(ms_interface_read(interface).enabled, enabled)
    }

    func testAddressResponse() {
        let url = URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        for address in ["192.0.2.3", "2001:db8::1"] {
            XCTAssertEqual(NetworkDetailsReader.address(data: Data((address + "\n").utf8), response: response), address)
        }
        XCTAssertNil(NetworkDetailsReader.address(data: Data("<html>".utf8), response: response))
        XCTAssertNil(NetworkDetailsReader.address(data: Data("192.0.2.4".utf8), response: nil))
    }

    func testNetworkStatusUsesTheInterfaceAndExistingPublicAddress() {
        var details = NetworkDetails()
        XCTAssertEqual(details.status(interface: nil).rawValue, "未连接")
        XCTAssertEqual(details.status(interface: "en0").rawValue, "已连接")
        details.publicIP = "203.0.113.16"
        XCTAssertEqual(details.status(interface: "en0").rawValue, "已联网")
        details.info = InterfaceInfo(name: "en0", enabled: false, dns: "")
        XCTAssertEqual(details.status(interface: "en0").rawValue, "未连接")
    }

    func testInterfaceLossClearsOldDetails() {
        let model = StatusModel(network: NetworkReading(), fans: FanControl())
        model.toggle(.network)
        defer { model.stop() }
        model.network.reading = NetworkReading(interface: "en0")
        model.network.details = NetworkDetails(info: InterfaceInfo(name: "en0", enabled: true, dns: ""),
                                               publicIP: "203.0.113.16")
        model.updateNetwork(NetworkReading())
        XCTAssertNil(model.network.details.info)
        XCTAssertNil(model.network.details.publicIP)
        XCTAssertEqual(model.network.details.status(interface: model.network.reading.interface), .disconnected)
    }
}
