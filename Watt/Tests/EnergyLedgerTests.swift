import XCTest
@testable import Watt

/// Tests for the energy/cost ledger — the accounting rules the 2026-12-10 audit demanded
/// (F04 sleep gaps, F05 rate edits, F11 day keys, N02 the away pause). Deterministic: dates
/// come from an explicit calendar, no test depends on when it runs or the machine's time zone.
final class EnergyLedgerTests: XCTestCase {

    private var utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        var c = DateComponents()
        c.year = year; c.month = month; c.day = day; c.hour = hour; c.minute = minute
        return utc.date(from: c)!
    }

    private var tariff: Tariff {
        var t = Tariff()
        t.mode = .peakOffPeak
        t.peakRate = 0.20
        t.offPeakRate = 0.10
        return t
    }

    /// Integrates a sample hours after the previous one. The app's per-second ticks bridge
    /// the gap in real life; the gap clamp itself is tested separately below.
    private func sample(_ ledger: inout EnergyLedger, _ wh: Double, offPeak: Bool = false, rate: Double, billed: Bool, at date: Date) {
        ledger.resync(at: date)
        XCTAssertTrue(ledger.integrate(energyWh: wh, offPeak: offPeak, rate: rate, billed: billed, at: date, calendar: utc))
    }

    // MARK: Accrual basics

    func testIntegrateAddsEnergyAndCost() {
        var ledger = EnergyLedger(day: "2026-12-10")
        let at = date(2026, 12, 10)
        XCTAssertTrue(ledger.integrate(energyWh: 1000, offPeak: false, rate: 0.20, billed: true, at: at, calendar: utc))
        XCTAssertEqual(ledger.todayEnergyWh, 1000, accuracy: 0.001)
        XCTAssertEqual(ledger.lifetimeEnergyWh, 1000, accuracy: 0.001)
        XCTAssertEqual(ledger.todayCost, 0.20, accuracy: 0.0001)   // 1 kWh at 0.20
        XCTAssertEqual(ledger.lifetimeCost, 0.20, accuracy: 0.0001)
        XCTAssertEqual(ledger.todayOffPeakEnergyWh, 0, accuracy: 0.001)
    }

    func testOffPeakEnergyIsSplitOut() {
        var ledger = EnergyLedger(day: "2026-12-10")
        ledger.integrate(energyWh: 600, offPeak: true, rate: 0.10, billed: true, at: date(2026, 12, 10), calendar: utc)
        XCTAssertEqual(ledger.todayOffPeakEnergyWh, 600, accuracy: 0.001)
        XCTAssertEqual(ledger.todayCost, 0.06, accuracy: 0.0001)   // 0.6 kWh at 0.10
    }

    // MARK: N02 — the away pause

    /// The regression the audit found: pausing used to be a display filter — energy kept
    /// metering, the cost tile showed 0, and unpausing re-billed the whole away interval.
    /// Cost must accrue only while billed, and never retroactively.
    func testPausedIntervalMetersEnergyButBooksNoCostEver() {
        var ledger = EnergyLedger(day: "2026-12-10")
        let base = date(2026, 12, 10, 8)

        sample(&ledger, 500, rate: 0.20, billed: true, at: base)
        // Away: 2 hours on someone else's wall.
        sample(&ledger, 900, rate: 0.20, billed: false, at: date(2026, 12, 10, 10))
        // Back home.
        sample(&ledger, 500, rate: 0.20, billed: true, at: date(2026, 12, 10, 12))

        XCTAssertEqual(ledger.todayEnergyWh, 1900, accuracy: 0.001)   // everything metered
        XCTAssertEqual(ledger.lifetimeEnergyWh, 1900, accuracy: 0.001)
        XCTAssertEqual(ledger.todayCost, 0.20, accuracy: 0.0001)      // 1.0 billed kWh at 0.20 — the 0.9 away kWh never charges
        XCTAssertEqual(ledger.lifetimeCost, 0.20, accuracy: 0.0001)
    }

    /// A paused day that archives still archives its energy with its (lower) cost.
    func testRolloverArchivesPausedDayWithAccruedCostOnly() {
        var ledger = EnergyLedger(day: "2026-12-10")
        sample(&ledger, 1000, rate: 0.20, billed: true, at: date(2026, 12, 10, 8))
        sample(&ledger, 4000, rate: 0.20, billed: false, at: date(2026, 12, 10, 23))
        ledger.rollDay(to: "2026-12-11")

        XCTAssertEqual(ledger.history.count, 1)
        XCTAssertEqual(ledger.history[0].energyUsed, 5000, accuracy: 0.001)
        XCTAssertEqual(ledger.history[0].cost ?? -1, 0.20, accuracy: 0.0001)
        XCTAssertEqual(ledger.todayEnergyWh, 0, accuracy: 0.001)
        XCTAssertEqual(ledger.lifetimeEnergyWh, 5000, accuracy: 0.001)
        XCTAssertEqual(ledger.lifetimeCost, 0.20, accuracy: 0.0001)
    }

    // MARK: F04 — sleep gaps

    /// A coalesced timer fire after sleep must book nothing: the old code integrated the
    /// whole sleep duration at the last known wattage, permanently inflating the lifetime
    /// total. The sample is dropped and the clock resynced.
    func testGapBeyondMaxIsDroppedAndResynced() {
        var ledger = EnergyLedger(day: "2026-12-10", lastSampleTime: date(2026, 12, 10, 23, 59))
        let afterSleep = date(2026, 12, 11, 9)   // ~9 h later

        XCTAssertFalse(ledger.integrate(energyWh: 500, offPeak: false, rate: 0.20, billed: true, at: afterSleep, calendar: utc))
        XCTAssertEqual(ledger.lifetimeEnergyWh, 0, accuracy: 0.001)
        XCTAssertEqual(ledger.lifetimeCost, 0, accuracy: 0.0001)
        XCTAssertEqual(ledger.lastSampleTime, afterSleep)

        // The next normal sample is accepted, and rolls the day over on its own.
        XCTAssertTrue(ledger.integrate(energyWh: 10, offPeak: false, rate: 0.20, billed: true,
                                       at: afterSleep.addingTimeInterval(EnergyLedger.maxSampleGapSeconds / 2),
                                       calendar: utc))
        XCTAssertEqual(ledger.day, "2026-12-11")
        XCTAssertEqual(ledger.todayEnergyWh, 10, accuracy: 0.001)
    }

    /// Gaps inside the clamp (a slow tick, a busy machine) still integrate.
    func testNormalGapsAreAccepted() {
        var ledger = EnergyLedger(day: "2026-12-10", lastSampleTime: date(2026, 12, 10, 12))
        XCTAssertTrue(ledger.integrate(energyWh: 5, offPeak: false, rate: 0.20, billed: true,
                                       at: date(2026, 12, 10, 12).addingTimeInterval(5), calendar: utc))
        XCTAssertEqual(ledger.todayEnergyWh, 5, accuracy: 0.001)
    }

    func testResyncAnchorsWithoutBooking() {
        var ledger = EnergyLedger(day: "2026-12-10", lastSampleTime: date(2026, 12, 10, 8))
        let wake = date(2026, 12, 10, 20)
        ledger.resync(at: wake)
        XCTAssertEqual(ledger.lastSampleTime, wake)
        XCTAssertEqual(ledger.todayEnergyWh, 0, accuracy: 0.001)
    }

    // MARK: F05 — rate edits never rewrite stored money

    /// Each interval keeps the rate it was metered at. A later edit to the tariff changes
    /// only future samples — the stored totals are untouched by anything but `integrate`.
    func testRateEditsDoNotRewriteAccruedCost() {
        var ledger = EnergyLedger(day: "2026-12-10")
        sample(&ledger, 1000, rate: 0.20, billed: true, at: date(2026, 12, 10, 9))
        // Tariff edited to 0.50 between samples:
        sample(&ledger, 1000, rate: 0.50, billed: true, at: date(2026, 12, 10, 10))

        XCTAssertEqual(ledger.todayCost, 0.20 + 0.50, accuracy: 0.0001)
        XCTAssertEqual(ledger.lifetimeCost, 0.70, accuracy: 0.0001)
    }

    /// The legacy migration helper: stored energy priced at the tariff in force, flat
    /// tariffs ignoring any off-peak split.
    func testLegacyPriceHelper() {
        let t = tariff
        XCTAssertEqual(EnergyLedger.price(energyWh: 1000, offPeakEnergyWh: 400, tariff: t),
                       0.6 * 0.20 + 0.4 * 0.10, accuracy: 0.0001)
        var flat = t
        flat.mode = .flat
        XCTAssertEqual(EnergyLedger.price(energyWh: 1000, offPeakEnergyWh: 400, tariff: flat),
                       0.20, accuracy: 0.0001)
        // An off-peak split can never exceed the total.
        XCTAssertEqual(EnergyLedger.price(energyWh: 100, offPeakEnergyWh: 400, tariff: t),
                       0.1 * 0.10, accuracy: 0.0001)
    }

    // MARK: F11 — day keys

    /// The key must be invariant to the system calendar: a Buddhist-calendar machine and a
    /// Gregorian one produce the same key for the same instant, because day rollover keys
    /// off string equality.
    func testDayKeyIsCalendarProof() {
        let at = date(2026, 12, 10, 23, 30)
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = utc.timeZone
        XCTAssertEqual(EnergyLedger.dayKey(from: at, calendar: utc), "2026-12-10")
        XCTAssertEqual(EnergyLedger.dayKey(from: at, calendar: buddhist), "2026-12-10")
    }

    /// The key follows the calendar's time zone, not UTC: 23:30 in Paris on Dec 10 is
    /// already Dec 11 in Tokyo.
    func testDayKeyFollowsTheCalendarTimeZone() {
        var tokyo = utc
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let parisLateEvening = date(2026, 12, 10, 23, 30)   // built in UTC here
        XCTAssertEqual(EnergyLedger.dayKey(from: parisLateEvening, calendar: tokyo), "2026-12-11")
    }

    // MARK: Rollover and history

    func testRolloverResetsTodayAndKeepsLifetime() {
        var ledger = EnergyLedger(day: "2026-12-10")
        ledger.integrate(energyWh: 800, offPeak: true, rate: 0.10, billed: true, at: date(2026, 12, 10), calendar: utc)
        ledger.rollDay(to: "2026-12-11")
        XCTAssertEqual(ledger.day, "2026-12-11")
        XCTAssertEqual(ledger.todayEnergyWh, 0, accuracy: 0.001)
        XCTAssertEqual(ledger.todayOffPeakEnergyWh, 0, accuracy: 0.001)
        XCTAssertEqual(ledger.todayCost, 0, accuracy: 0.0001)
        XCTAssertEqual(ledger.lifetimeEnergyWh, 800, accuracy: 0.001)
    }

    func testEmptyDayIsNotArchived() {
        var ledger = EnergyLedger(day: "2026-12-10")
        ledger.rollDay(to: "2026-12-11")
        XCTAssertTrue(ledger.history.isEmpty)
    }

    func testHistoryIsCapped() {
        var ledger = EnergyLedger(day: "2026-01-01")
        for i in 0...(EnergyLedger.maxHistoryDays + 5) {
            let at = date(2026, 1, 1).addingTimeInterval(TimeInterval(i) * 86400)
            ledger.resync(at: at)   // daily samples are a day apart — resync past the gap clamp
            ledger.integrate(energyWh: 1, offPeak: false, rate: 0.1, billed: true, at: at, calendar: utc)
        }
        XCTAssertEqual(ledger.history.count, EnergyLedger.maxHistoryDays)
    }

    // MARK: Persistence shape

    /// Records written before `cost` existed must still decode (the migration path in
    /// `loadLifetimeStats` derives the value once); new records round-trip it.
    func testLegacyRecordDecodesWithoutCost() throws {
        let legacy = Data("""
        [{"date":"2026-11-01","energyUsed":123.5,"offPeakEnergyUsed":12.0}]
        """.utf8)
        let records = try JSONDecoder().decode([DailyEnergyRecord].self, from: legacy)
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records[0].cost)
        XCTAssertEqual(records[0].offPeakEnergyUsed, 12.0)

        let new = Data("""
        [{"date":"2026-12-01","energyUsed":10,"offPeakEnergyUsed":null,"cost":0.5}]
        """.utf8)
        let decoded = try JSONDecoder().decode([DailyEnergyRecord].self, from: new)
        XCTAssertEqual(decoded[0].cost, 0.5)
        XCTAssertNil(decoded[0].offPeakEnergyUsed)
    }

    func testRecordsRoundTripThroughCodable() throws {
        var ledger = EnergyLedger(day: "2026-12-10")
        ledger.integrate(energyWh: 250, offPeak: true, rate: 0.1, billed: true, at: date(2026, 12, 10), calendar: utc)
        ledger.rollDay(to: "2026-12-11")
        let data = try JSONEncoder().encode(ledger.history)
        let decoded = try JSONDecoder().decode([DailyEnergyRecord].self, from: data)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].date, "2026-12-10")
        XCTAssertEqual(decoded[0].energyUsed, 250, accuracy: 0.001)
        XCTAssertEqual(decoded[0].cost ?? -1, 0.025, accuracy: 0.00001)
    }
}