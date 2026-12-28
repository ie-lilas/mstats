import Combine
import Foundation
import SystemConfiguration

struct Traffic: Equatable {
    var upload: Int64 = 0
    var download: Int64 = 0

    struct Rate: Equatable {
        let digits: Int64
        private let style: UInt8

        init(_ bytes: Int64) {
            let value = ms_rate(bytes)
            digits = value.digits
            style = value.style
        }

        var text: String {
            switch style {
            case 0: return "\(digits) B/s"
            case 1: return "\(digits) KB/s"
            case 2: return "\(digits / 10).\(digits % 10) MB/s"
            case 3: return "\(digits) MB/s"
            default: return "\(digits / 10).\(digits % 10) GB/s"
            }
        }
    }

    struct Rates: Equatable {
        let up: Rate
        let down: Rate
    }

    var rates: Rates { Rates(up: Rate(upload), down: Rate(download)) }

    static func speed(_ bytes: Int64) -> String { Rate(bytes).text }

    static func amount(_ bytes: Int64) -> String {
        if bytes < 1_000 { return "\(bytes) B" }
        var amount = Double(bytes) / 1_000
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        var unit = 0
        while amount >= 999.995 {
            amount /= 1_000
            unit += 1
        }
        return String(format: "%.2f ", amount) + units[unit]
    }
}

struct NetworkReading {
    var interface: String?
    var speed = Traffic()
}

// The header and the totals row observe different values from one network counter.
final class NetworkMeter: ObservableObject {
    fileprivate let handle = ms_network_create()!
    @Published private(set) var totals = Traffic()

    deinit { ms_network_destroy(handle) }

    func updateTotals(_ next: Traffic) {
        if totals != next { totals = next }
    }

    func clearTotals() {
        ms_network_clear_totals(handle)
        updateTotals(Traffic())
    }
}

// The status item and network card always show the same scheduled sample.
final class NetworkMonitor {
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var store: SCDynamicStore!
    static let routes = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray
    private var interface: String?
    let meter = NetworkMeter()
    private var paused = false
    var onChange: ((NetworkReading) -> Void)?
    private(set) var reading = NetworkReading()

    private(set) var interval: RefreshInterval

    init(interval: RefreshInterval = .one) {
        self.interval = interval
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "mstats" as CFString, { _, _, info in
            Unmanaged<NetworkMonitor>.fromOpaque(info!).takeUnretainedValue().routeChanged()
        }, &context)
        SCDynamicStoreSetNotificationKeys(store, Self.routes, nil)
        SCDynamicStoreSetDispatchQueue(store, .main)
        reset()
        timer.setEventHandler { [weak self] in self?.tick() }
        schedule()
        timer.resume()
    }

    deinit {
        timer.cancel()
        SCDynamicStoreSetDispatchQueue(store, nil)
    }

    func reset() {
        routeChanged(reset: true)
    }

    func pause() {
        paused = true
        timer.schedule(deadline: .distantFuture)
    }

    func resume() {
        paused = false
        reset()
        schedule()
    }

    func setInterval(_ interval: RefreshInterval) {
        guard self.interval != interval else { return }
        self.interval = interval
        schedule()
        tick()
    }

    private func schedule() {
        timer.schedule(deadline: .now() + interval.duration, repeating: interval.duration, leeway: .milliseconds(20))
    }

    private func routeChanged(reset: Bool = false) {
        guard !paused else { return }
        let state = SCDynamicStoreCopyMultiple(store, Self.routes, nil)
        updateRoute(state, reset: reset)
    }

    func updateRoute(_ state: CFDictionary?, reset: Bool = false) {
        let name = ms_network_route(meter.handle, state, Self.routes, reset).map(String.init(cString:))
        guard reset || name != interface else { return }
        interface = name
        tick()
    }

    private func tick() {
        guard !paused else { return }
        let value = ms_network_read(meter.handle)
        meter.updateTotals(Traffic(upload: value.uploaded, download: value.downloaded))
        reading = NetworkReading(interface: interface, speed: Traffic(upload: value.up, download: value.down))
        onChange?(reading)
    }
}
