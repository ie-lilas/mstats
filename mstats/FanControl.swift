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

// Keep each probe and write together. The helper is serial, so a queued
// request must not spend its probe timeout waiting for another fan's write.
final class FanChannel {
    private struct Request {
        let id: Int
        let rpm: Int?
        let finish: (FanResponse) -> Void
    }
    private enum Phase { case probe, recovering, retry, write }

    private let connect: () -> NSXPCConnection?
    private let probeTimeout: DispatchTimeInterval
    private let writeTimeout: DispatchTimeInterval
    private let repair: (@MainActor () async -> Bool)?
    private var connection: NSXPCConnection?
    private var hasReply = false
    private var requests = [Request]()
    private var phase = Phase.probe
    private var token = UUID()

    init(probeTimeout: DispatchTimeInterval = .milliseconds(2500),
         writeTimeout: DispatchTimeInterval = .seconds(18),
         repair: (@MainActor () async -> Bool)? = nil,
         connect: @escaping () -> NSXPCConnection? = FanChannel.systemConnection) {
        self.probeTimeout = probeTimeout
        self.writeTimeout = writeTimeout
        self.repair = repair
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
                    self.failed(.disconnected)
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
                self.failed(.disconnected)
            }
        } as? FanService
    }

    func send(id: Int, rpm: Int?, finish: @escaping (FanResponse) -> Void) {
        requests.append(Request(id: id, rpm: rpm, finish: finish))
        if requests.count == 1 { probe() }
    }

    private func probe(retrying: Bool = false) {
        guard let request = requests.first else { return }
        guard let remote = proxy() else { cancel(.disconnected); return }
        let deadline = DispatchTime.now() + probeTimeout
        let token = wait(retrying ? .retry : .probe, until: deadline)
        remote.inspect(request.id) { [weak self] code, actual, minimum, maximum, target in
            DispatchQueue.main.async {
                guard let self, self.token == token else { return }
                guard DispatchTime.now() < deadline else { self.failed(.timedOut); return }
                self.hasReply = true
                let result = FanResult(rawValue: code) ?? .unavailable
                if result != .applied {
                    self.complete(.result(result))
                } else if let rpm = request.rpm {
                    self.apply(request.id, rpm: rpm)
                } else {
                    let status = FanStatus(rpm: actual, minimum: minimum, maximum: maximum, target: target)
                    self.complete(.status(status))
                }
            }
        }
    }

    private func apply(_ id: Int, rpm: Int) {
        guard let remote = proxy() else { cancel(.disconnected); return }
        let deadline = DispatchTime.now() + writeTimeout
        let token = wait(.write, until: deadline)
        remote.apply(id, rpm: rpm, deadline: deadline.uptimeNanoseconds) { [weak self] code in
            DispatchQueue.main.async {
                guard let self, self.token == token else { return }
                guard DispatchTime.now() < deadline else { self.cancel(.timedOut); return }
                self.complete(.result(FanResult(rawValue: code) ?? .unavailable))
            }
        }
    }

    private func wait(_ phase: Phase, until deadline: DispatchTime) -> UUID {
        self.phase = phase
        let token = UUID()
        self.token = token
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            if self?.token == token { self?.failed(.timedOut) }
        }
        return token
    }

    // Retry only a read. A lost write reply does not mean the fan ignored it.
    private func failed(_ response: FanResponse) {
        guard phase == .probe, !requests.isEmpty else { cancel(response); return }
        switch response {
        case .disconnected:
            // A previous session may still be returning its fans to the system.
            closeConnection()
            let token = UUID()
            self.token = token
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                if self?.token == token { self?.probe(retrying: true) }
            }
        case .timedOut:
            // An approved registration can still reference the previous build.
            guard !hasReply, let repair else { cancel(response); return }
            closeConnection()
            let token = wait(.recovering, until: .now() + .seconds(6))
            Task { @MainActor [weak self] in
                guard self?.token == token else { return }
                let ready = await repair()
                guard let self, self.token == token else { return }
                if ready { self.probe(retrying: true) }
                else { self.cancel(response) }
            }
        default:
            cancel(response)
        }
    }

    private func complete(_ response: FanResponse) {
        let token = UUID()
        self.token = token
        let completed = requests.removeFirst()
        completed.finish(response)
        if self.token == token { probe() }
    }

    private func cancel(_ response: FanResponse) {
        let cancelled = requests
        disconnect()
        for request in cancelled { request.finish(response) }
    }

    private func closeConnection() {
        connection?.invalidate()
        connection = nil
        hasReply = false
    }

    func disconnect() {
        token = UUID()
        closeConnection()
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
        let removed = replacing && status == .enabled
        if removed { try await daemon.unregister() }
        try await register(afterRemoval: removed, status: { daemon.status }, submit: daemon.register)
    }

    static func register(afterRemoval: Bool, status: () -> SMAppService.Status, submit: () throws -> Void) async throws {
        do {
            try submit()
        } catch {
            // The previous launch item can still be retiring when unregister returns.
            if status() == .requiresApproval { return }
            guard afterRemoval, status() == .notRegistered else { throw error }
            try await Task.sleep(nanoseconds: 500_000_000)
            guard status() == .notRegistered else { return }
            do { try submit() }
            catch { if status() != .requiresApproval { throw error } }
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

    init(channel: FanChannel = FanChannel(repair: FanControl.repairIfEnabled)) {
        self.channel = channel
    }

    @MainActor private static func repairIfEnabled() async -> Bool {
        guard #available(macOS 13, *), FanRegistration.service.status == .enabled else { return false }
        do {
            try await FanRegistration.install(replacing: true)
            return FanRegistration.service.status == .enabled
        } catch {
            return false
        }
    }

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
        needsRepair = false
        let target = rpm ?? FanServiceIdentity.automatic
        pending[fan.id] = target
        channel.send(id: fan.id, rpm: target) { [weak self] response in
            guard let self else { return }
            self.pending[fan.id] = nil
            switch response {
            case .result(.applied):
                self.confirmed[fan.id] = target
                self.needsRepair = false
            case .timedOut, .disconnected:
                self.refresh()
                self.needsRepair = true
                if self.access == .approval {
                    self.error = "请在系统设置中允许 mstats 在后台运行"
                } else if case .timedOut = response {
                    self.error = "风扇服务响应超时，请重新注册后再试"
                } else {
                    self.error = "风扇服务连接失败，请检查授权或重新注册"
                }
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
