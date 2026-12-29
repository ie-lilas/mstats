import AppKit
import Combine
import ServiceManagement
import SwiftUI
import XCTest

final class FanTests: XCTestCase {
    func testRegistrationRetriesOnlyAfterRemovalWhileUnregistered() async throws {
        var attempts = 0
        try await FanRegistration.register(afterRemoval: true, status: { .notRegistered }) {
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
        }
        XCTAssertEqual(attempts, 2)

        attempts = 0
        try await FanRegistration.register(afterRemoval: true, status: { .requiresApproval }) {
            attempts += 1
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(attempts, 1)

        attempts = 0
        do {
            try await FanRegistration.register(afterRemoval: false, status: { .notRegistered }) {
                attempts += 1
                throw CocoaError(.fileWriteNoPermission)
            }
            XCTFail("The initial registration error should be reported")
        } catch {
            XCTAssertEqual(attempts, 1)
        }
    }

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
    func testStoppedFanSliderAcceptsInputBeforeServiceReplies() async throws {
        let range = 1000...5777
        let fan = Fan(id: 0, name: "左风扇", rpm: 0, range: range, manualTarget: nil)
        let helper = FakeHelper(writeDelay: .milliseconds(800))
        let control = FanControl(channel: helper.channel(writeTimeout: .seconds(2)))
        control.access = .enabled
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 261, height: 120),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        let host = NSHostingView(rootView: FanControls(fans: [fan], control: control)
            .frame(width: 261, height: 120, alignment: .bottom))
        window.contentView = host
        window.orderFront(nil)
        defer { control.disconnect(); window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 100_000_000)

        let initial = fan.manualSpeed(in: range)
        let started = expectation(description: "Manual speed sent to helper")
        helper.onWrite = { _ in started.fulfill() }
        control.set(fan, rpm: initial)
        await fulfillment(of: [started], timeout: 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(control.isPending(fan))
        // The slider occupies the bottom 22 points of the hosted controls.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 150, y: 11), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }
        XCTAssertGreaterThan(try XCTUnwrap(control.target(for: fan)), initial)
        XCTAssertTrue(control.isPending(fan))

        func modePicker(in view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl { return picker }
            return view.subviews.compactMap { modePicker(in: $0) }.first
        }
        if let picker = modePicker(in: host) {
            XCTAssertTrue(picker.isEnabled)
            XCTAssertEqual(picker.selectedSegment, 1)
            picker.selectedSegment = 0
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertNil(control.target(for: fan))
            XCTAssertTrue(control.isPending(fan))
        }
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
    private func send(_ channel: FanChannel, id: Int, rpm: Int?) async -> FanResponse? {
        let done = expectation(description: "Fan \(id) response")
        var result: FanResponse?
        channel.send(id: id, rpm: rpm) { response in
            result = response
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
        return result
    }

    @MainActor
    func testFirstProbeTimeoutRepairsAndProbesNewConnectionBeforeWriting() async {
        let helper = FakeHelper(readDelay: .milliseconds(400))
        var repairs = 0
        let channel = helper.channel(repair: {
            repairs += 1
            XCTAssertTrue(helper.writes.isEmpty)
            helper.readDelay = .seconds(0)
            return true
        })
        let result = await send(channel, id: 0, rpm: 1800)
        guard case .result(.applied)? = result else { return XCTFail("Repair did not restore control") }
        XCTAssertEqual(repairs, 1)
        XCTAssertEqual(helper.connections, 2)
        XCTAssertEqual(helper.events, ["inspect 0", "inspect 0", "apply 0", "reply 0"])
        XCTAssertEqual(helper.writes, [1800])
    }

    @MainActor
    func testDeniedRepairAndSecondTimeoutNeverWriteOrRepairAgain() async {
        for allowed in [false, true] {
            let helper = FakeHelper(readDelay: .milliseconds(400))
            var repairs = 0
            let channel = helper.channel(repair: {
                repairs += 1
                return allowed
            })
            let result = await send(channel, id: 0, rpm: 1800)
            guard case .timedOut? = result else { return XCTFail("Expected timeout") }
            XCTAssertEqual(repairs, 1)
            XCTAssertEqual(helper.connections, allowed ? 2 : 1)
            XCTAssertTrue(helper.writes.isEmpty)
        }
    }

    @MainActor
    func testEstablishedConnectionDoesNotRepairOnLaterProbeTimeout() async {
        let helper = FakeHelper()
        let channel = helper.channel(repair: { XCTFail("Unexpected repair"); return false })
        let first = await send(channel, id: 0, rpm: nil)
        guard case .status? = first else { return XCTFail("Initial probe failed") }
        helper.readDelay = .milliseconds(400)
        let second = await send(channel, id: 1, rpm: 1900)
        guard case .timedOut? = second else { return XCTFail("Expected timeout") }
        XCTAssertEqual(helper.events, ["inspect 0", "inspect 1"])
        XCTAssertTrue(helper.writes.isEmpty)
    }

    @MainActor
    func testRejectedFirstConnectionRetriesProbeWithoutRepairing() async {
        let helper = FakeHelper(rejectFirstConnection: true)
        let channel = helper.channel(repair: { XCTFail("Unexpected repair"); return false })
        let result = await send(channel, id: 1, rpm: 1900)
        guard case .result(.applied)? = result else { return XCTFail("Reconnect failed") }
        XCTAssertEqual(helper.connections, 2)
        XCTAssertEqual(helper.events, ["inspect 1", "apply 1", "reply 1"])
        XCTAssertEqual(helper.writes, [1900])
    }

    @MainActor
    func testSecondFanWaitsForFirstWriteBeforeStartingItsProbe() async {
        let helper = FakeHelper(writeDelay: .milliseconds(320))
        let channel = helper.channel(writeTimeout: .seconds(2))
        let writing = expectation(description: "Left fan write started")
        helper.onWrite = { id in if id == 0 { writing.fulfill() } }
        let done = expectation(description: "Both writes confirmed")
        done.expectedFulfillmentCount = 2
        let finish: (FanResponse) -> Void = { response in
            defer { done.fulfill() }
            guard case .result(.applied) = response else { return XCTFail("Unexpected response: \(response)") }
        }
        channel.send(id: 0, rpm: 1700, finish: finish)
        await fulfillment(of: [writing], timeout: 1)
        channel.send(id: 1, rpm: 2100, finish: finish)
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(helper.events, ["inspect 0", "apply 0", "reply 0", "inspect 1", "apply 1", "reply 1"])
        XCTAssertEqual(helper.writes, [1700, 2100])
        XCTAssertEqual(helper.connections, 1)
    }

    @MainActor
    func testDisconnectDuringRepairCancelsBothFansEvenIfRepairLaterSucceeds() async {
        let helper = FakeHelper(readDelay: .milliseconds(400))
        let started = expectation(description: "Repair started")
        var resume: CheckedContinuation<Bool, Never>?
        let channel = helper.channel(repair: {
            await withCheckedContinuation { continuation in
                resume = continuation
                started.fulfill()
            }
        })
        let control = FanControl(channel: channel)
        control.set(left, rpm: 1700)
        control.set(right, rpm: 2100)
        await fulfillment(of: [started], timeout: 2)
        control.disconnect()
        XCTAssertFalse(control.isPending(left))
        XCTAssertFalse(control.isPending(right))
        helper.readDelay = .seconds(0)
        resume?.resume(returning: true)
        let result = await send(channel, id: 0, rpm: 2400)
        guard case .result(.applied)? = result else { return XCTFail("New request failed") }
        XCTAssertEqual(helper.writes, [2400])
        XCTAssertEqual(helper.events, ["inspect 0", "inspect 0", "apply 0", "reply 0"])
        XCTAssertNil(control.error)
    }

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
    func testLateWriteReplyCannotReplaceTimeoutOrRestorePendingTarget() async throws {
        let helper = FakeHelper(writeDelay: .milliseconds(360))
        let control = FanControl(channel: helper.channel(repair: { XCTFail("Never replay a write"); return false }))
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
        XCTAssertEqual(control.target(for: left), 1400)
        control.set(left, rpm: 4000)
        XCTAssertEqual(control.target(for: left), 4000)
        control.set(left, rpm: 1500)
        control.receivedSample([left])
        XCTAssertTrue(control.isPending(left))
        XCTAssertEqual(control.target(for: left), 1500)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(control.isPending(left))
        XCTAssertEqual(control.target(for: left), 1500)
        XCTAssertEqual(helper.writes, [1500])
        XCTAssertNil(control.error)
        control.receivedSample([left])
        _ = await send(channel, id: 0, rpm: nil)
        XCTAssertEqual(control.target(for: left), 1500)
        XCTAssertEqual(helper.writes, [1500])
        control.set(left, rpm: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(helper.writes, [1500, -1])
        XCTAssertFalse(control.needsRepair)
        XCTAssertNil(control.target(for: left))
    }

    @MainActor
    func testReapplyOnlyReclaimedFanAndReleaseAfterSecondHandoff() async {
        let helper = FakeHelper()
        let channel = helper.channel()
        let control = FanControl(channel: channel)
        control.set(left, rpm: 2000)
        control.set(right, rpm: 3100)
        _ = await send(channel, id: 1, rpm: nil)
        let rightSample = Fan(id: 1, name: "右风扇", rpm: 0, range: right.range, manualTarget: 3100)
        for expected in [2000, FanServiceIdentity.automatic] {
            helper.targets[left.id] = nil
            control.receivedSample([left, rightSample])
            control.receivedSample([left, rightSample])
            _ = await send(channel, id: 0, rpm: nil)
            _ = await send(channel, id: 0, rpm: nil)
            XCTAssertEqual(helper.targets[left.id], expected)
            XCTAssertEqual(control.target(for: right), 3100)
        }
        XCTAssertEqual(helper.writes, [2000, 3100, 2000, FanServiceIdentity.automatic])
        XCTAssertNil(control.target(for: left))
        XCTAssertTrue(control.error?.contains("自动模式") == true)
    }

    @MainActor
    func testAutomaticWinsDuringRecheckAndDisconnectForgetsTargets() async {
        let helper = FakeHelper()
        let channel = helper.channel()
        let control = FanControl(channel: channel)
        control.set(left, rpm: 2000)
        control.set(right, rpm: 3100)
        _ = await send(channel, id: 1, rpm: nil)
        helper.targets[left.id] = nil
        control.receivedSample([left])
        control.set(left, rpm: nil)
        _ = await send(channel, id: 0, rpm: nil)
        control.disconnect()
        control.receivedSample([left, right])
        XCTAssertEqual(helper.writes, [2000, 3100, FanServiceIdentity.automatic])
        XCTAssertNil(control.target(for: left))
        XCTAssertNil(control.target(for: right))
    }

    @MainActor
    func testOnlyUnconfirmedAutoIsRepeatedOnce() async {
        for success in [true, false] {
            let helper = FakeHelper(result: .restoreFailed)
            let channel = helper.channel()
            let control = FanControl(channel: channel)
            helper.onWrite = { [weak helper] _ in
                if success && helper?.writes.count == 2 { helper?.result = .applied }
            }
            control.set(left, rpm: nil)
            _ = await send(channel, id: 1, rpm: nil)
            XCTAssertEqual(helper.writes, [FanServiceIdentity.automatic, FanServiceIdentity.automatic])
            XCTAssertEqual(control.error == nil, success)
            XCTAssertFalse(control.isPending(left))
        }
        let helper = FakeHelper(result: .restoreFailed)
        let channel = helper.channel()
        let control = FanControl(channel: channel)
        control.set(left, rpm: 2000)
        _ = await send(channel, id: 1, rpm: nil)
        XCTAssertEqual(helper.writes, [2000])
        XCTAssertNotNil(control.error)
    }

    @MainActor
    func testReturningToAutoDuringProbeSkipsManualWrite() async {
        let helper = FakeHelper()
        let channel = helper.channel()
        let control = FanControl(channel: channel)
        control.set(left, rpm: 1700)
        control.set(left, rpm: nil)
        XCTAssertNil(control.target(for: left))
        _ = await send(channel, id: 0, rpm: nil)
        XCTAssertFalse(control.isPending(left))
        XCTAssertNil(control.error)
        XCTAssertEqual(helper.writes, [FanServiceIdentity.automatic])
    }

    @MainActor
    func testOldReplyKeepsNewestTargetAndQueuedFanWritesOnlyOnce() async {
        let helper = FakeHelper(writeDelay: .milliseconds(100))
        let channel = helper.channel(writeTimeout: .seconds(1))
        let control = FanControl(channel: channel)
        helper.onWrite = { [self] id in
            if helper.writes.count == 1 {
                control.set(left, rpm: 2000)
                control.set(left, rpm: 4000)
                control.set(right, rpm: 2400)
            } else if id == left.id {
                XCTAssertTrue(control.isPending(left))
                XCTAssertEqual(control.target(for: left), 4000)
            }
        }
        defer { helper.onWrite = nil }
        control.set(left, rpm: 1700)
        control.set(right, rpm: 2100)
        _ = await send(channel, id: 0, rpm: nil)
        XCTAssertEqual(helper.writes, [1700, 4000, 2400])
        XCTAssertEqual(helper.events, ["inspect 0", "apply 0", "revise 0 2000", "revise 0 4000", "reply 0",
                                       "inspect 0", "apply 0", "reply 0", "inspect 1", "apply 1", "reply 1", "inspect 0"])
        XCTAssertEqual(control.target(for: left), 4000)
        XCTAssertEqual(control.target(for: right), 2400)
        XCTAssertFalse(control.isPending(left))
        XCTAssertFalse(control.isPending(right))
        XCTAssertNil(control.error)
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
        XCTAssertEqual(control.target(for: left), 1500)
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
    var readDelay: DispatchTimeInterval
    private let writeDelay: DispatchTimeInterval
    var result: FanResult
    private var rejectFirstConnection: Bool
    var targets = [Int: Int]()
    private var activeWrite: (id: Int, deadline: UInt64)?
    var onWrite: ((Int) -> Void)?
    private(set) var connections = 0
    private(set) var events = [String]()
    private(set) var writes = [Int]()

    init(readDelay: DispatchTimeInterval = .seconds(0), writeDelay: DispatchTimeInterval = .seconds(0),
         result: FanResult = .applied, rejectFirstConnection: Bool = false) {
        self.readDelay = readDelay
        self.writeDelay = writeDelay
        self.result = result
        self.rejectFirstConnection = rejectFirstConnection
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    func channel(writeTimeout: DispatchTimeInterval = .milliseconds(160),
                 repair: (@MainActor () async -> Bool)? = nil) -> FanChannel {
        FanChannel(probeTimeout: .milliseconds(140), writeTimeout: writeTimeout, repair: repair) {
            self.connections += 1
            return NSXPCConnection(listenerEndpoint: self.listener.endpoint)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if rejectFirstConnection {
            rejectFirstConnection = false
            return false
        }
        connection.exportedInterface = NSXPCInterface(with: FanService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func inspect(_ id: Int, reply: @escaping (Int, Int, Int, Int, Int) -> Void) {
        DispatchQueue.main.async {
            self.events.append("inspect \(id)")
            DispatchQueue.main.asyncAfter(deadline: .now() + self.readDelay) {
                reply(FanResult.applied.rawValue, 1100, 1000, 4000, self.targets[id] ?? FanServiceIdentity.automatic)
            }
        }
    }

    func apply(_ id: Int, rpm: Int, deadline: UInt64, reply: @escaping (Int, Int) -> Void) {
        DispatchQueue.main.async {
            self.events.append("apply \(id)")
            self.activeWrite = (id, deadline)
            self.writes.append(rpm)
            self.onWrite?(id)
            DispatchQueue.main.asyncAfter(deadline: .now() + self.writeDelay) {
                self.events.append("reply \(id)")
                self.activeWrite = nil
                if self.result == .applied { self.targets[id] = rpm }
                reply(self.result.rawValue, rpm)
            }
        }
    }

    // Simulate a controller that already committed the original speed before the revision arrived.
    func revise(_ id: Int, rpm: Int, deadline: UInt64) {
        DispatchQueue.main.async {
            XCTAssertEqual(self.activeWrite?.id, id)
            XCTAssertEqual(self.activeWrite?.deadline, deadline)
            self.events.append("revise \(id) \(rpm)")
        }
    }
}
