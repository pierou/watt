import Foundation

/// One archived day. `cost` is the money accrued while this day's energy was metered, at the
/// rates in force *then* (audit 2026-12-10, F05). Nil in records written before cost accrual
/// existed; readers derive it once from the then-current tariff and store the result (see
/// `PowerMonitorService.loadLifetimeStats`).
struct DailyEnergyRecord: Codable, Identifiable {
    var id: String { date }
    let date: String
    var energyUsed: Double
    /// Wh of `energyUsed` billed at the off-peak rate. Nil in records written before
    /// time-of-use pricing existed, and always nil under a flat tariff.
    var offPeakEnergyUsed: Double?
    /// Currency units accrued for this day at metering time. Nil = legacy record.
    var cost: Double?
}

/// Pure energy-and-cost accounting. No IOKit, no timers, no UserDefaults: every rule the
/// 2026-12-10 audit demanded lives here as a testable mutation, and the service only feeds it
/// samples and mirrors it out.
///
/// The rules, with the finding each one answers:
///
/// - **Cost accrues at metering time, at the rate in force then** (F05). Editing the tariff
///   changes what the *future* costs, never the stored totals. The old computed form priced
///   all stored energy at the current rate, so a rate edit rewrote the displayed history.
/// - **`billed == false` meters energy but books no cost** (N02, the away pause). The away
///   interval is never charged — not during, and not retroactively on unpause.
/// - **A sample whose gap exceeds `maxSampleGapSeconds` is dropped, not integrated** (F04).
///   A coalesced timer fire after sleep used to book the whole sleep duration at the last
///   known wattage, permanently inflating the lifetime total.
/// - **Day keys are Gregorian `yyyy-MM-dd` strings built from calendar components** (F11),
///   not a locale-sensitive formatter: a non-Gregorian system calendar or non-Latin numerals
///   can no longer double-archive or fail to roll a day.
struct EnergyLedger {
    /// Archived days kept. Was a bare literal in the service; now a named constant.
    static let maxHistoryDays = 90

    /// Ticks are 1 s (panel open) / 3 s (closed); a gap beyond this is sleep or a stalled
    /// timer, and integrating it would book phantom energy (F04).
    static let maxSampleGapSeconds: TimeInterval = 10

    // MARK: State

    private(set) var day: String
    private(set) var todayEnergyWh: Double = 0
    private(set) var todayOffPeakEnergyWh: Double = 0
    /// Currency units accrued for the current day at metering-time rates.
    private(set) var todayCost: Double = 0
    private(set) var lifetimeEnergyWh: Double = 0
    private(set) var lifetimeOffPeakEnergyWh: Double = 0
    private(set) var lifetimeCost: Double = 0
    private(set) var history: [DailyEnergyRecord] = []
    private(set) var lastSampleTime: Date?

    /// Memberwise init so callers (the service's load path, the tests) can seed state
    /// explicitly. Everything but `day` defaults to a clean slate.
    init(day: String = EnergyLedger.dayKey(from: Date()),
         todayEnergyWh: Double = 0,
         todayOffPeakEnergyWh: Double = 0,
         todayCost: Double = 0,
         lifetimeEnergyWh: Double = 0,
         lifetimeOffPeakEnergyWh: Double = 0,
         lifetimeCost: Double = 0,
         history: [DailyEnergyRecord] = [],
         lastSampleTime: Date? = nil) {
        self.day = day
        self.todayEnergyWh = todayEnergyWh
        self.todayOffPeakEnergyWh = todayOffPeakEnergyWh
        self.todayCost = todayCost
        self.lifetimeEnergyWh = lifetimeEnergyWh
        self.lifetimeOffPeakEnergyWh = lifetimeOffPeakEnergyWh
        self.lifetimeCost = lifetimeCost
        self.history = history
        self.lastSampleTime = lastSampleTime
    }

    // MARK: Day keys (F11)

    /// The day key for `date`: Gregorian calendar components formatted by hand. Deliberately
    /// not a `DateFormatter` — a formatter inherits the system calendar (a Buddhist-calendar
    /// machine would emit year 2569) and its locale's numerals, and day rollover keys off
    /// string equality, so either would silently break archiving.
    static func dayKey(from date: Date, calendar: Calendar = .current) -> String {
        // Calendar.identifier is read-only, so build a Gregorian calendar that keeps the
        // caller's time zone: the key follows the zone, never the calendar system.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let c = gregorian.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { return "unknown" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    // MARK: Sampling

    /// Integrates the interval that ended at `date`. Returns `false` — having booked
    /// nothing — when the gap since the previous sample exceeds `maxSampleGapSeconds`
    /// (F04); `lastSampleTime` is resynced either way, so the next sample is normal.
    ///
    /// - Parameters:
    ///   - energyWh: wall-basis energy for the interval (already averaged over the sample).
    ///   - offPeak: whether the interval fell in an off-peak band — decided at the interval's
    ///     *start*, not at read time (the sample straddles the boundary).
    ///   - rate: the tariff rate in force at the interval's start (F05).
    ///   - billed: `false` while the wall is declared not paid (N02): energy still meters,
    ///     cost does not accrue, and unpausing never charges the away interval.
    @discardableResult
    mutating func integrate(energyWh: Double,
                            offPeak: Bool,
                            rate: Double,
                            billed: Bool,
                            at date: Date,
                            calendar: Calendar = .current) -> Bool {
        rollDay(to: Self.dayKey(from: date, calendar: calendar))

        if let last = lastSampleTime, date.timeIntervalSince(last) > Self.maxSampleGapSeconds {
            lastSampleTime = date
            return false
        }
        lastSampleTime = date

        guard energyWh > 0 else { return true }
        todayEnergyWh += energyWh
        lifetimeEnergyWh += energyWh
        if offPeak {
            todayOffPeakEnergyWh += energyWh
            lifetimeOffPeakEnergyWh += energyWh
        }
        if billed {
            let costDelta = energyWh / 1000.0 * rate
            todayCost += costDelta
            lifetimeCost += costDelta
        }
        return true
    }

    /// Re-anchor the sampling clock without booking anything — after wake from sleep, so a
    /// coalesced timer fire cannot integrate the sleep interval (F04, belt to the gap clamp's
    /// braces).
    mutating func resync(at date: Date) {
        lastSampleTime = date
    }

    // MARK: Day rollover

    /// Archives the current day (if it metered anything) and starts a fresh one.
    mutating func rollDay(to key: String) {
        guard key != day else { return }
        if todayEnergyWh > 0 {
            appendRecord(DailyEnergyRecord(date: day,
                                           energyUsed: todayEnergyWh,
                                           offPeakEnergyUsed: todayOffPeakEnergyWh,
                                           cost: todayCost))
        }
        day = key
        todayEnergyWh = 0
        todayOffPeakEnergyWh = 0
        todayCost = 0
    }

    private mutating func appendRecord(_ record: DailyEnergyRecord) {
        if let index = history.firstIndex(where: { $0.date == record.date }) {
            history[index] = record
        } else {
            history.append(record)
            if history.count > Self.maxHistoryDays {
                history.removeFirst(history.count - Self.maxHistoryDays)
            }
        }
    }

    // MARK: Legacy pricing

    /// The old computed form: price stored energy at the tariff in force. Kept only for the
    /// one-time migration of records written before cost accrual existed — new money always
    /// comes out of `integrate`.
    static func price(energyWh: Double, offPeakEnergyWh: Double, tariff: Tariff) -> Double {
        let offPeak = tariff.isTimeOfUse ? min(offPeakEnergyWh, energyWh) : 0
        return ((energyWh - offPeak) / 1000.0) * tariff.peakRate
             + (offPeak / 1000.0) * tariff.offPeakRate
    }
}