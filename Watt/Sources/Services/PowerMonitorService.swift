import Foundation
import IOKit
import IOKit.ps
import AppKit
import Combine

private struct SMCVersion { var data: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0,0,0,0,0) }
private struct SMCPLimitData { var data: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0,0,0,0,0) }
private struct SMCKeyInfoData { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var dataAttributes: UInt8 = 0 }

private struct SMCParamStruct {
    var key: UInt32 = 0
    var vers: SMCVersion = SMCVersion()
    var pLimitData: SMCPLimitData = SMCPLimitData()
    var keyInfo: SMCKeyInfoData = SMCKeyInfoData()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

private func fourCharCode(_ s: String) -> UInt32 {
    var r: UInt32 = 0
    for c in s.utf8 { r = (r << 8) | UInt32(c) }
    return r
}

private class SMCReader {
    private var connection: io_connect_t = 0
    private var isConnected = false
    private var keyInfoCache: [UInt32: SMCKeyInfoData] = [:]

    init() {
        connect()
    }

    deinit {
        if isConnected {
            IOServiceClose(connection)
        }
    }

    private func connect() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        if IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess {
            isConnected = true
        }
    }

    private func getKeyInfo(_ keyCode: UInt32) -> SMCKeyInfoData? {
        if let cached = keyInfoCache[keyCode] {
            return cached
        }

        var inp = SMCParamStruct()
        inp.key = keyCode
        inp.data8 = 9  // kSMCGetKeyInfo

        var out = SMCParamStruct()
        var outSz = MemoryLayout<SMCParamStruct>.size
        guard IOConnectCallStructMethod(connection, 2, &inp, MemoryLayout<SMCParamStruct>.size, &out, &outSz) == kIOReturnSuccess,
              out.result == 0 else { return nil }

        keyInfoCache[keyCode] = out.keyInfo
        return out.keyInfo
    }

    func readFloat(_ key: String) -> Float? {
        guard isConnected else { return nil }

        let keyCode = fourCharCode(key)

        guard let keyInfo = getKeyInfo(keyCode), keyInfo.dataSize == 4 else { return nil }

        var inp = SMCParamStruct()
        inp.key = keyCode
        inp.keyInfo.dataSize = keyInfo.dataSize
        inp.data8 = 5

        var out = SMCParamStruct()
        var outSz = MemoryLayout<SMCParamStruct>.size
        guard IOConnectCallStructMethod(connection, 2, &inp, MemoryLayout<SMCParamStruct>.size, &out, &outSz) == kIOReturnSuccess,
              out.result == 0 else { return nil }

        let bytes = out.bytes
        let value: UInt32 = UInt32(bytes.0) | UInt32(bytes.1) << 8 | UInt32(bytes.2) << 16 | UInt32(bytes.3) << 24
        return Float(bitPattern: value)
    }
}

/// Main-actor by construction (audit F06/F26): every timer, notification and completion
/// handler hops here, and all mutable state lives on this actor. The polling timer runs on
/// the main runloop — with the single-per-tick IORegistry read (F12) the per-tick cost is
/// milliseconds, and one thread removes the entire class of encode-during-mutation races
/// the old `com.watt.save` queue and `timerQueue` polling created.
@MainActor
class PowerMonitorService: ObservableObject {
    @Published var batteryInfo: BatteryInfo?
    @Published var chargerInfo: ChargerInfo?
    @Published var powerTelemetry: PowerTelemetry?
    @Published var portInfo: PortInfo?
    @Published var usbPorts: [USBPortPower] = []
    /// True while the Mac's incoming power arrives through a USB-C port
    /// (powered dock/display) rather than the power cable. Derived from the
    /// MagSafe CC transport being inactive while external power is present.
    @Published private(set) var powerInputViaUSB: Bool = false

    /// Per-port controller state for provisional (pre-metering) USB rows.
    private struct USBPortTrackerState {
        var attach: Int = -1
        var detach: Int = -1
        var pendingSince: Date? = nil
        /// System-power reading captured at the plug event. A provisional port's
        /// wattage is derived as the excess of current system power over this
        /// baseline — the device's draw sits inside the system meter the whole
        /// time, it is simply not attributed to a port until the ~60 s metering
        /// entry lands.
        var baselineSystemPower: Double = 0
    }
    private var usbPortTrackers: [Int: USBPortTrackerState] = [:]
    /// Exponential moving average of the system-power meter. The raw meter
    /// carries workload noise and the USB-enumeration burst macOS runs on plug;
    /// the provisional USB wattage is derived as a difference of this smoothed
    /// signal, so a transient spike does not read as device watts.
    private var systemPowerEMA: Double = 0
    private let systemPowerEMAAlpha: Double = 0.12
    /// How long a provisional row lives waiting for the metered entry. The
    /// metering publication was measured at 59 s; 75 s leaves headroom.
    private let usbNegotiationWindow: TimeInterval = 75

    /// Physical port numbers the user has folded into System by tapping their
    /// USB row. Persisted; the wattage of a folded port is added back to the
    /// System node (see `systemPowerNet` in the view). Re-plugging a folded port
    /// brings its row back — folding is a display choice, not an un-attach.
    @Published private(set) var foldedUSBPorts: Set<Int> = []

    /// Fold a port into System (tap its USB row). Removing it from the set
    /// restores the row. Persists to UserDefaults.
    func toggleUSBPortFolded(_ port: Int) {
        if foldedUSBPorts.contains(port) {
            foldedUSBPorts.remove(port)
        } else {
            foldedUSBPorts.insert(port)
        }
        UserDefaults.standard.set(Array(foldedUSBPorts), forKey: Keys.foldedUSBPorts)
    }
    @Published var energyHistory: [EnergyReading] = []

    @Published private(set) var currentPower: Double = 0
    @Published private(set) var wallPower: Double = 0
    /// True while the user has declared the current wall is not theirs to pay
    /// (coffee shop, train...). Metering continues; cost stops accruing — and the
    /// away interval is never charged, not even retroactively on unpause (N02).
    @Published private(set) var notPayingWall: Bool = false
    @Published private(set) var batteryPower: Double = 0
    @Published private(set) var systemPower: Double = 0
    private let powerChangeThreshold: Double = 0.2
    @Published var lifetimeSessionCount: Int = 0
    @Published var batteryRatePerMinute: Double = 0

    /// All energy and cost accounting lives here (audit 2026-12-10): cost accrues at
    /// metering time at the rate in force then, the away pause books no cost, sleep-gap
    /// samples are dropped, and day keys are locale-proof. The properties below are
    /// read-only mirrors for the views; nothing mutates the mirrors directly.
    @Published private(set) var ledger = EnergyLedger()

    var todayEnergyUsed: Double { ledger.todayEnergyWh }
    var lifetimeEnergyUsed: Double { ledger.lifetimeEnergyWh }
    /// Wh charged at the off-peak rate. Stays 0 under a flat tariff, where every Wh is
    /// priced by `electricityCostPerKwh` anyway.
    var todayOffPeakEnergyUsed: Double { ledger.todayOffPeakEnergyWh }
    var lifetimeOffPeakEnergyUsed: Double { ledger.lifetimeOffPeakEnergyWh }
    var dailyHistory: [DailyEnergyRecord] { ledger.history }

    /// Money accrued for today at the rates in force when each interval was metered.
    /// Frozen while the wall is declared not paid (N02) — it is no longer zeroed, which
    /// used to make the pause a display filter that re-billed the away interval on resume.
    var lifetimeCost: Double { ledger.lifetimeCost }
    var todayCost: Double { ledger.todayCost }

    /// Pricing model: flat, or peak/off-peak with an off-peak schedule.
    /// `electricityCostPerKwh` is the peak (or only) rate, so a stored flat rate from an
    /// earlier version keeps working as the peak rate when time-of-use is switched on.
    @Published var tariff: Tariff = Tariff()
    @Published var currency: Currency = .usd
    @Published var autoFindElectricityCost: Bool = false
    @Published var zipCode: String = ""

    var electricityCostPerKwh: Double {
        get { tariff.peakRate }
        set { tariff.peakRate = newValue }
    }

    // Off-peak energy totals live in the ledger (mirrored above as read-only properties).

    private var timer: DispatchSourceTimer?
    private var lastReadingTime: Date
    private var lastWallReading: Double = 0
    private let smcReader = SMCReader()
    private var isAppVisible: Bool = false
    private var saveTimer: Timer?

    private enum Keys {
        static let lifetimeEnergy = "com.watt.lifetimeEnergy"
        static let lifetimeSessions = "com.watt.lifetimeSessions"
        static let todayEnergy = "com.watt.todayEnergy"
        static let todayDate = "com.watt.todayDate"
        static let dailyHistory = "com.watt.dailyHistory"
        static let electricityCost = "com.watt.electricityCost"
        static let autoFindCost = "com.watt.autoFindCost"
        static let zipCode = "com.watt.zipCode"
        static let tariffMode = "com.watt.tariffMode"
        static let offPeakRate = "com.watt.offPeakRate"
        static let offPeakWindows = "com.watt.offPeakWindows"
        static let currency = "com.watt.currency"
        static let lifetimeOffPeakEnergy = "com.watt.lifetimeOffPeakEnergy"
        static let todayOffPeakEnergy = "com.watt.todayOffPeakEnergy"
        // Cost accrued at metering time (F05/N02). Absent in installs written before this
        // existed; then it is derived once from the tariff in force and stored.
        static let lifetimeCost = "com.watt.lifetimeCost"
        static let todayCost = "com.watt.todayCost"
        // Not persisted on purpose: the "I don't pay this wall" pause is session-scoped —
        // a fresh launch always meters again. See setNotPayingWall().
        static let notPayingWall = "com.watt.notPayingWall"
        // Ports the user has folded into System by tapping their USB row. Key is
        // the physical port number; the value is irrelevant (presence = folded).
        static let foldedUSBPorts = "com.watt.foldedUSBPorts"
    }

    init() {
        lastReadingTime = Date()
        loadLifetimeStats()
        lifetimeSessionCount += 1
        startMonitoring()
        startPeriodicSave()

        // F04: re-anchor the sampling clock after sleep, so a coalesced timer fire cannot
        // integrate the sleep interval at pre-sleep wattage. The ledger's gap clamp is the
        // backstop for sleeps the notification misses.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWake() }
        }

        // The last save happens here: `deinit` cannot lean on a periodic save having run,
        // and a 60 s save window is too long to lose a day to.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.saveLifetimeStats() }
        }
    }

    // No deinit cleanup: under Swift 6 the deinit of a main-actor class is nonisolated and
    // may not touch the timers. It does not need to — both timer types fire into
    // `[weak self]` hops, so a deallocated service simply stops updating anything, and the
    // process teardown (willTerminate save + exit) reclaims the rest.

    private func handleWake() {
        ledger.resync(at: Date())
        lastReadingTime = Date()
        lastWallReading = 0
    }

    func startMonitoring() {
        updateAllReadings()
        restartTimerWithCurrentInterval()
    }

    func stopMonitoring() {
        timer?.cancel()
        timer = nil
    }

    func setAppVisible(_ visible: Bool) {
        isAppVisible = visible
        restartTimerWithCurrentInterval()
    }

    private func restartTimerWithCurrentInterval() {
        timer?.cancel()
        // Main queue, not a utility queue (F06): the handler below is main-isolated, and
        // one thread is the point of the @MainActor migration.
        timer = DispatchSource.makeTimerSource(queue: .main)

        let interval: DispatchTimeInterval = isAppVisible ? .seconds(1) : .seconds(3)
        let leeway: DispatchTimeInterval = isAppVisible ? .milliseconds(100) : .milliseconds(500)

        timer?.schedule(deadline: .now(), repeating: interval, leeway: leeway)
        timer?.setEventHandler { [weak self] in
            Task { @MainActor in self?.updateAllReadings() }
        }
        timer?.resume()
    }

    private func loadLifetimeStats() {
        let defaults = UserDefaults.standard
        lifetimeSessionCount = defaults.integer(forKey: Keys.lifetimeSessions)
        // F10: an absent key keeps the tariff default; a stored value is a real choice —
        // a user who sets exactly 0.01 no longer gets "corrected" to 0.12 on next launch.
        if let stored = defaults.object(forKey: Keys.electricityCost) as? Double {
            tariff.peakRate = max(0.01, stored)
        }
        autoFindElectricityCost = defaults.bool(forKey: Keys.autoFindCost)
        zipCode = defaults.string(forKey: Keys.zipCode) ?? ""

        tariff.mode = Tariff.Mode(rawValue: defaults.string(forKey: Keys.tariffMode) ?? "") ?? .flat
        let storedOffPeak = defaults.double(forKey: Keys.offPeakRate)
        tariff.offPeakRate = storedOffPeak > 0 ? storedOffPeak : tariff.offPeakRate
        if let text = defaults.string(forKey: Keys.offPeakWindows), let windows = Tariff.parseWindows(text) {
            tariff.offPeakWindows = windows
        }
        currency = Currency(rawValue: defaults.string(forKey: Keys.currency) ?? "") ?? .usd
        foldedUSBPorts = Set((defaults.array(forKey: Keys.foldedUSBPorts) as? [Int]) ?? [])

        // Legacy migration: money accrued before cost-accrual-at-metering-time existed is
        // derived ONCE from the tariff in force (the old computed display) and stored, so
        // later tariff edits never rewrite it. Records from before time-of-use keep a nil
        // off-peak split and price flat.
        var history = (try? JSONDecoder().decode([DailyEnergyRecord].self, from: defaults.data(forKey: Keys.dailyHistory) ?? Data())) ?? []
        for i in history.indices where history[i].cost == nil {
            history[i].cost = EnergyLedger.price(energyWh: history[i].energyUsed,
                                                 offPeakEnergyWh: history[i].offPeakEnergyUsed ?? 0,
                                                 tariff: tariff)
        }

        let savedEnergy = defaults.double(forKey: Keys.todayEnergy)
        let savedOffPeak = defaults.double(forKey: Keys.todayOffPeakEnergy)
        let savedDate = defaults.string(forKey: Keys.todayDate) ?? ""
        let todayKey = EnergyLedger.dayKey(from: Date())
        var archivedHistory = history
        var carryTodayEnergy = 0.0
        var carryTodayOffPeak = 0.0
        var carryTodayCost = 0.0

        if savedDate == todayKey {
            carryTodayEnergy = savedEnergy
            carryTodayOffPeak = savedOffPeak
            carryTodayCost = defaults.object(forKey: Keys.todayCost) as? Double
                ?? EnergyLedger.price(energyWh: savedEnergy, offPeakEnergyWh: savedOffPeak, tariff: tariff)
        } else if !savedDate.isEmpty, savedEnergy > 0 {
            archivedHistory.append(DailyEnergyRecord(date: savedDate,
                                                     energyUsed: savedEnergy,
                                                     offPeakEnergyUsed: savedOffPeak,
                                                     cost: defaults.object(forKey: Keys.todayCost) as? Double
                                                         ?? EnergyLedger.price(energyWh: savedEnergy,
                                                                               offPeakEnergyWh: savedOffPeak,
                                                                               tariff: tariff)))
            if archivedHistory.count > EnergyLedger.maxHistoryDays {
                archivedHistory.removeFirst(archivedHistory.count - EnergyLedger.maxHistoryDays)
            }
            defaults.set(todayKey, forKey: Keys.todayDate)
        }

        ledger = EnergyLedger(day: todayKey,
                              todayEnergyWh: carryTodayEnergy,
                              todayOffPeakEnergyWh: carryTodayOffPeak,
                              todayCost: carryTodayCost,
                              lifetimeEnergyWh: defaults.double(forKey: Keys.lifetimeEnergy),
                              lifetimeOffPeakEnergyWh: defaults.double(forKey: Keys.lifetimeOffPeakEnergy),
                              lifetimeCost: defaults.object(forKey: Keys.lifetimeCost) as? Double
                                  ?? EnergyLedger.price(energyWh: defaults.double(forKey: Keys.lifetimeEnergy),
                                                        offPeakEnergyWh: defaults.double(forKey: Keys.lifetimeOffPeakEnergy),
                                                        tariff: tariff),
                              history: archivedHistory)

        if autoFindElectricityCost { fetchElectricityCost() }
    }

    private func saveLifetimeStats() {
        let defaults = UserDefaults.standard
        defaults.set(ledger.lifetimeEnergyWh, forKey: Keys.lifetimeEnergy)
        defaults.set(lifetimeSessionCount, forKey: Keys.lifetimeSessions)
        defaults.set(ledger.lifetimeOffPeakEnergyWh, forKey: Keys.lifetimeOffPeakEnergy)
        defaults.set(ledger.lifetimeCost, forKey: Keys.lifetimeCost)
        defaults.set(ledger.todayEnergyWh, forKey: Keys.todayEnergy)
        defaults.set(ledger.todayOffPeakEnergyWh, forKey: Keys.todayOffPeakEnergy)
        defaults.set(ledger.todayCost, forKey: Keys.todayCost)
        defaults.set(ledger.day, forKey: Keys.todayDate)
        defaults.set(electricityCostPerKwh, forKey: Keys.electricityCost)
        defaults.set(autoFindElectricityCost, forKey: Keys.autoFindCost)
        defaults.set(zipCode, forKey: Keys.zipCode)
        defaults.set(tariff.mode.rawValue, forKey: Keys.tariffMode)
        defaults.set(tariff.offPeakRate, forKey: Keys.offPeakRate)
        defaults.set(Tariff.windowsText(tariff.offPeakWindows), forKey: Keys.offPeakWindows)
        defaults.set(currency.rawValue, forKey: Keys.currency)
        if let data = try? JSONEncoder().encode(ledger.history) {
            defaults.set(data, forKey: Keys.dailyHistory)
        }
    }

    // MARK: Pricing controls

    /// Declares (or retracts) that the wall being drawn from is not paid by the user.
    /// Session-scoped: not stored, so a fresh launch meters again. Energy metering keeps
    /// running (the W tile and history chart stay live); cost simply does not accrue while
    /// set — the away interval is never billed, and unpausing does not charge it
    /// retroactively (N02). The Today row shows the cost accrued before the pause, frozen.
    func setNotPayingWall(_ on: Bool) {
        notPayingWall = on
    }

    func setElectricityCost(_ cost: Double) {
        tariff.peakRate = cost
        autoFindElectricityCost = false
        saveLifetimeStats()
    }

    /// Applies an edited tariff. Off-peak energy already metered keeps being priced at the
    /// stored off-peak total, so switching modes never rewrites history silently.
    func setTariff(_ tariff: Tariff) {
        self.tariff = tariff
        autoFindElectricityCost = false
        saveLifetimeStats()
    }

    func setCurrency(_ currency: Currency) {
        self.currency = currency
        saveLifetimeStats()
    }

    func setAutoFindCost(_ enabled: Bool) {
        autoFindElectricityCost = enabled
        saveLifetimeStats()
        if enabled { fetchElectricityCost() }
    }

    func setZipCode(_ zip: String) {
        zipCode = zip
        if let state = getStateFromZipCode(zip) {
            tariff.peakRate = getStateElectricityRate(state: state)
            autoFindElectricityCost = false
        }
        saveLifetimeStats()
    }

    func resetAllStatistics() {
        ledger = EnergyLedger()
        lifetimeSessionCount = 0
        energyHistory = []
        saveLifetimeStats()
    }

    /// US ZIP-prefix → state heuristic. Valid ONLY for US ZIPs: a French "69100" matches
    /// the 691 prefix and used to yield state "NE" — a Nebraska rate rendered in euros,
    /// silently (audit F09). Callers must gate on the detected country; the IP path does.
    private func getStateFromZipCode(_ zip: String) -> String? {
        let cleanZip = zip.filter { $0.isNumber }
        guard cleanZip.count >= 3 else { return nil }

        let prefixStr = String(cleanZip.prefix(3))
        guard let prefix = Int(prefixStr) else { return nil }

        let zipToState: [(ClosedRange<Int>, String)] = [
            (005...005, "NY"), (010...027, "MA"), (028...029, "RI"), (030...038, "NH"),
            (039...049, "ME"), (050...059, "VT"), (060...069, "CT"), (070...089, "NJ"),
            (100...149, "NY"), (150...196, "PA"), (197...199, "DE"), (200...205, "DC"),
            (206...219, "MD"), (220...246, "VA"), (247...268, "WV"), (270...289, "NC"),
            (290...299, "SC"), (300...319, "GA"), (320...339, "FL"), (350...369, "AL"),
            (370...385, "TN"), (386...397, "MS"), (400...427, "KY"), (430...459, "OH"),
            (460...479, "IN"), (480...499, "MI"), (500...528, "IA"), (530...549, "WI"),
            (550...567, "MN"), (570...577, "SD"), (580...588, "ND"), (590...599, "MT"),
            (600...629, "IL"), (630...658, "MO"), (660...679, "KS"), (680...693, "NE"),
            (700...714, "LA"), (716...729, "AR"), (730...749, "OK"), (750...799, "TX"),
            (800...816, "CO"), (820...831, "WY"), (832...838, "ID"), (840...847, "UT"),
            (850...865, "AZ"), (870...884, "NM"), (889...898, "NV"), (900...961, "CA"),
            (967...968, "HI"), (970...979, "OR"), (980...994, "WA"), (995...999, "AK")
        ]

        for (range, state) in zipToState {
            if range.contains(prefix) {
                return state
            }
        }
        return nil
    }

    /// F09: the rate table and the ZIP heuristic below are US-only. Gate on `country_code`
    /// before applying anything: auto-detect from a non-US country leaves the user's rate
    /// untouched instead of assigning them a US state's price.
    private func fetchElectricityCost() {
        guard let url = URL(string: "https://ipapi.co/json/") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            guard let data = data, error == nil,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["country_code"] as? String) == "US",
                  let region = json["region_code"] as? String else { return }
            let rate = self?.getStateElectricityRate(state: region) ?? 0.12
            Task { @MainActor in
                self?.tariff.peakRate = rate
                self?.saveLifetimeStats()
            }
        }.resume()
    }

    /// Hardcoded US state averages, inherited from upstream — undated and unsourced (audit
    /// F09). Kept because the ZIP entry path needs them; do not extend to other countries
    /// without a real, dated tariff source. `nonisolated`: a pure lookup, called from the
    /// auto-detect completion handler off the main actor.
    nonisolated private func getStateElectricityRate(state: String) -> Double {
        switch state {
        case "HI": return 0.33
        case "AK": return 0.22
        case "CA", "MA": return 0.22
        case "CT", "RI": return 0.21
        case "NH", "NY": return 0.19
        case "ME", "VT": return 0.17
        case "MI", "NJ": return 0.16
        case "PA", "WI": return 0.14
        case "DE", "IL", "IN", "MD", "MN", "DC": return 0.13
        case "AZ", "KY", "MS", "MO", "MT", "NC", "SD", "TN", "WY": return 0.11
        case "AR", "ID", "LA", "NE", "ND", "OK", "UT", "WA": return 0.10
        default: return 0.12
        }
    }

    private func rollDayIfNeeded() {
        let key = EnergyLedger.dayKey(from: Date())
        guard key != ledger.day else { return }
        ledger.rollDay(to: key)
        UserDefaults.standard.set(key, forKey: Keys.todayDate)
        saveLifetimeStats()
    }

    private func startPeriodicSave() {
        // F06: the save used to run on a background `com.watt.save` queue that read state
        // main was mutating — encoding an array during mutation is a crash class. Saving on
        // main costs nothing measurable: a dozen UserDefaults writes and a ≤90-record
        // JSON encode, once a minute.
        saveTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.saveLifetimeStats() }
        }
    }

    private func updateAllReadings() {
        // F12: ONE full AppleSmartBattery dump per tick, shared by every reader below.
        // This was four dumps a second before the USB-C work, six after — the same
        // IORegistry traversal repeated per reader at 1 Hz.
        let batteryProperties = getAppleSmartBatteryProperties()
        let battery = readBatteryInfo(properties: batteryProperties)
        let charger = readChargerInfo(properties: batteryProperties)
        let telemetry = readPowerTelemetry(properties: batteryProperties)
        let port = readPortInfo(properties: batteryProperties)

        // Read the live system-power meter before the USB pass: a provisional
        // (pre-metering) port row derives its wattage from this value. Smooth it
        // first — the raw meter carries workload noise and the plug-enumeration
        // burst, which would otherwise read as device watts.
        let smcSystem = smcReader.readFloat("PSTR") ?? 0
        let sysNow = Double(smcSystem)
        if systemPowerEMA == 0 {
            systemPowerEMA = sysNow
        } else {
            systemPowerEMA = systemPowerEMAAlpha * sysNow + (1 - systemPowerEMAAlpha) * systemPowerEMA
        }
        let usbPortReadings = readUSBPortPower(properties: batteryProperties, systemPowerNow: systemPowerEMA)
        let magSafeActive = readCCAttachedPorts(prefix: "Port-MagSafe").first != nil

        let smcWall = smcReader.readFloat("PDTR") ?? 0
        let smcBattery = smcReader.readFloat("SBAP") ?? 0

        // No main-actor hop: this whole function has been main-isolated since the F06
        // migration — the old DispatchQueue.main.async wrapper is gone with timerQueue.
        batteryInfo = battery
        chargerInfo = charger
        powerTelemetry = telemetry
        portInfo = port
        usbPorts = usbPortReadings

        // Input path: external power with the MagSafe transport inactive
        // means it arrives through a USB-C port, not the power cable. The
        // node's wattage stays `wallPower` — the original Wall figure, built
        // from System + charging on this same tick — so input and System
        // move in step for either path.
        powerInputViaUSB = (battery?.isPluggedIn ?? false) && !magSafeActive

        let newSystemPower = Double(smcSystem)
        let newBatteryPower = Double(smcBattery)
        if abs(newSystemPower - systemPower) > powerChangeThreshold {
            systemPower = newSystemPower
        }
        if abs(newBatteryPower - batteryPower) > powerChangeThreshold {
            batteryPower = newBatteryPower
        }

        // Charge power (W, positive = charging): IORegistry gauge V × I primary
        // (amperage negative = discharging, positive = charging), SMC SBAP fallback —
        // the same pair updateBatteryRate() uses. SBAP alone missed charging power.
        let chargingW: Double
        if let b = battery, b.voltage > 0, abs(b.amperage) > 0.5 {
            chargingW = b.voltage * b.amperage / 1000.0
        } else {
            chargingW = -newBatteryPower
        }

        // What the wall delivers: system draw plus battery charging/discharging.
        // On battery the wall delivers nothing (its energy was counted when charged).
        var newWallPower: Double
        if battery?.isPluggedIn == true {
            newWallPower = max(0, systemPower + chargingW)
        } else {
            newWallPower = 0
        }

        if newWallPower <= 0 && smcWall > 0 && battery?.isPluggedIn == true {
            newWallPower = Double(smcWall)
        }

        if abs(newWallPower - wallPower) > powerChangeThreshold {
            wallPower = newWallPower
        }

        var newCurrentPower: Double = 0
        if systemPower > 0 {
            newCurrentPower = systemPower
        } else if let telemetry = telemetry, telemetry.systemPower > 0 {
            newCurrentPower = telemetry.systemPower
        } else if batteryPower > 0 {
            newCurrentPower = batteryPower
        } else if let telemetry = telemetry, telemetry.batteryPower > 0 {
            newCurrentPower = telemetry.batteryPower
        } else if let battery = battery, battery.powerUsage > 0 {
            newCurrentPower = battery.powerUsage
        }

        if abs(newCurrentPower - currentPower) > powerChangeThreshold {
            currentPower = newCurrentPower
        }

        updateEnergyTracking()
    }

    private func updateEnergyTracking() {
        let now = Date()
        let sampleStart = lastReadingTime
        let timeDelta = now.timeIntervalSince(sampleStart) / 3600.0

        rollDayIfNeeded()

        // Accounting basis (decision 2026-12-08): what the WALL delivers, in every case.
        // Plugged in: system draw + battery charging. On battery: zero — that energy was
        // already counted when it was pulled from the wall at charge time, so battery
        // discharge is never counted separately (the same Wh would be counted twice).
        //
        // The ledger decides the rest (F04/F05/N02): a gap past maxSampleGapSeconds is
        // dropped rather than integrated at stale wattage; the band and the rate are taken
        // at the interval's START, so a sample straddling a boundary is priced in the band
        // it was consumed in; and while the wall is declared not paid, energy meters but
        // no cost accrues — the away interval is never billed, retroactively included.
        var energyDelta = 0.0
        if wallPower > 0 || lastWallReading > 0 {
            let avgPower = (wallPower + lastWallReading) / 2.0
            if avgPower > 0 {
                energyDelta = avgPower * timeDelta
            }
        }
        if energyDelta > 0 {
            ledger.integrate(energyWh: energyDelta,
                             offPeak: tariff.isTimeOfUse && tariff.isOffPeak(at: sampleStart),
                             rate: tariff.rate(at: sampleStart),
                             billed: !notPayingWall,
                             at: now)
        }

        let reading = EnergyReading(timestamp: now, power: currentPower)
        energyHistory.append(reading)
        // 120 samples: ~2 min of history with the panel open (1 s ticks) up to
        // ~6 min closed (3 s ticks). Was 30 — a 30–90 s window, too short to
        // see anything but the last few actions.
        if energyHistory.count > 120 {
            energyHistory.removeFirst()
        }

        updateBatteryRate()

        lastWallReading = wallPower
        lastReadingTime = now
    }

    private func updateBatteryRate() {
        guard let battery = batteryInfo else {
            batteryRatePerMinute = 0
            return
        }

        // Real pack voltage (it sags/rises under load); nominal only as a fallback.
        let packVolts = battery.voltage > 0 ? battery.voltage : battery.nominalVoltage
        let maxCapacityWh = Double(battery.maxCapacity) * packVolts / 1000.0
        guard maxCapacityWh > 0 else {
            batteryRatePerMinute = 0
            return
        }

        // Charge power in W, positive = charging.
        // Primary source: the IORegistry battery gauge, V × I — amperage is in mA and
        // Apple Silicon's gauge reports it NEGATIVE while discharging, POSITIVE while
        // charging (same source Activity Monitor uses; macpow reads it this way on
        // M1-M5). The SMC `SBAP` key stays only as a fallback when the gauge reads
        // zero or is absent — SBAP alone left this tile pinned at 0 (2026-12-08).
        let chargingPower: Double
        if battery.voltage > 0 && abs(battery.amperage) > 0.5 {
            chargingPower = battery.voltage * battery.amperage / 1000.0
        } else {
            chargingPower = -batteryPower
        }

        batteryRatePerMinute = (chargingPower / maxCapacityWh) * 100.0 / 60.0
    }

    /// Battery temperature from the SMC (°C). Apple Silicon doesn't publish it
    /// in the AppleSmartBattery IORegistry, so read the "TB?T" thermal keys.
    private func readBatteryTemperature() -> Double? {
        for key in ["TB0T", "TB1T", "TB2T"] {
            if let value = smcReader.readFloat(key), value > 0, value < 80 {
                return Double(value)
            }
        }
        return nil
    }

    private func readBatteryInfo(properties: [String: Any]?) -> BatteryInfo? {
        var info = BatteryInfo()

        let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]

        if let sources = sources {
            for source in sources {
                if let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] {
                    info.isCharging = desc[kIOPSIsChargingKey] as? Bool ?? false
                    info.isPluggedIn = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
                    info.currentCapacity = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
                    info.timeRemaining = desc[kIOPSTimeToEmptyKey] as? Int ?? 0
                    info.timeToFull = desc[kIOPSTimeToFullChargeKey] as? Int ?? 0
                }
            }
        }

        guard let properties = properties else { return info }

        if let voltage = properties["Voltage"] as? Int {
            info.voltage = Double(voltage) / 1000.0
        }

        let minVoltage = 10.0
        let maxVoltage = 12.6
        info.nominalVoltage = (minVoltage + maxVoltage) / 2.0

        if let amperage = properties["InstantAmperage"] as? UInt64 {
            info.amperage = convertSignedValue(amperage)
        } else if let amperage = properties["Amperage"] as? UInt64 {
            info.amperage = convertSignedValue(amperage)
        } else if let amperage = properties["InstantAmperage"] as? Int {
            info.amperage = Double(amperage)
        } else if let amperage = properties["Amperage"] as? Int {
            info.amperage = Double(amperage)
        }

        // On Apple Silicon the raw capacity/design values are nested inside
        // "BatteryData" rather than exposed at the top level.
        let batteryData = properties["BatteryData"] as? [String: Any]

        if let current = properties["CurrentCapacity"] as? Int {
            info.currentCapacity = current
        }
        if let currentRaw = properties["AppleRawCurrentCapacity"] as? Int {
            info.currentCapacityRaw = currentRaw
        } else if let remaining = batteryData?["RemainingCapacity"] as? Int {
            info.currentCapacityRaw = remaining
        }
        if let max = properties["AppleRawMaxCapacity"] as? Int {
            info.maxCapacity = max
        } else if let full = batteryData?["FullChargeCapacity"] as? Int {
            info.maxCapacity = full
        }
        if let design = properties["DesignCapacity"] as? Int {
            info.designCapacity = design
        } else if let design = batteryData?["DesignCapacity"] as? Int {
            info.designCapacity = design
        }

        if let cycles = properties["CycleCount"] as? Int {
            info.cycleCount = cycles
        }

        if let temp = properties["Temperature"] as? Int {
            info.temperature = (Double(temp) / 10.0) - 273.15
        } else if let smcTemp = readBatteryTemperature() {
            // Apple Silicon doesn't expose battery temp in IORegistry; read the SMC.
            info.temperature = smcTemp
        }

        if let charging = properties["IsCharging"] as? Bool {
            info.isCharging = charging
        }
        if let external = properties["ExternalConnected"] as? Bool {
            info.isPluggedIn = external
        }
        if let full = properties["FullyCharged"] as? Bool {
            info.fullyCharged = full
        }

        if let remaining = properties["TimeRemaining"] as? Int, remaining != 65535 {
            info.timeRemaining = remaining
        }
        if let toFull = properties["AvgTimeToFull"] as? Int, toFull != 65535 {
            info.timeToFull = toFull
        }

        info.powerUsage = abs(info.voltage * info.amperage / 1000.0)

        if info.designCapacity > 0 {
            info.batteryHealth = (Double(info.maxCapacity) / Double(info.designCapacity)) * 100.0
        }

        return info
    }

    private func readChargerInfo(properties: [String: Any]?) -> ChargerInfo? {
        var charger = ChargerInfo()

        if let adapterDetails = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            charger.isConnected = true
            charger.watts = adapterDetails["Watts"] as? Int ?? 0
            charger.familyCode = adapterDetails["FamilyCode"] as? Int ?? 0
            charger.name = adapterDetails["Name"] as? String ?? ""
            charger.serialNumber = adapterDetails["SerialNumber"] as? String ?? ""
            charger.isAppleAdapter = charger.familyCode > 0
        }

        guard let properties = properties else { return charger }

        if let external = properties["ExternalConnected"] as? Bool {
            charger.isConnected = external
        }

        if let chargerData = properties["ChargerData"] as? [String: Any] {
            if let chargerId = chargerData["ChargerID"] as? Int {
                charger.chargerId = chargerId
            }
            if let voltage = chargerData["ChargingVoltage"] as? Int {
                charger.chargingVoltage = Double(voltage) / 1000.0
            }
            if let current = chargerData["ChargingCurrent"] as? Int {
                charger.chargingCurrent = Double(current)
            }
        }

        if let adapterDetails = properties["AdapterDetails"] as? [String: Any] {
            if let familyCode = adapterDetails["FamilyCode"] as? Int {
                charger.familyCode = familyCode
                if familyCode > 0 {
                    charger.isAppleAdapter = true
                }
            }
            if let watts = adapterDetails["Watts"] as? Int {
                charger.watts = watts
            }
            if let isApple = adapterDetails["IsAppleBrand"] as? Bool {
                charger.isAppleAdapter = isApple
            }
            if let manufacturer = adapterDetails["Manufacturer"] as? String {
                if manufacturer.lowercased().contains("apple") {
                    charger.isAppleAdapter = true
                }
            }
            if let name = adapterDetails["Name"] as? String, !name.isEmpty {
                charger.name = name
                if name.lowercased().contains("apple") {
                    charger.isAppleAdapter = true
                }
            }
        }

        if charger.name.lowercased().contains("apple") {
            charger.isAppleAdapter = true
        }

        return charger
    }

    private func readPowerTelemetry(properties: [String: Any]?) -> PowerTelemetry? {
        guard let properties = properties,
              let powerData = properties["PowerTelemetryData"] as? [String: Any] else { return nil }

        var telemetry = PowerTelemetry()

        if let batteryPower = powerData["BatteryPower"] as? Int {
            telemetry.batteryPower = Double(batteryPower) / 1000.0
        } else if let batteryPower = powerData["BatteryPower"] as? UInt64 {
            if batteryPower < UInt64(Int32.max) {
                telemetry.batteryPower = Double(batteryPower) / 1000.0
            }
        }

        if let systemLoad = powerData["SystemLoad"] as? UInt64 {
            let signed = convertSignedValue(systemLoad)
            telemetry.systemPower = abs(signed) / 1000.0
        } else if let systemLoad = powerData["SystemLoad"] as? Int {
            telemetry.systemPower = abs(Double(systemLoad)) / 1000.0
        }

        if let systemPowerIn = powerData["SystemPowerIn"] as? UInt64 {
            telemetry.systemPowerIn = Double(systemPowerIn) / 1000.0
        } else if let systemPowerIn = powerData["SystemPowerIn"] as? Int {
            telemetry.systemPowerIn = Double(systemPowerIn) / 1000.0
        }

        if let wallEnergy = powerData["AccumulatedWallEnergyEstimate"] as? UInt64 {
            telemetry.accumulatedWallEnergy = Double(wallEnergy) / 1000.0
        }
        if let systemEnergy = powerData["AccumulatedSystemEnergyConsumed"] as? UInt64 {
            telemetry.accumulatedSystemEnergy = Double(systemEnergy) / 1000.0
        }
        if let batteryEnergy = powerData["AccumulatedBatteryPower"] as? UInt64 {
            telemetry.accumulatedBatteryPower = Double(batteryEnergy) / 1000.0
        }

        return telemetry
    }

    private func readPortInfo(properties: [String: Any]?) -> PortInfo? {
        guard let properties = properties,
              let portControllers = properties["PortControllerInfo"] as? [[String: Any]] else { return nil }

        var ports: [USBCPort] = []

        for (index, controller) in portControllers.enumerated() {
            var port = USBCPort(index: index)

            port.attachCount = controller["PortControllerAttachCount"] as? Int ?? 0
            port.detachCount = controller["PortControllerDetachCount"] as? Int ?? 0
            port.nPDOs = controller["PortControllerNPDOs"] as? Int ?? 0
            port.maxPower = controller["PortControllerMaxPower"] as? Int ?? 0
            port.portMode = controller["PortControllerPortMode"] as? Int ?? 0

            if let pdos = controller["PortControllerPortPDO"] as? [Int] {
                port.pdos = pdos.filter { $0 > 0 }
            }

            ports.append(port)
        }

        let activePortIndex = ports.firstIndex { $0.attachCount > 0 && $0.nPDOs > 0 }

        return PortInfo(ports: ports, activePortIndex: activePortIndex)
    }

    /// Live per-port USB-C delivery from `AppleSmartBattery` › `PowerOutDetails`
    /// (same IORegistry service the battery/charger reads come from).
    ///
    /// Measured 2026-12-09: after a replug, a port is *absent* from
    /// `PowerOutDetails` for up to ~60 s while the PD contract renegotiates —
    /// but the per-port CC transport service (`IOPortTransportStateCC`,
    /// `Active` flag) reflects the physical attach within seconds. So a row is
    /// shown while the port is CC-active OR has a live entry: instant
    /// disappearance on unplug, instant "negotiating…" row on replug.
    private func readUSBPortPower(properties: [String: Any]?, systemPowerNow: Double) -> [USBPortPower] {
        guard let properties = properties,
              let entries = properties["PowerOutDetails"] as? [[String: Any]] else { return [] }

        var result: [USBPortPower] = []
        var seenPortIndexes = Set<Int>()
        for (i, entry) in entries.enumerated() {
            let wattsMW = (entry["Watts"] as? Int) ?? 0
            let currentMA = (entry["Current"] as? Int) ?? 0
            guard wattsMW > 50 || currentMA > 10 else { continue }

            // N05: the enumerated fallback (i + 1) can collide with a real PortIndex from
            // another entry, and the merge logic below assumes indices are unique across
            // metered and provisional rows. First occurrence wins; duplicates are skipped.
            let portIndex = entry["PortIndex"] as? Int ?? i + 1
            guard !seenPortIndexes.contains(portIndex) else { continue }
            seenPortIndexes.insert(portIndex)

            result.append(USBPortPower(
                portIndex: portIndex,
                watts: Double(wattsMW) / 1000.0,
                voltage: Double(entry["AdapterVoltage"] as? Int ?? 0) / 1000.0,
                current: Double(currentMA) / 1000.0,
                configuredCurrent: Double(entry["ConfiguredCurrent"] as? Int ?? 0) / 1000.0,
                accumulatedEnergyWh: Double(entry["AccumulatedPower"] as? Int ?? 0) / 1000.0 / 3600.0
            ))
        }

        // Provisional rows from the port controllers' attach/detach counters.
        // Measured 2026-12-09: on a replug the AttachCount increments within
        // the poll while the metered PowerOutDetails entry lands ~60 s later
        // (59 s observed for a phone charging at 5 V, which forms no PD
        // contract and so never lights the FET/PDst fields); on an unplug the
        // DetachCount increments the same second the entry vanishes. So:
        // Att↑ opens a pending row, Det↑ kills it immediately, the metered
        // entry supersedes it, and a pending row expires after the metering
        // window if nothing ever lands (an idle dock plug).
        let now = Date()
        let usbCPorts = observedUSBCPortNumbers()
        var attached = readUSBPowerInPorts()
        for event in readPortControllerAttachEvents(properties: properties)
        where usbCPorts.isEmpty || usbCPorts.contains(event.port) {
            var tracker = usbPortTrackers[event.port] ?? USBPortTrackerState()
            if tracker.attach < 0 {
                tracker.attach = event.attach
                tracker.detach = event.detach
            } else if event.attach > tracker.attach {
                tracker.pendingSince = now
                tracker.baselineSystemPower = systemPowerNow
                tracker.attach = event.attach
            } else if event.attach < tracker.attach || event.detach < tracker.detach {
                tracker.pendingSince = nil   // controller re-initialised; don't trust it
            }
            if event.detach > tracker.detach {
                tracker.pendingSince = nil   // unplugged: the row dies immediately
                tracker.detach = event.detach
            }
            usbPortTrackers[event.port] = tracker
            if tracker.pendingSince != nil {
                attached.insert(event.port)
            }
        }

        // Expire pending states once the metering window has passed, and let a
        // live metered entry supersede any pending state for its port.
        for port in result.map({ $0.portIndex }) {
            usbPortTrackers[port]?.pendingSince = nil
        }
        for (port, tracker) in usbPortTrackers {
            if let since = tracker.pendingSince, now.timeIntervalSince(since) > usbNegotiationWindow {
                usbPortTrackers[port]?.pendingSince = nil
            }
        }

        for portNumber in attached.sorted() where !result.contains(where: { $0.portIndex == portNumber }) {
            // Derived wattage for a provisional row: the system meter is already
            // carrying the device's draw, so the excess over the plug-event
            // baseline is that draw. ~0 when the baseline already included it,
            // or when nothing is drawing yet (idle dock) — the UI then shows "—".
            let baseline = usbPortTrackers[portNumber]?.baselineSystemPower ?? systemPowerNow
            let derived = max(0, systemPowerNow - baseline)
            result.append(USBPortPower(
                portIndex: portNumber,
                watts: derived, voltage: 0, current: 0, configuredCurrent: 0, accumulatedEnergyWh: 0
            ))
        }

        // Folded ports are NOT dropped here: the row stays visible in a minimal
        // form (icon + "USB n" label, no wattage) and its wattage is added back
        // to System by `systemPowerNet` in the view. The view reads
        // `foldedUSBPorts` to render the minimal state.
        return result.sorted { $0.portIndex < $1.portIndex }
    }

    private struct USBControllerEvent {
        let port: Int
        let attach: Int
        let detach: Int
    }

    /// Attach/detach counters per port controller. Controller index + 1 maps to
    /// the physical port (validated by unplugging devices one at a time);
    /// this machine carries a 4th controller for the MagSafe wall contract,
    /// which callers must exclude via `observedUSBCPortNumbers()`.
    private func readPortControllerAttachEvents(properties: [String: Any]?) -> [USBControllerEvent] {
        guard let properties = properties,
              let controllers = properties["PortControllerInfo"] as? [[String: Any]] else { return [] }

        return controllers.enumerated().map { index, controller in
            USBControllerEvent(
                port: index + 1,
                attach: controller["PortControllerAttachCount"] as? Int ?? 0,
                detach: controller["PortControllerDetachCount"] as? Int ?? 0
            )
        }
    }

    /// Every built-in USB-C port number the registry exposes, active or not,
    /// from the persistent `Port-USB-C@N` CC transport services. Caps
    /// controller-derived ports so the MagSafe controller never becomes a
    /// phantom "USB 4".
    private func observedUSBCPortNumbers() -> Set<Int> {
        var ports = Set<Int>()
        var serviceIterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPortTransportStateCC"), &serviceIterator) == KERN_SUCCESS else {
            return ports
        }
        defer { IOObjectRelease(serviceIterator) }

        while true {
            let service = IOIteratorNext(serviceIterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let description = dict["TransportDescription"] as? String,
                  description.hasPrefix("Port-USB-C@"),
                  let portNumber = dict["ParentBuiltInPortNumber"] as? Int else { continue }

            ports.insert(portNumber)
        }
        return ports
    }

    /// Built-in USB-C ports currently *receiving* power (the Mac is the
    /// sink): a powered dock or display feeding the Mac back. Per-port
    /// `IOPortFeaturePowerIn` registry services carry an `Active` flag.
    private func readUSBPowerInPorts() -> Set<Int> {
        var ports = Set<Int>()
        var serviceIterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPortFeaturePowerIn"), &serviceIterator) == KERN_SUCCESS else {
            return ports
        }
        defer { IOObjectRelease(serviceIterator) }

        while true {
            let service = IOIteratorNext(serviceIterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let description = dict["Description"] as? String,
                  description.hasPrefix("Port-USB-C@"),
                  dict["Active"] as? Bool == true,
                  let portNumber = dict["ParentBuiltInPortNumber"] as? Int else { continue }

            ports.insert(portNumber)
        }
        return ports
    }

    /// Built-in ports with a CC (USB-C Configuration Channel) transport
    /// attached, filtered by `TransportDescription` prefix — either
    /// `Port-USB-C@N/CC` (a PD partner on a USB-C port) or `Port-MagSafe 3@1/CC`
    /// (the power cable). One persistent service per port; `Active` flips with
    /// the physical attach within seconds, unlike `PowerOutDetails`, which
    /// only appears once a delivery contract is published.
    private func readCCAttachedPorts(prefix: String = "Port-USB-C@") -> Set<Int> {
        var ports = Set<Int>()
        var serviceIterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPortTransportStateCC"), &serviceIterator) == KERN_SUCCESS else {
            return ports
        }
        defer { IOObjectRelease(serviceIterator) }

        while true {
            let service = IOIteratorNext(serviceIterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let description = dict["TransportDescription"] as? String,
                  description.hasPrefix(prefix),
                  dict["Active"] as? Bool == true,
                  let portNumber = dict["ParentBuiltInPortNumber"] as? Int else { continue }

            ports.insert(portNumber)
        }
        return ports
    }

    private func getAppleSmartBatteryProperties() -> [String: Any]? {
        var serviceIterator: io_iterator_t = 0
        let matchingDict = IOServiceNameMatching("AppleSmartBattery")

        // No manual CFRelease of matchingDict on the failure path: the current SDK header
        // (IOKitLib.h, IOServiceGetMatchingServices) states one reference is ALWAYS consumed
        // by the function, success or not — the 2026-11-14 audit's leak claim (F12) was wrong,
        // and adding a release here would double-free.
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &serviceIterator) == KERN_SUCCESS else {
            return nil
        }

        defer { IOObjectRelease(serviceIterator) }

        let service = IOIteratorNext(serviceIterator)
        defer { if service != 0 { IOObjectRelease(service) } }

        guard service != 0 else { return nil }

        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS else {
            return nil
        }

        return props?.takeRetainedValue() as? [String: Any]
    }

    private func convertSignedValue(_ value: UInt64) -> Double {
        if value > UInt64(Int64.max) {
            return Double(Int64(bitPattern: value))
        }
        return Double(value)
    }

    /// Cost of what the wall is delivering at the rate in force right now (wall basis,
    /// like the energy accounting: zero on battery). Zero while the wall is declared
    /// not paid — metering keeps running, only cost pauses.
    var costPerHour: Double {
        guard wallPower > 0, !notPayingWall else { return 0 }
        return (wallPower / 1000.0) * tariff.rate(at: Date())
    }

    // todayCost / lifetimeCost are ledger mirrors near the top of the class (N02: they no
    // longer zero out or re-price during the away pause).

    /// Share of today's metered energy that fell in an off-peak window, 0...1.
    var todayOffPeakShare: Double {
        ledger.todayEnergyWh > 0 ? min(1, ledger.todayOffPeakEnergyWh / ledger.todayEnergyWh) : 0
    }
}
