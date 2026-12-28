import Foundation

struct PowerTiming {
    struct Battery {
        let onBattery: Bool
        let sourceDuration: TimeInterval?
        let remaining: TimeInterval?
    }

    let uptime: TimeInterval
    let battery: Battery?

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        if minutes == 0 { return "不足 1 分钟" }
        let days = minutes / 1_440
        let hours = (minutes / 60) % 24
        let prefix = days > 0 ? "\(days) 天 " : ""
        let middle = days > 0 || hours > 0 ? "\(hours) 小时 " : ""
        return "\(prefix)\(middle)\(minutes % 60) 分钟"
    }
}
