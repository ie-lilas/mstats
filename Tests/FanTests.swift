import AppKit
import Combine
import SwiftUI
import XCTest

final class FanTests: XCTestCase {
    func testAStoppedFanCanEnterManualMode() throws {
        let range = try XCTUnwrap(Fan.controlRange(minimum: 0, maximum: 4800))
        XCTAssertFalse(range.contains(0))
        let stopped = Fan(id: 0, name: "风扇", rpm: 0, range: range, manualTarget: nil)
        let target = stopped.manualSpeed(in: range)
        XCTAssertTrue(range.contains(target))
        XCTAssertLessThan(target, range.upperBound)
    }

    func testFanSnapshotUsesControllerLimitsAndManualTarget() {
        var input = MSSample()
        let fans = [
            MSFan(index: 0, rpm: 1200, minimum: 1000, maximum: 4000, target: 1300),
            MSFan(index: 1, rpm: 900, minimum: -1, maximum: 3900, target: -1)
        ]
        let result = fans.withUnsafeBufferPointer { buffer in
            input.fans = buffer.baseAddress
            input.fan_count = buffer.count
            return input.readings(for: .power).fans
        }
        XCTAssertEqual(result.map(\.name), ["左风扇", "右风扇"])
        XCTAssertEqual(result.map(\.rpm), [1200, 900])
        XCTAssertEqual(result.map(\.manualTarget), [1300, nil])
        XCTAssertEqual(result.map(\.maximum), [4000, 3900])
        XCTAssertEqual(result.first?.range, 1000...4000)
        XCTAssertNil(result.last?.range)
        XCTAssertEqual(result.map { percentage($0.speedFraction) }, ["30%", "23%"])
    }

    func testFanSpeedUsesMaximumRPMIndependentOfControlRange() {
        let fan = Fan(id: 0, name: "左风扇", rpm: 1050, range: 1000...3500, manualTarget: 3200)
        XCTAssertEqual(fan.speedFraction, 0.3)
        let stopped = Fan(id: 1, name: "右风扇", rpm: 0, range: nil, manualTarget: nil, maximum: 3500)
        XCTAssertEqual(stopped.speedFraction, 0)
        let unknown = Fan(id: 2, name: "风扇", rpm: 1000, range: nil, manualTarget: nil, maximum: 0)
        XCTAssertNil(unknown.speedFraction)
    }

    func testManualAndAutomaticTargetsAreDistinct() {
        XCTAssertEqual(FanServiceIdentity.automatic, -1)
        XCTAssertNil(Fan.controlRange(minimum: 1000, maximum: 1000))
        XCTAssertEqual(Fan.controlRange(minimum: 900.01, maximum: 1000), 901...1000)
    }

    func testManualTargetsReserveMaximumForFullSpeed() {
        let range = 1000...4000
        let full = Fan(id: 0, name: "风扇", rpm: 4000, range: range, manualTarget: 4000)
        XCTAssertEqual(Fan.manualRange(in: range), 1000...3999)
        XCTAssertEqual(full.manualSpeed(in: range), 3999)
        XCTAssertEqual(Fan.manualRange(in: 1000...1001), 1000...1000)
    }

    @MainActor
    func testSliderOnlyCommitsChangedSpeedOnRelease() async throws {
        var commits = [Int]()
        let slider = FanSpeedSlider(name: "风扇", range: 1000...3624, rpm: 1000) { commits.append($0) }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 261, height: 22),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.contentView = NSHostingView(rootView: slider.frame(width: 261))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 100_000_000)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) {
            let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 11), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }
        mouse(.leftMouseDown, 9)
        mouse(.leftMouseDragged, 50)
        mouse(.leftMouseDragged, 94)
        XCTAssertTrue(commits.isEmpty)
        mouse(.leftMouseUp, 94)
        XCTAssertEqual(commits, [2312])
        mouse(.leftMouseDown, 12)
        mouse(.leftMouseUp, 12)
        XCTAssertEqual(commits, [2312])
    }

    @MainActor
    func testSliderHasNoFocusRingAndStillHandlesArrowKeys() async throws {
        var commits = [Int]()
        let slider = FanSpeedSlider(name: "左风扇", range: 1000...3624, rpm: 1830) { commits.append($0) }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 261, height: 22),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.contentView = NSHostingView(rootView: slider.frame(width: 261))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 100_000_000)
        window.selectNextKeyView(nil)
        let target = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertEqual(target.focusRingType, .none)
        for (symbol, code) in [(NSRightArrowFunctionKey, 124), (NSLeftArrowFunctionKey, 123)] {
            let key = String(UnicodeScalar(symbol)!)
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code))!
            window.sendEvent(event)
        }
        XCTAssertEqual(commits, [1831, 1829])
        XCTAssertEqual(target.focusRingType, .none)
    }

    func testSliderKeepsBothEndsInsideItsBounds() {
        let scale = FanSliderScale(range: 1000...3624, width: 188)
        XCTAssertEqual(scale.center(1000), 9)
        XCTAssertEqual(scale.center(2312), 94)
        XCTAssertEqual(scale.center(3624), 179)
        XCTAssertEqual(scale.target(start: 94, end: -100, rpm: 2312), 1000)
        XCTAssertEqual(scale.target(start: 94, end: 320, rpm: 2312), 3624)
        XCTAssertEqual(scale.target(start: 94, end: 94, rpm: 1000), 2312)
    }

    func testSliderDoesNotJumpWhenGrabbedOffCenter() {
        let scale = FanSliderScale(range: 1000...3624, width: 188)
        for rpm in scale.range {
            let grip = scale.center(rpm) + 7
            XCTAssertEqual(scale.target(start: grip, end: grip, rpm: rpm), rpm)
        }
        XCTAssertEqual(scale.target(start: 16, end: 101, rpm: 1000), 2312)
    }

    private let left = Fan(id: 0, name: "左风扇", rpm: 1100, range: 1000...4000, manualTarget: nil)
    private let right = Fan(id: 1, name: "右风扇", rpm: 1200, range: 1000...4000, manualTarget: nil)

    @MainActor
    func testUnavailableServiceReleasesBothFansAndNeverSendsLateWrites() async throws {
        let helper = FakeHelper(readDelay: .milliseconds(350))
        let control = FanControl(channel: helper.channel())
        control.set(left, rpm: 1200)
        control.set(right, rpm: 1400)
        XCTAssertTrue(control.isPending(left))
        XCTAssertTrue(control.isPending(right))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(control.isPending(left))
        XCTAssertFalse(control.isPending(right))
        XCTAssertTrue(control.needsRepair)
        XCTAssertTrue(control.error?.contains("超时") == true)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(helper.writes.isEmpty)
        XCTAssertNil(control.target(for: left))
    }

    @MainActor
    func testLateWriteReplyCannotReplaceTimeoutOrRestartSpinner() async throws {
        let helper = FakeHelper(writeDelay: .milliseconds(360))
        let control = FanControl(channel: helper.channel())
        control.set(left, rpm: 1700)
        try await Task.sleep(nanoseconds: 550_000_000)
        XCTAssertFalse(control.isPending(left))
        XCTAssertTrue(control.needsRepair)
        XCTAssertTrue(control.error?.contains("超时") == true)
        XCTAssertNil(control.target(for: left))
        XCTAssertEqual(helper.writes, [1700])
    }

    @MainActor
    func testProbeOnlyAndConfirmedModeWithoutPolling() async throws {
        let helper = FakeHelper()
        let channel = helper.channel()
        let result = await withCheckedContinuation { continuation in
            channel.send(id: 0, rpm: nil) { continuation.resume(returning: $0) }
        }
        guard case .status(let status) = result else { return XCTFail("No read-only response") }
        XCTAssertEqual(status.rpm, 1100)
        XCTAssertEqual(status.target, -1)
        XCTAssertTrue(helper.writes.isEmpty)
        let control = FanControl(channel: channel)
        control.set(left, rpm: 1400)
        control.set(left, rpm: 1500)
        XCTAssertEqual(control.pendingRPM(for: left), 1400)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(control.pendingRPM(for: left))
        XCTAssertFalse(control.isPending(left))
        XCTAssertEqual(control.target(for: left), 1400)
        XCTAssertEqual(helper.writes, [1400])
        XCTAssertNil(control.error)
        control.receivedSample()
        XCTAssertNil(control.target(for: left))
        control.set(left, rpm: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(helper.writes, [1400, -1])
        XCTAssertFalse(control.needsRepair)
        XCTAssertNil(control.target(for: left))
    }

    @MainActor
    func testInterruptedConnectionClearsPendingAndAllowsRetry() async throws {
        let helper = FakeHelper()
        let control = FanControl(channel: helper.channel())
        control.set(left, rpm: 2000)
        control.disconnect()
        XCTAssertFalse(control.isPending(left))
        control.set(left, rpm: 2200)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(control.isPending(left))
        XCTAssertEqual(control.target(for: left), 2200)
        XCTAssertNil(control.error)
        XCTAssertEqual(helper.writes, [2200])
    }

    @MainActor
    func testRejectedModeEndsWaitWithoutSuggestingServiceRepair() async throws {
        let helper = FakeHelper(result: .modeRejected)
        let control = FanControl(channel: helper.channel())
        control.set(left, rpm: 1500)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(control.isPending(left))
        XCTAssertTrue(control.error?.contains("手动模式") == true)
        XCTAssertFalse(control.needsRepair)
        XCTAssertNil(control.target(for: left))
        XCTAssertEqual(helper.writes, [1500])
    }
}

// Run the real XPC protocol over an anonymous endpoint with no hardware access.
private final class FakeHelper: NSObject, NSXPCListenerDelegate, FanService {
    private let listener = NSXPCListener.anonymous()
    private let readDelay: DispatchTimeInterval
    private let writeDelay: DispatchTimeInterval
    private let result: FanResult
    private(set) var writes = [Int]()

    init(readDelay: DispatchTimeInterval = .seconds(0), writeDelay: DispatchTimeInterval = .seconds(0),
         result: FanResult = .applied) {
        self.readDelay = readDelay
        self.writeDelay = writeDelay
        self.result = result
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    func channel() -> FanChannel {
        FanChannel(probeTimeout: .milliseconds(140), writeTimeout: .milliseconds(160)) {
            NSXPCConnection(listenerEndpoint: self.listener.endpoint)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: FanService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func inspect(_ id: Int, reply: @escaping (Int, Int, Int, Int, Int) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + readDelay) {
            reply(FanResult.applied.rawValue, 1100, 1000, 4000, -1)
        }
    }

    func apply(_ id: Int, rpm: Int, deadline: UInt64, reply: @escaping (Int) -> Void) {
        DispatchQueue.main.async {
            self.writes.append(rpm)
            DispatchQueue.main.asyncAfter(deadline: .now() + self.writeDelay) { reply(self.result.rawValue) }
        }
    }
}
