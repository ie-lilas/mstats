import Foundation

private final class FanSession: NSObject, FanService {
    private let queue: DispatchQueue
    private var controller: OpaquePointer?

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

    func apply(_ id: Int, rpm: Int, deadline: UInt64, reply: @escaping (Int) -> Void) {
        queue.async {
            guard let controller = self.controller else {
                reply(FanResult.unavailable.rawValue)
                return
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                reply(FanResult.expired.rawValue)
                return
            }
            // The controller bounds the time it waits for macOS to release the fan.
            let remaining = UInt32(clamping: (deadline - now) / 1_000_000)
            reply(Int(ms_fans_set(controller, id, rpm, remaining)))
        }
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
            connection.invalidationHandler = { [weak self] in self?.disconnected(session) }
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
