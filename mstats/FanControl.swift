import Combine
import Foundation
import ServiceManagement

struct FanStatus {
    let rpm: Int
    let minimum: Int
    let maximum: Int
    let target: Int
}

enum FanResponse {
    case status(FanStatus)
    case result(FanResult)
    case timedOut
    case disconnected
}

// Only requests that completed a read-only handshake may send a write. All
// callbacks and deadlines are resolved on the main queue, once per request.
final class FanChannel {
    private struct Request {
        let token = UUID()
        let finish: (FanResponse) -> Void
    }

    private let connect: () -> NSXPCConnection?
    private let probeTimeout: DispatchTimeInterval
    private let writeTimeout: DispatchTimeInterval
    private var connection: NSXPCConnection?
    private var requests = [Int: Request]()

    init(probeTimeout: DispatchTimeInterval = .milliseconds(2500),
         writeTimeout: DispatchTimeInterval = .seconds(6),
         connect: @escaping () -> NSXPCConnection? = FanChannel.systemConnection) {
        self.probeTimeout = probeTimeout
        self.writeTimeout = writeTimeout
        self.connect = connect
    }

    private static func systemConnection() -> NSXPCConnection? {
        guard #available(macOS 13, *),
              let requirement = FanServiceIdentity.requirement(for: FanServiceIdentity.helper) else { return nil }
        let client = NSXPCConnection(machServiceName: FanServiceIdentity.helper, options: .privileged)
        client.setCodeSigningRequirement(requirement)
        return client
    }

    private func proxy() -> FanService? {
        if connection == nil {
            guard let client = connect() else { return nil }
            connection = client
            client.remoteObjectInterface = NSXPCInterface(with: FanService.self)
            let interrupted = { [weak self, weak client] in
                DispatchQueue.main.async {
                    guard let self, let client, self.connection === client else { return }
                    self.cancel(.disconnected)
                }
            }
            client.interruptionHandler = interrupted
            client.invalidationHandler = interrupted
            client.resume()
        }
        guard let client = connection else { return nil }
        return client.remoteObjectProxyWithErrorHandler { [weak self, weak client] _ in
            DispatchQueue.main.async {
                guard let self, let client, self.connection === client else { return }
                self.cancel(.disconnected)
            }
        } as? FanService
    }

    func send(id: Int, rpm: Int?, finish: @escaping (FanResponse) -> Void) {
        guard let remote = proxy() else { finish(.disconnected); return }
        let request = Request(finish: finish)
        let deadline = DispatchTime.now() + probeTimeout
        wait(id, request, until: deadline)
        remote.inspect(id) { [weak self] code, actual, minimum, maximum, target in
            DispatchQueue.main.async {
                guard let self, self.requests[id]?.token == request.token else { return }
                guard DispatchTime.now() < deadline else { self.cancel(.timedOut); return }
                let result = FanResult(rawValue: code) ?? .unavailable
                guard result == .applied else {
                    self.complete(id, request, .result(result))
                    return
                }
                if let rpm {
                    self.apply(id, rpm: rpm, finish: finish)
                } else {
                    let status = FanStatus(rpm: actual, minimum: minimum, maximum: maximum, target: target)
                    self.complete(id, request, .status(status))
                }
            }
        }
    }

    private func apply(_ id: Int, rpm: Int, finish: @escaping (FanResponse) -> Void) {
        guard let remote = proxy() else { cancel(.disconnected); return }
        let request = Request(finish: finish)
        let deadline = DispatchTime.now() + writeTimeout
        wait(id, request, until: deadline)
        remote.apply(id, rpm: rpm, deadline: deadline.uptimeNanoseconds) { [weak self] code in
            DispatchQueue.main.async {
                self?.complete(id, request, .result(FanResult(rawValue: code) ?? .unavailable))
            }
        }
    }

    private func wait(_ id: Int, _ request: Request, until deadline: DispatchTime) {
        requests[id] = request
        let token = request.token
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            if self?.requests[id]?.token == token { self?.cancel(.timedOut) }
        }
    }

    private func complete(_ id: Int, _ request: Request, _ response: FanResponse) {
        guard requests[id]?.token == request.token else { return }
        requests[id] = nil
        request.finish(response)
    }

    private func cancel(_ response: FanResponse) {
        let callbacks = requests.values
        disconnect()
        for request in callbacks { request.finish(response) }
    }

    func disconnect() {
        connection?.invalidate()
        connection = nil
        requests.removeAll()
    }

    deinit { connection?.invalidate() }
}

@available(macOS 13, *)
enum FanRegistration {
    static var service: SMAppService {
        SMAppService.daemon(plistName: FanServiceIdentity.helper + ".plist")
    }

    static func install(replacing: Bool) async throws {
        let daemon = service
        let status = daemon.status
        if status == .requiresApproval { return }
        if replacing && status == .enabled { try await daemon.unregister() }
        do {
            try daemon.register()
        } catch {
            // A new daemon may be registered but still awaiting approval in System Settings.
            if daemon.status != .requiresApproval { throw error }
        }
    }

    // Exercise the installed app's exact code identity. No speed or mode is sent.
    @MainActor static func check(repair: Bool) async -> Int32 {
        guard FanServiceIdentity.requirement(for: FanServiceIdentity.helper) != nil else {
            print("缺少签名证书")
            return 1
        }
        if repair {
            do { try await install(replacing: true) }
            catch {
                print("注册失败", error as NSError)
                return 1
            }
        }
        print("注册状态", service.status.rawValue)
        guard service.status == .enabled else { return 2 }
        let channel = FanChannel()
        defer { channel.disconnect() }
        let sampler = HardwareSampler()
        let fans = sampler.read(StatusSection.power.mask)[.power]?.fans ?? []
        guard !fans.isEmpty else { print("未检测到风扇"); return 3 }
        for fan in fans {
            let response = await withCheckedContinuation { continuation in
                channel.send(id: fan.id, rpm: nil) { continuation.resume(returning: $0) }
            }
            guard case .status(let status) = response else {
                print("只读检测失败", fan.name, response)
                return 4
            }
            print(fan.name, status.rpm, "RPM", status.minimum, "–", status.maximum,
                  status.target == FanServiceIdentity.automatic ? "自动" : "目标 \(status.target) RPM")
        }
        return 0
    }
}

final class FanControl: ObservableObject {
    enum Access {
        case unregistered, approval, enabled, unsupported, unsigned
    }

    @Published var access: Access = .unregistered
    @Published private var pending = [Int: Int]()
    @Published private var confirmed = [Int: Int]()
    @Published private(set) var error: String?
    @Published private(set) var needsRepair = false
    @Published private(set) var registering = false
    private let channel: FanChannel
    private lazy var requirement = FanServiceIdentity.requirement(for: FanServiceIdentity.helper)

    init(channel: FanChannel = FanChannel()) { self.channel = channel }

    func refresh() {
        guard #available(macOS 13, *) else { access = .unsupported; return }
        guard requirement != nil else { access = .unsigned; return }
        switch FanRegistration.service.status {
        case .enabled: access = .enabled
        case .requiresApproval: access = .approval
        default: access = .unregistered
        }
    }

    func authorize() {
        guard #available(macOS 13, *), !registering else { return }
        if access == .approval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        let repair = needsRepair
        disconnect()
        registering = true
        Task { @MainActor in
            defer { registering = false }
            do {
                try await FanRegistration.install(replacing: repair)
                needsRepair = false
                refresh()
            } catch {
                refresh()
                needsRepair = true
                self.error = "风扇服务注册失败（\((error as NSError).code)），请从「应用程序」中启动 mstats 后重试"
            }
        }
    }

    func isPending(_ fan: Fan) -> Bool { pending[fan.id] != nil }

    func pendingRPM(for fan: Fan) -> Int? {
        guard let rpm = pending[fan.id], let range = fan.range, Fan.manualRange(in: range).contains(rpm) else { return nil }
        return rpm
    }

    // Show verified settings immediately, without restarting the power timer.
    func target(for fan: Fan) -> Int? {
        guard let rpm = confirmed[fan.id] else { return fan.manualTarget }
        return rpm == FanServiceIdentity.automatic ? nil : rpm
    }

    func receivedSample() {
        if !confirmed.isEmpty { confirmed.removeAll() }
    }

    func set(_ fan: Fan, rpm: Int?) {
        guard !registering, !isPending(fan) else { return }
        error = nil
        let target = rpm ?? FanServiceIdentity.automatic
        pending[fan.id] = target
        channel.send(id: fan.id, rpm: target) { [weak self] response in
            guard let self else { return }
            self.pending[fan.id] = nil
            switch response {
            case .result(.applied):
                self.confirmed[fan.id] = target
                self.needsRepair = false
            case .timedOut:
                self.needsRepair = true
                self.error = "风扇服务响应超时，请重新注册后再试"
            case .disconnected:
                self.needsRepair = true
                self.error = "风扇服务连接失败，请检查授权或重新注册"
            case .result(.invalid):
                self.error = "\(fan.name)目标转速超出硬件范围"
            case .result(.modeRejected):
                self.error = "\(fan.name)未能切换到手动模式"
            case .result(.targetRejected):
                self.error = "\(fan.name)未接受目标转速，已切回自动模式"
            case .result(.restoreFailed):
                self.error = "\(fan.name)无法确认已恢复自动模式，请检查转速并重试"
            case .result(.expired):
                self.error = "\(fan.name)调节请求已过期，请重试"
            case .result(.unavailable), .status:
                self.error = "\(fan.name)控制器暂时不可用"
            }
        }
    }

    func disconnect() {
        channel.disconnect()
        pending.removeAll()
        confirmed.removeAll()
        error = nil
    }
}
