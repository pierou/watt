import Foundation

struct PowerTelemetry {
    var systemPower: Double = 0
    var batteryPower: Double = 0
    var systemPowerIn: Double = 0
    var accumulatedWallEnergy: Double = 0
    var accumulatedSystemEnergy: Double = 0
    var accumulatedBatteryPower: Double = 0
}

struct EnergyReading: Identifiable {
    // UUID, not a shared counter: a mutable `static var` is global mutable state, which
    // Swift 6's concurrency model rejects outright (and which only ever worked because
    // the service that creates readings is main-only anyway).
    let id = UUID()
    let timestamp: Date
    let power: Double

    init(timestamp: Date, power: Double) {
        self.timestamp = timestamp
        self.power = power
    }
}
