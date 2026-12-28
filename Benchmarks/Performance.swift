import AppKit
import Combine
import SwiftUI

private func cpuTime() -> Double {
    var v = rusage()
    getrusage(RUSAGE_SELF, &v)
    return Double(v.ru_utime.tv_sec + v.ru_stime.tv_sec) + 1e-6 * Double(v.ru_utime.tv_usec + v.ru_stime.tv_usec)
}

private func footprintMiB() -> Double {
    var v = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &v) {
        proc_pid_rusage(
            getpid(), RUSAGE_INFO_V4, UnsafeMutableRawPointer($0).assumingMemoryBound(to: rusage_info_t?.self))
    }
    return Double(v.ri_phys_footprint) / 1_048_576
}

private func now() -> Double { ProcessInfo.processInfo.systemUptime }
private func run(_ sec: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: sec)) }

@main struct Benchmark {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let mode = CommandLine.arguments[1]
        let seconds = Int(CommandLine.arguments[2])!
        var intervals = RefreshIntervals()
        if mode == "mixed" {
            intervals[.gpu] = .two
            intervals[.memory] = .three
            intervals[.power] = .five
        } else if let argument = CommandLine.arguments.dropFirst(3).first {
            let interval = RefreshInterval(rawValue: Int(argument)!)!
            for section in StatusSection.allCases { intervals[section] = interval }
        }
        let net = NetworkMonitor(interval: intervals[.network])
        let speed = SpeedView(frame: NSRect(x: 0, y: 0, width: 60, height: 22))
        let pixels = speed.bitmapImageRepForCachingDisplay(in: speed.bounds)!
        let model = StatusModel(network: net, fans: FanControl(), intervals: intervals)
        var counts = [Int](repeating: 0, count: StatusSection.allCases.count)
        let tokens = StatusSection.hardware.map { section in
            model[section].$readings.dropFirst().sink { _ in counts[section.rawValue] += 1 }
        }
        net.onChange = { reading in
            counts[StatusSection.network.rawValue] += 1
            model.updateNetwork(reading)
            if speed.update(reading.speed) { speed.cacheDisplay(in: speed.bounds, to: pixels) }
        }
        model.start()
        var panel: StatusPanel?
        if mode != "idle" && mode != "mixed" {
            let screen = NSScreen.screens[0]
            let place = PanelPlacement(
                screenFrame: screen.frame, visibleFrame: screen.visibleFrame, menuBarHeight: 24)
            let p = StatusPanel(model: model, placement: place, settings: RefreshSettings(), onDismiss: {})
            p.ignoresMouseEvents = true
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            p.orderFront(nil)
            panel = p
            if mode != "overview" { model.toggle(StatusSection(rawValue: Int(mode)!)!) }
        }
        run(2.5)
        let mark = cpuTime()
        let base = now()
        let start = footprintMiB()
        let initial = counts
        var memory = 0.0
        for _ in 0..<seconds {
            run(1)
            memory += footprintMiB()
        }
        let cost = (cpuTime() - mark) / (now() - base) * 100
        print("LIVE", mode, seconds, String(format: "%.4f %.3f %.3f", cost, memory / Double(seconds), start),
              zip(counts, initial).map(-), panel?.frame.height ?? 0)
        tokens.forEach { $0.cancel() }
        net.onChange = nil
        panel?.orderOut(nil)
        model.stop()
    }
}
