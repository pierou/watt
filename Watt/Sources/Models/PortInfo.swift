import Foundation

struct USBCPort: Identifiable {
    let id = UUID()
    var index: Int
    var attachCount: Int = 0
    var detachCount: Int = 0
    var nPDOs: Int = 0
    var maxPower: Int = 0
    var portMode: Int = 0
    var pdos: [Int] = []
}

struct PortInfo {
    var ports: [USBCPort]
    var activePortIndex: Int?
}

/// Live power a USB-C port is *delivering* to a connected device, from
/// IORegistry `AppleSmartBattery` › `PowerOutDetails`. Only ports that are
/// actively sourcing above a small floor are published (see PowerMonitorService).
struct USBPortPower: Identifiable {
    var id: Int { portIndex }
    let portIndex: Int
    var watts: Double               // live delivery, W            ("Watts", mW)
    var voltage: Double             // V                            ("AdapterVoltage", mV)
    var current: Double             // A                            ("Current", mA)
    var configuredCurrent: Double   // negotiated limit, A          ("ConfiguredCurrent", mA)
    var accumulatedEnergyWh: Double // delivered since counter reset ("AccumulatedPower", mWs)
}
