import Foundation

// XPC receives replacements while the controller queue is waiting for AppleSMC.
private final class FanCommand {
    let id: Int
    let deadline: UInt64
    private let lock = NSLock()
    private var requested: Int
    private(set) var attempted: Int

    init(_ id: Int, rpm: Int, deadline: UInt64) {
        self.id = id
        self.deadline = deadline
        requested = rpm
        attempted = rpm
    }

    func revise(_ rpm: Int) {
        lock.withLock { requested = rpm }
    }

    // Only the controller queue reads and records the attempted target.
    func read() -> Int {
        attempted = lock.withLock { requested }
        return attempted
    }
}

private final class FanSession: NSObject, FanService {
    private let queue: DispatchQueue
    private var controller: OpaquePointer?
    private var current: FanCommand?

    init(queue: DispatchQueue) {
        self.queue = queue
        controller = ms_fans_create()
    }

    func inspect(_ id: Int, reply: @escaping (Int, Int, Int, Int, Int) -> Void) {
        queue.async {
            guard let controller = self.controller else {
                reply(FanResult.unavailable.rawValue, 0, 0, 0, -1)
                return
            }
            var state = MSFanState()
            let status = ms_fans_inspect(controller, id, &state)
            reply(Int(status), Int(state.rpm), Int(state.minimum), Int(state.maximum), Int(state.target))
        }
    }

    func apply(_ id: Int, rpm: Int, deadline: UInt64, reply: @escaping (Int, Int) -> Void) {
        let command = FanCommand(id, rpm: rpm, deadline: deadline)
        current = command
        queue.async {
            guard let controller = self.controller else {
                reply(FanResult.unavailable.rawValue, rpm)
                return
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                reply(FanResult.expired.rawValue, rpm)
                return
            }
            let remaining = UInt32(clamping: (deadline - now) / 1_000_000)
            let context = Unmanaged.passUnretained(command).toOpaque()
            let result = ms_fans_set(controller, id, remaining, context) { context in
                Unmanaged<FanCommand>.fromOpaque(context!).takeUnretainedValue().read()
            }
            reply(Int(result), command.attempted)
        }
    }

    func revise(_ id: Int, rpm: Int, deadline: UInt64) {
        guard let current, current.id == id, current.deadline == deadline else { return }
        current.revise(rpm)
    }

    func cancelPending() {
        current?.revise(FanServiceIdentity.automatic)
    }

    func close() {
        if let controller { ms_fans_destroy(controller) }
        controller = nil
    }
}

private final class Listener: NSObject, NSXPCListenerDelegate {
    private let queue = DispatchQueue(label: FanServiceIdentity.helper)
    private var active: FanSession?
    private var idleExit: DispatchWorkItem?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        queue.sync {
            guard active == nil else { return false }
            idleExit?.cancel()
            let session = FanSession(queue: queue)
            active = session
            connection.exportedInterface = NSXPCInterface(with: FanService.self)
            connection.exportedObject = session
            connection.invalidationHandler = { [weak self] in
                session.cancelPending()
                self?.disconnected(session)
            }
            connection.resume()
            return true
        }
    }

    private func disconnected(_ session: FanSession) {
        queue.async {
            guard self.active === session else { return }
            session.close()
            self.active = nil
            // A quick reconnect must not hit launchd's short-lived process throttle.
            let exitWhenIdle = DispatchWorkItem { exit(EXIT_SUCCESS) }
            self.idleExit = exitWhenIdle
            self.queue.asyncAfter(deadline: .now() + 15, execute: exitWhenIdle)
        }
    }
}

guard let requirement = FanServiceIdentity.requirement(for: FanServiceIdentity.app) else { exit(EXIT_FAILURE) }
private let delegate = Listener()
let listener = NSXPCListener(machServiceName: FanServiceIdentity.helper)
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = delegate
listener.resume()
dispatchMain()
