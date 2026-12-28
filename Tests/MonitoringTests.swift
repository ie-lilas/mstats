import XCTest

final class MonitoringTests: XCTestCase {
    func testCardOrder() {
        XCTAssertEqual(StatusSection.allCases, [.cpu, .gpu, .memory, .network, .power])
    }

    func testCPUFrequencyUnits() {
        XCTAssertEqual(CPUCoreGroup.formatted(800.2), "800 MHz")
        XCTAssertEqual(CPUCoreGroup.formatted(999), "999 MHz")
        XCTAssertEqual(CPUCoreGroup.formatted(1000), "1.00 GHz")
        XCTAssertEqual(CPUCoreGroup.formatted(3316), "3.32 GHz")
    }

    func testPercentagesSumToOneHundred() {
        let load = CPULoad(systemLoad: 0.016, userLoad: 0.016, usagePerCore: [])
        let parts = load.usagePercentages
        XCTAssertEqual(parts.system + parts.user + parts.idle, 100)
        XCTAssertEqual(parts.system + parts.user, 3)
    }

    func testMemoryHeaderUsesPhysicalMemoryPercentage() {
        var overview = StatusOverview(usedMemory: 26.43, totalMemory: 96)
        XCTAssertEqual(percentage(overview.memoryUsage), "28%")
        overview.usedMemory = 0
        XCTAssertEqual(percentage(overview.memoryUsage), "0%")
        overview.totalMemory = nil
        XCTAssertEqual(percentage(overview.memoryUsage), "—")
    }

    func testMemoryComponentsAreTheProgressSegments() {
        let memory = MemoryReading(total: 100, app: 35, wired: 15, compressed: 6, swapUsed: 2,
                                   swapTotal: 5, pressurePercentage: 18, bandwidth: nil)
        XCTAssertEqual(memory.used, 56)
        XCTAssertEqual(StatusOverview(usedMemory: memory.used, totalMemory: memory.total).memoryUsage, 0.56)
        XCTAssertEqual(memory.free, 44)
        XCTAssertEqual(gigabytes(1_610_612_736), "1.50 GB")
    }

    func testPowerCardUsesTemperatureAndSourceFromBackend() {
        var raw = MSSample()
        raw.cpu_temp = 54
        raw.gpu_temp = 38
        raw.temperature = 32
        XCTAssertEqual(raw.readings(for: .power).overview.temperature, 32)
        raw.temperature = 54
        raw.estimated_temp = true
        let fallback = raw.readings(for: .power).overview
        XCTAssertTrue(fallback.estimatedTemperature)
        XCTAssertEqual(fallback.temperature, 54)
        raw.temperature = .nan
        XCTAssertNil(raw.readings(for: .power).overview.temperature)
    }

    func testDurationFormatting() {
        XCTAssertEqual(PowerTiming.duration(20), "不足 1 分钟")
        XCTAssertEqual(PowerTiming.duration(180), "3 分钟")
        XCTAssertEqual(PowerTiming.duration(3_720), "1 小时 2 分钟")
        XCTAssertEqual(PowerTiming.duration(93_840), "1 天 2 小时 4 分钟")
    }

    func testCoreReadingsRemainValidAfterTheNextSample() {
        var raw = MSSample()
        raw.system_load = 0.1
        raw.user_load = 0.2
        var loads: [Double] = [1, 0.8, 0.2, 0.4]
        let groups = [
            MSGroup(kind: 0, count: 1, usage: 1, mhz: 4000),
            MSGroup(kind: 1, count: 2, usage: 0.6, mhz: 3300),
            MSGroup(kind: 2, count: 1, usage: 0.4, mhz: 800)
        ]
        let snapshot = groups.withUnsafeBufferPointer { rows in
            loads.withUnsafeBufferPointer { cores in
                raw.loads = cores.baseAddress
                raw.load_count = cores.count
                raw.groups = rows.baseAddress
                raw.group_count = rows.count
                return raw.readings(for: .cpu)
            }
        }
        loads[0] = 0
        XCTAssertEqual(snapshot.cpu?.usagePerCore, [1, 0.8, 0.2, 0.4])
        XCTAssertEqual(snapshot.groups.map(\.type), [.super, .performance, .efficiency])
        XCTAssertEqual(snapshot.groups.map(\.indices), [0..<1, 1..<3, 3..<4])
        XCTAssertEqual(snapshot.groups.map(\.frequency), [4000, 3300, 800])
        XCTAssertEqual(snapshot.groups[1].usage, 0.6)
    }

    func testActualCoreRangesCoverTheProcessorExactlyOnce() throws {
        let sampler = HardwareSampler()
        let baseline = try XCTUnwrap(sampler.read(StatusSection.cpu.mask)[.cpu])
        XCTAssertEqual(baseline.groups.flatMap(\.indices).count, ProcessInfo.processInfo.processorCount)
        Thread.sleep(forTimeInterval: 0.12)
        let value = try XCTUnwrap(sampler.read(StatusSection.cpu.mask)[.cpu])
        let loads = try XCTUnwrap(value.cpu?.usagePerCore)
        XCTAssertEqual(loads.count, ProcessInfo.processInfo.processorCount)
        XCTAssertEqual(value.groups.flatMap(\.indices), Array(loads.indices))
        XCTAssertTrue(loads.allSatisfy { (0...1).contains($0) })
        XCTAssertTrue(value.groups.allSatisfy { $0.frequency.map { $0 > 0 } ?? true })
    }

    func testMissingMeasurementsStayAbsentAndZeroIsAReading() {
        var raw = MSSample()
        raw.ane = .nan
        raw.gpu_mhz = .nan
        raw.gpu_watts = 0
        raw.gpu = 0
        let data = raw.readings(for: .gpu)
        XCTAssertNil(data.gpu?.aneUtilization)
        XCTAssertNil(data.gpu?.frequencyMHz)
        XCTAssertEqual(data.power.gpu, 0)
        XCTAssertEqual(data.overview.gpuUsage, 0)
    }

    func testANEAndBandwidthLabelsKeepEstimationDetailsOutOfValues() throws {
        var raw = MSSample()
        raw.ane = 0.25
        for (source, hint) in [(1, "8 W"), (2, "活跃"), (3, "带宽")] {
            raw.ane_source = UInt8(source)
            let gpu = try XCTUnwrap(raw.readings(for: .gpu).gpu)
            XCTAssertEqual(percentage(gpu.aneUtilization), "25%")
            XCTAssertTrue(gpu.aneHelp.contains(hint))
        }
        raw.bandwidth_read = 3.5
        raw.bandwidth_write = 0
        raw.bandwidth = 3.5
        for estimated in [true, false] {
            raw.estimated_bandwidth = estimated
            let value = try XCTUnwrap(raw.readings(for: .memory).memory?.bandwidth)
            XCTAssertEqual(value.formatted, "读 3.5 / 写 0.0 / 总 3.5 GB/s")
            XCTAssertEqual(value.estimated, estimated)
            XCTAssertEqual(value.help.contains("估算"), estimated)
        }
    }

    func testBandwidthSeparatesReadWriteAndTotalWithMissingDirections() throws {
        var raw = MSSample()
        raw.bandwidth_read = 0.42
        raw.bandwidth_write = 2.31
        raw.bandwidth = 2.73
        let rates = try XCTUnwrap(raw.readings(for: .memory).memory?.bandwidth)
        XCTAssertEqual(rates.read, 0.42)
        XCTAssertEqual(rates.write, 2.31)
        XCTAssertEqual(rates.total, 2.73)
        XCTAssertEqual(rates.formatted, "读 0.4 / 写 2.3 / 总 2.7 GB/s")
        raw.bandwidth_read = .nan
        raw.bandwidth_write = .nan
        let aggregate = try XCTUnwrap(raw.readings(for: .memory).memory?.bandwidth)
        XCTAssertEqual(aggregate.formatted, "读 — / 写 — / 总 2.7 GB/s")
        raw.bandwidth = .nan
        XCTAssertNil(raw.readings(for: .memory).memory?.bandwidth)
    }

    func testComponentSharesLeaveRoomForOtherSystemLoads() throws {
        var watts = PowerReadings(cpu: 12, gpu: 8, memory: 1, ane: 2, other: 17)
        let shares = try XCTUnwrap(watts.componentShares(of: 40))
        XCTAssertEqual(shares.cpu, 0.3)
        XCTAssertEqual(shares.gpu, 0.2)
        XCTAssertEqual(shares.memory, 0.025)
        watts.memory = nil
        XCTAssertEqual(shares.ane, 0.05)
        XCTAssertEqual(shares.other, 0.425)
        XCTAssertNil(watts.componentShares(of: 40)?.memory)
        XCTAssertNil(watts.componentShares(of: 0))
        XCTAssertNil(watts.componentShares(of: nil))
    }

    func testPowerBreakdownKeepsANEWattsSeparateFromUtilization() {
        var raw = MSSample()
        raw.system_watts = 45.12
        raw.cpu_watts = 4.99
        raw.gpu_watts = 1.34
        raw.memory_watts = 0.80
        raw.ane = 0.5
        raw.ane_watts = 0
        raw.other_watts = 37.99
        let sample = raw.readings(for: .power)
        XCTAssertEqual(sample.overview.systemWatts, 45.12)
        XCTAssertEqual(sample.power.ane, 0)
        XCTAssertEqual(sample.power.other, 37.99)
        raw.component_total = true
        raw.ane_watts = .nan
        let fallback = raw.readings(for: .power)
        XCTAssertTrue(fallback.overview.usesComponentTotal)
        XCTAssertNil(fallback.power.ane)
    }

    func testGPUCardAddsANEWithoutChangingPowerComponents() {
        var raw = MSSample()
        raw.ane = 0.75
        raw.gpu_watts = 1.25
        raw.ane_watts = 2.5
        let combined = raw.readings(for: .gpu).power
        XCTAssertEqual(combined.gpuAndANE, 3.75)
        let parts = raw.readings(for: .power).power
        XCTAssertEqual(parts.gpu, 1.25)
        XCTAssertEqual(parts.ane, 2.5)
        raw.ane_watts = 0
        XCTAssertEqual(raw.readings(for: .gpu).power.gpuAndANE, 1.25)
        raw.ane_watts = .nan
        XCTAssertNil(raw.readings(for: .gpu).power.gpuAndANE)
    }

    func testEachCardExposesOnlyItsOwnTemperature() {
        var raw = MSSample()
        raw.cpu_temp = 52
        raw.gpu_temp = 43
        raw.memory_temp = 37
        for section in [StatusSection.cpu, .gpu, .memory] {
            let detail = raw.readings(for: section).temperatures
            XCTAssertEqual(detail.cpu, section == .cpu ? 52 : nil)
            XCTAssertEqual(detail.gpu, section == .gpu ? 43 : nil)
            XCTAssertEqual(detail.memory, section == .memory ? 37 : nil)
        }
    }

    func testBatteryAndDesktopSnapshots() {
        var raw = MSSample()
        raw.uptime = 123456
        raw.supply_seconds = 3000
        raw.remaining = 5400
        raw.battery = true
        raw.on_battery = true
        let battery = raw.readings(for: .power).timing?.battery
        XCTAssertEqual(battery?.onBattery, true)
        XCTAssertEqual(battery?.sourceDuration, 3000)
        XCTAssertEqual(battery?.remaining, 5400)
        raw.on_battery = false
        raw.remaining = .nan
        let ac = raw.readings(for: .power).timing?.battery
        XCTAssertEqual(ac?.onBattery, false)
        XCTAssertNil(ac?.remaining)
        raw.battery = false
        let desktop = raw.readings(for: .power)
        XCTAssertNil(desktop.timing?.battery)
        XCTAssertEqual(desktop.timing?.uptime, 123456)
    }
}
