import Foundation

/// This Mac's battery, as Stats' Battery module shows it.
public struct BatteryReading: Sendable, Equatable {
    /// 0 to 1.
    public var level: Double
    /// Running from the power adapter rather than the battery.
    public var onAC: Bool
    public var isCharging: Bool
    public var isCharged: Bool
    /// Minutes until empty on battery, or until full while charging; nil
    /// while macOS is still estimating.
    public var minutesRemaining: Int?
    /// The charge the battery holds when full over its design capacity, in
    /// percent, at most 100.
    public var health: Int?
    public var cycles: Int?

    public init(level: Double, onAC: Bool, isCharging: Bool, isCharged: Bool, minutesRemaining: Int? = nil, health: Int? = nil, cycles: Int? = nil) {
        self.level = level
        self.onAC = onAC
        self.isCharging = isCharging
        self.isCharged = isCharged
        self.minutesRemaining = minutesRemaining
        self.health = health
        self.cycles = cycles
    }

    /// From the internal battery's IOPowerSources description and the
    /// properties of its `AppleSmartBattery` registry entry (nil leaves
    /// health and cycles out). The keys are IOKit's (`kIOPS…Key`), spelled
    /// out so tests can pass plain dictionaries. Nil for a power source
    /// that is not an internal battery, such as a UPS.
    public static func reading(powerSource: [String: Any], smartBattery: [String: Any]?) -> BatteryReading? {
        guard powerSource["Type"] as? String == "InternalBattery",
              let current = number(powerSource["Current Capacity"])
        else {
            return nil
        }
        let maximum = number(powerSource["Max Capacity"]) ?? 100
        let onAC = powerSource["Power Source State"] as? String == "AC Power"
        // The registry's flag follows optimised charging, which can hold
        // the charge while the power source still says it is charging.
        let isCharging = (smartBattery?["IsCharging"] as? Bool) ?? (powerSource["Is Charging"] as? Bool) ?? false
        let isCharged = powerSource["Is Charged"] as? Bool ?? false
        let minutes = isCharging ? number(powerSource["Time to Full Charge"]) : (onAC ? nil : number(powerSource["Time to Empty"]))
        return BatteryReading(
            level: maximum > 0 ? min(1, max(0, current / maximum)) : 0,
            onAC: onAC,
            isCharging: isCharging,
            isCharged: isCharged,
            // -1 while estimating; 0 is no estimate either.
            minutesRemaining: minutes.flatMap { $0 > 0 ? Int($0) : nil },
            health: smartBattery.flatMap(health),
            cycles: smartBattery.flatMap { number($0["CycleCount"]) }.map { Int($0) }
        )
    }

    /// The full charge capacity over the design capacity, as Stats and
    /// System Settings put it. Apple silicon keeps the raw figures in
    /// `AppleRawMaxCapacity` or, on newer systems, in `BatteryData`.
    static func health(_ smartBattery: [String: Any]) -> Int? {
        let data = smartBattery["BatteryData"] as? [String: Any]
        let design = number(smartBattery["DesignCapacity"]) ?? data.flatMap { number($0["DesignCapacity"]) }
        let full = number(smartBattery["AppleRawMaxCapacity"])
            ?? number(smartBattery["NominalChargeCapacity"])
            ?? data.flatMap { number($0["NominalChargeCapacity"]) }
        guard let design, design > 0, let full, full > 0 else { return nil }
        return min(100, Int((full / design * 100).rounded()))
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let number as Int: Double(number)
        case let number as Double: number
        default: nil
        }
    }
}
