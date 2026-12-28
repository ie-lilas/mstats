import Combine
import Foundation

// Speed labels change independently of the interface and public address.
final class NetworkSpeeds: ObservableObject {
    @Published private(set) var rates: Traffic.Rates

    init(_ speed: Traffic) { rates = speed.rates }

    func update(_ speed: Traffic) {
        let next = speed.rates
        if rates != next { rates = next }
    }
}

final class NetworkModel: ObservableObject {
    let speeds: NetworkSpeeds
    let meter: NetworkMeter
    var reading: NetworkReading {
        didSet { speeds.update(reading.speed) }
    }
    @Published var details = NetworkDetails()
    private var reader: NetworkDetailsReader?

    init(_ reading: NetworkReading, meter: NetworkMeter = NetworkMeter()) {
        self.meter = meter
        self.reading = reading
        speeds = NetworkSpeeds(reading.speed)
    }

    func update(_ next: NetworkReading, visible: Bool) {
        if next.interface != reading.interface {
            reader = nil
            reading = next
            details = NetworkDetails()
        } else {
            reading = next
        }
        guard let name = next.interface else { return }
        if reader == nil {
            reader = NetworkDetailsReader(interface: name) { [weak self] values in
                self?.details = values
            }
        }
        reader?.refresh(publicIP: visible)
    }

    func cancelAddressRequest() { reader?.cancelAddressRequest() }

    func stop() {
        reader = nil
        details = NetworkDetails()
    }
}

// Only the module that reached its deadline invalidates its labels and details.
final class CardModel: ObservableObject {
    @Published var readings = StatusReadings()
}

enum PanelSelection: Equatable {
    case overview, module(StatusSection), settings
}

final class StatusModel: ObservableObject {
    private let cards = StatusSection.allCases.map { _ in CardModel() }
    subscript(section: StatusSection) -> CardModel { cards[section.rawValue] }

    let network: NetworkModel
    @Published private(set) var selection = PanelSelection.overview
    var expanded: StatusSection? {
        if case .module(let section) = selection { return section }
        return nil
    }
    let fans: FanControl

    private static let queue = DispatchQueue(label: "local.mstats.sampling", qos: .utility)
    private var monitor: Monitor?
    private var intervals: RefreshIntervals

    convenience init(network: NetworkMonitor, fans: FanControl, intervals: RefreshIntervals) {
        self.init(network: network.reading, fans: fans, intervals: intervals, meter: network.meter)
    }

    init(network: NetworkReading, fans: FanControl, intervals: RefreshIntervals = RefreshIntervals(),
         meter: NetworkMeter = NetworkMeter()) {
        self.network = NetworkModel(network, meter: meter)
        self.fans = fans
        self.intervals = intervals
    }

    func start() {
        guard monitor == nil else { return }
        monitor = Monitor(queue: Self.queue, intervals: intervals) { [weak self] samples in
            for (section, readings) in samples { self?[section].readings = readings }
            if samples[.power] != nil { self?.fans.receivedSample() }
        }
        network.update(network.reading, visible: false)
    }

    func stop() {
        monitor = nil
        network.stop()
        for section in StatusSection.hardware { self[section].readings = StatusReadings() }
    }

    func collapse() { select(.overview) }

    func toggle(_ section: StatusSection) {
        select(expanded == section ? .overview : .module(section))
    }

    func toggleSettings() {
        select(selection == .settings ? .overview : .settings)
    }

    func setIntervals(_ updated: RefreshIntervals) {
        if StatusSection.hardware.contains(where: { intervals[$0] != updated[$0] }) {
            monitor?.update(panel: updated)
        }
        intervals = updated
    }

    func updateNetwork(_ reading: NetworkReading) {
        network.update(reading, visible: expanded == .network)
    }

    private func select(_ next: PanelSelection) {
        if expanded == .network { network.cancelAddressRequest() }
        selection = next
        if expanded == .power { fans.refresh() }
    }
}
