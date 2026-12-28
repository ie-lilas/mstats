import Foundation

enum StatusSection: Int, CaseIterable, Identifiable {
    case cpu, gpu, memory, network, power
    var id: Self { self }
}

struct PowerReadings {
    var cpu: Double?
    var gpu: Double?
    var memory: Double?
    var ane: Double?
    var other: Double?

    var gpuAndANE: Double? {
        guard let gpu, let ane else { return nil }
        return gpu + ane
    }

    func componentShares(of total: Double?) -> PowerReadings? {
        guard let total, total > 0 else { return nil }
        func share(_ value: Double?) -> Double? { value.map { $0 / total } }
        return PowerReadings(cpu: share(cpu), gpu: share(gpu), memory: share(memory),
                             ane: share(ane), other: share(other))
    }
}

struct StatusOverview {
    var cpuUsage: Double?
    var gpuUsage: Double?
    var usedMemory: Double?
    var totalMemory: Double?
    var temperature: Double?
    var estimatedTemperature = false
    var systemWatts: Double?
    var usesDCInput = false
    var usesComponentTotal = false

    var memoryUsage: Double? {
        guard let usedMemory, let totalMemory, totalMemory > 0 else { return nil }
        return usedMemory / totalMemory
    }
}

struct StatusReadings {
    var overview = StatusOverview()
    var cpu: CPULoad?
    var groups: [CPUCoreGroup] = []
    var gpu: GPUReading?
    var memory: MemoryReading?
    var power = PowerReadings()
    var temperatures = Temperatures()
    var fans: [Fan] = []
    var timing: PowerTiming?
}

struct GPUReading {
    let utilization: Double?
    let aneUtilization: Double?
    let aneSource: UInt8
    let memory: Double?
    let frequencyMHz: Double?

    var aneHelp: String {
        switch aneSource {
        case 1: return "按神经网络引擎实时功耗与 8 W 参考值的比值估算"
        case 2: return "按本次采样中神经网络引擎处于活跃状态的时间比例估算"
        case 3: return "按神经网络引擎带宽与参考带宽的比值估算"
        default: return "正在等待神经网络引擎读数"
        }
    }
}

private extension Double {
    var measurement: Double? { isFinite ? self : nil }
}

// One backend lives on the sampling queue for the whole awake session.
final class HardwareSampler {
    private let handle = ms_backend_create()!

    deinit { ms_backend_destroy(handle) }

    func read(_ mask: UInt32) -> [StatusSection: StatusReadings] {
        var modules = MSSample()
        var power = MSSample()
        ms_read_modules(handle, mask, &modules, &power)
        var samples = [StatusSection: StatusReadings](minimumCapacity: mask.nonzeroBitCount)
        for section in StatusSection.hardware where mask & section.mask != 0 {
            samples[section] = (section == .power ? power : modules).readings(for: section)
        }
        return samples
    }
}

extension MSSample {
    // Borrowed arrays must be copied before the next tick.
    func readings(for section: StatusSection) -> StatusReadings {
        var result = StatusReadings()
        switch section {
        case .cpu:
            result.overview.cpuUsage = cpu.measurement
            result.power.cpu = cpu_watts.measurement
            result.temperatures.cpu = cpu_temp.measurement
            if system_load.isFinite {
                let values = UnsafeBufferPointer(start: loads, count: load_count)
                result.cpu = CPULoad(systemLoad: system_load, userLoad: user_load, usagePerCore: Array(values))
            }
            var start = 0
            result.groups = UnsafeBufferPointer(start: groups, count: group_count).map { group in
                let end = start + Int(group.count)
                defer { start = end }
                return CPUCoreGroup(type: CoreType(rawValue: group.kind)!, indices: start..<end,
                                    frequency: group.mhz.measurement, usage: group.usage.measurement)
            }
        case .gpu:
            result.overview.gpuUsage = gpu.measurement
            result.power.gpu = gpu_watts.measurement
            result.power.ane = ane_watts.measurement
            result.temperatures.gpu = gpu_temp.measurement
            result.gpu = GPUReading(utilization: gpu.measurement, aneUtilization: ane.measurement, aneSource: ane_source,
                                    memory: gpu_memory.measurement, frequencyMHz: gpu_mhz.measurement)
        case .memory:
            result.overview.usedMemory = used.measurement
            result.overview.totalMemory = total.measurement
            result.temperatures.memory = memory_temp.measurement
            result.power.memory = memory_watts.measurement
            guard used.isFinite else { break }
            let rates = bandwidth.measurement.map {
                MemoryBandwidth(read: bandwidth_read.measurement, write: bandwidth_write.measurement,
                                total: $0, estimated: estimated_bandwidth)
            }
            result.memory = MemoryReading(total: total, app: app, wired: wired, compressed: compressed,
                                          swapUsed: swap_used.measurement, swapTotal: swap_total.measurement,
                                          pressurePercentage: pressure.measurement.map(Int.init), bandwidth: rates)
        case .power:
            result.overview = StatusOverview(temperature: temperature.measurement, estimatedTemperature: estimated_temp,
                                             systemWatts: system_watts.measurement, usesDCInput: dc_input,
                                             usesComponentTotal: component_total)
            result.power = PowerReadings(cpu: cpu_watts.measurement, gpu: gpu_watts.measurement,
                                         memory: memory_watts.measurement, ane: ane_watts.measurement,
                                         other: other_watts.measurement)
            result.temperatures = Temperatures(system: estimated_temp ? nil : temperature.measurement,
                                               cpu: cpu_temp.measurement, gpu: gpu_temp.measurement,
                                               memory: memory_temp.measurement)
            let source = battery ? PowerTiming.Battery(onBattery: on_battery,
                sourceDuration: supply_seconds.measurement, remaining: remaining.measurement) : nil
            result.timing = uptime.measurement.map { PowerTiming(uptime: $0, battery: source) }
            result.fans = UnsafeBufferPointer(start: fans, count: fan_count).map { $0.reading(count: fan_count) }
        case .network: break
        }
        return result
    }
}

private extension MSFan {
    func reading(count: Int) -> Fan {
        let name = count == 2 ? (index == 0 ? "左风扇" : "右风扇") : "风扇 \(index + 1)"
        let range = minimum >= 0 ? Fan.controlRange(minimum: Double(minimum), maximum: Int(maximum)) : nil
        return Fan(id: Int(index), name: name, rpm: Int(rpm), range: range,
                   manualTarget: target >= 0 ? Int(target) : nil, maximum: maximum >= 0 ? Int(maximum) : nil)
    }
}

final class Monitor {
    typealias Samples = [StatusSection: StatusReadings]

    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer
    private var schedule: SamplingSchedule

    init(queue: DispatchQueue, intervals: RefreshIntervals,
         read: @escaping (UInt32) -> Samples = HardwareSampler().read,
         receive: @escaping (Samples) -> Void) {
        self.queue = queue
        schedule = SamplingSchedule(panel: intervals)
        timer = DispatchSource.makeTimerSource(queue: queue)
        var baseline = true
        timer.setEventHandler { [weak self] in
            guard let mask = self?.schedule.takeDue(at: .now()) else { return }
            let values = autoreleasepool { read(mask) }
            // Discovery runs only on the first read. Give every counter a full first interval.
            if baseline {
                self?.schedule.startAfterBaseline(at: .now())
                baseline = false
            }
            self?.arm()
            DispatchQueue.main.async { [weak self] in
                if self != nil { receive(values) }
            }
        }
        arm()
        timer.resume()
    }

    func update(panel intervals: RefreshIntervals) {
        queue.async { [weak self] in
            guard let self else { return }
            self.schedule.update(panel: intervals, at: .now())
            self.arm()
        }
    }

    private func arm() {
        timer.schedule(deadline: schedule.deadline, leeway: .milliseconds(20))
    }

    deinit { timer.cancel() }
}
