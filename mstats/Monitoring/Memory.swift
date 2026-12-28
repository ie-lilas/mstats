import Foundation

struct MemoryReading {
    let total: Double
    let app: Double
    let wired: Double
    let compressed: Double
    let swapUsed: Double?
    let swapTotal: Double?
    let pressurePercentage: Int?
    let bandwidth: MemoryBandwidth?

    var used: Double { app + wired + compressed }
    var free: Double { total - used }
    var usage: Double { used / total }
}

struct MemoryBandwidth {
    // All three rates cover the same sampling interval, in decimal GB/s.
    let read: Double?
    let write: Double?
    let total: Double
    let estimated: Bool
}
