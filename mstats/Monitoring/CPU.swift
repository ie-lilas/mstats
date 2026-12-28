import Foundation

enum CoreType: UInt32 {
    case `super`, performance, efficiency
}

struct CPUCoreGroup {
    let type: CoreType
    let indices: Range<Int>
    let frequency: Double?
    let usage: Double?

    static func formatted(_ mhz: Double) -> String {
        mhz < 1_000 ? String(format: "%.0f MHz", mhz) : String(format: "%.2f GHz", mhz / 1_000)
    }
}

struct CPULoad {
    let systemLoad: Double
    let userLoad: Double
    let usagePerCore: [Double]

    var totalUsage: Double { systemLoad + userLoad }

    var usagePercentages: (system: Int, user: Int, idle: Int) {
        let total = Int((totalUsage * 100).rounded())
        let system = Int((systemLoad * 100).rounded())
        return (system, total - system, 100 - total)
    }
}
