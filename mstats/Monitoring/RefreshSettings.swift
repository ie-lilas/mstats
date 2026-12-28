import Combine
import Foundation

enum RefreshInterval: Int, CaseIterable {
    case one = 1, two = 2, three = 3, five = 5

    var duration: DispatchTimeInterval { .seconds(rawValue) }
    var label: String { "每 \(rawValue) 秒" }
}

extension StatusSection {
    static let hardware: [StatusSection] = [.cpu, .gpu, .memory, .power]

    var mask: UInt32 { 1 << rawValue }
}

struct RefreshIntervals: Equatable {
    fileprivate var seconds: [String: Int] = [:]

    subscript(section: StatusSection) -> RefreshInterval {
        get { seconds[String(describing: section)].flatMap(RefreshInterval.init) ?? .one }
        set { seconds[String(describing: section)] = newValue == .one ? nil : newValue.rawValue }
    }
}

final class RefreshSettings: ObservableObject {
    private static let key = "refreshIntervals"
    private let defaults: UserDefaults
    var onChange: ((RefreshIntervals) -> Void)?

    @Published var intervals: RefreshIntervals {
        didSet {
            defaults.set(intervals.seconds, forKey: Self.key)
            onChange?(intervals)
        }
    }

    convenience init() {
        self.init(defaults: .standard, previousDomains: ["local.macstat", "local.mtop.macstat"])
    }

    init(defaults: UserDefaults, previousDomains: [String] = []) {
        self.defaults = defaults
        let current = defaults.dictionary(forKey: Self.key) as? [String: Int]
        let saved = current ?? previousDomains.lazy.compactMap {
            defaults.persistentDomain(forName: $0)?[Self.key] as? [String: Int]
        }.first ?? [:]
        let migrated = saved.mapValues { min($0, RefreshInterval.five.rawValue) }
        intervals = RefreshIntervals(seconds: migrated)
        if migrated != (current ?? [:]) { defaults.set(migrated, forKey: Self.key) }
    }
}

// All hardware modules share one timer. Combine simultaneous reads and sleep until the next due module.
struct SamplingSchedule {
    private struct Entry {
        let section: StatusSection
        var interval: RefreshInterval
        var due: DispatchTime
    }

    private var entries: [Entry]
    var deadline: DispatchTime { entries.lazy.map(\.due).min()! }

    init(panel intervals: RefreshIntervals) {
        let start = DispatchTime.now()
        entries = StatusSection.hardware.map {
            Entry(section: $0, interval: intervals[$0], due: start)
        }
    }

    mutating func startAfterBaseline(at time: DispatchTime) {
        for index in entries.indices { entries[index].due = time + entries[index].interval.duration }
    }

    mutating func update(panel intervals: RefreshIntervals, at time: DispatchTime) {
        for index in entries.indices {
            let interval = intervals[entries[index].section]
            if entries[index].interval != interval {
                entries[index].interval = interval
                entries[index].due = time
            }
        }
    }

    mutating func takeDue(at now: DispatchTime) -> UInt32 {
        let cutoff = max(now, deadline)
        var mask: UInt32 = 0
        for index in entries.indices where entries[index].due <= cutoff {
            let entry = entries[index]
            mask |= entry.section.mask
            let elapsed = Int((cutoff.uptimeNanoseconds - entry.due.uptimeNanoseconds) / 1_000_000_000)
            let period = entry.interval.rawValue
            entries[index].due = entry.due + .seconds((elapsed / period + 1) * period)
        }
        return mask
    }
}
