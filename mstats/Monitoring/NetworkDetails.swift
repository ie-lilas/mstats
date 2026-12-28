import CoreWLAN
import Foundation

struct InterfaceInfo: Equatable {
    var name: String
    var enabled: Bool
    var mac: String?
    var megabits: Double?
    var dns: String
    var localIP: String?
}

private final class InterfaceReader {
    private let name: String
    private var handle: OpaquePointer?

    init(_ name: String) { self.name = name }

    deinit {
        if let handle { ms_interface_destroy(handle) }
    }

    // Discover the device once, on the same utility queue as the first sample.
    func read() -> InterfaceInfo {
        if handle == nil { handle = ms_interface_create(name) }
        let value = ms_interface_read(handle)
        var label = name
        var rate = value.mbps.isFinite ? value.mbps : nil
        switch value.kind {
        case 1:
            label = "Wi-Fi"
            rate = CWWiFiClient.shared().interface(withName: name)?.transmitRate()
        case 2: label = "以太网"
        default: break
        }
        return InterfaceInfo(name: label, enabled: value.enabled, mac: value.mac.map(String.init(cString:)),
                             megabits: rate, dns: value.dns.map(String.init(cString:)) ?? "",
                             localIP: value.local_ip.map(String.init(cString:)))
    }
}

struct NetworkDetails {
    var info: InterfaceInfo?
    var publicIP: String?

    enum Status: String {
        case disconnected = "未连接"
        case connected = "已连接"
        case online = "已联网"
    }

    func interfaceName(_ interface: String?) -> String? {
        guard let interface, let name = info?.name, name != interface else { return interface }
        return "\(name) (\(interface))"
    }

    func status(interface: String?) -> Status {
        if interface == nil || info?.enabled == false { return .disconnected }
        return publicIP == nil ? .connected : .online
    }
}

// Local interface data follows the network timer. Public lookups also require a visible card.
final class NetworkDetailsReader {
    private let deliver: (NetworkDetails) -> Void
    private let reader: InterfaceReader
    private var details = NetworkDetails()
    private var session: URLSession?
    private var requestID: UUID?
    private static let addressURL = URL(string: "https://api64.ipify.org")!
    private var addressRequest: URLSessionDataTask?
    private var readingInterface = false

    init(interface: String, receive: @escaping (NetworkDetails) -> Void) {
        deliver = receive
        reader = InterfaceReader(interface)
    }

    func refresh(publicIP: Bool) {
        readInterface()
        if publicIP { readPublicIP() }
    }

    func cancelAddressRequest() {
        requestID = nil
        addressRequest?.cancel()
        addressRequest = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func readInterface() {
        guard !readingInterface else { return }
        readingInterface = true
        DispatchQueue.global(qos: .utility).async { [weak self, reader] in
            guard self != nil else { return }
            let info = reader.read()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingInterface = false
                if self.details.info != info {
                    if let previous = self.details.info, previous.localIP != info.localIP || !info.enabled {
                        self.details.publicIP = nil
                    }
                    self.details.info = info
                    self.deliver(self.details)
                }
            }
        }
    }

    private func readPublicIP() {
        guard addressRequest == nil else { return }
        let id = UUID()
        requestID = id
        if session == nil { session = URLSession(configuration: .ephemeral) }
        var request = URLRequest(url: Self.addressURL, timeoutInterval: 6)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let task = session!.dataTask(with: request) { [weak self] data, response, _ in
            let address = Self.address(data: data, response: response)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestID == id else { return }
                self.requestID = nil
                self.addressRequest = nil
                if self.details.publicIP != address {
                    self.details.publicIP = address
                    self.deliver(self.details)
                }
            }
        }
        addressRequest = task
        task.resume()
    }

    static func address(data: Data?, response: URLResponse?) -> String? {
        guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
              data.withUnsafeBytes({ ms_valid_address($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    deinit { session?.invalidateAndCancel() }
}
