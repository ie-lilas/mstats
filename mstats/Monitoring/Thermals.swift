import Foundation

struct Fan: Identifiable {
    let id: Int
    let name: String
    let rpm: Int
    let range: ClosedRange<Int>?
    let manualTarget: Int?
    var maximum: Int?

    var maximumRPM: Int? {
        if let maximum, maximum > 0 { return maximum }
        return range?.upperBound
    }

    var speedFraction: Double? {
        maximumRPM.map { Double(rpm) / Double($0) }
    }

    static func controlRange(minimum: Double, maximum: Int) -> ClosedRange<Int>? {
        // The helper reserves zero for clearing the target in automatic mode.
        let lower = max(1, Int(minimum.rounded(.up)))
        return lower < maximum ? lower...maximum : nil
    }

    static func manualRange(in range: ClosedRange<Int>) -> ClosedRange<Int> {
        // The maximum target identifies the separate full-speed mode.
        range.lowerBound...(range.upperBound - 1)
    }

    func manualSpeed(in range: ClosedRange<Int>) -> Int {
        if rpm == 0 { return (range.lowerBound + range.upperBound) / 2 }
        let manual = Self.manualRange(in: range)
        return min(manual.upperBound, max(manual.lowerBound, rpm))
    }
}

struct Temperatures {
    var system: Double?
    var cpu: Double?
    var gpu: Double?
    var memory: Double?

    var overall: Double? {
        if let system { return system }
        guard let cpu, let gpu else { return nil }
        return max(cpu, gpu)
    }
}
