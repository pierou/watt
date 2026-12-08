import SwiftUI

// MARK: - Rate now

/// The band in force right now, what it costs, and when it changes. Re-rendered by the
/// metering tick, so a band flip appears within a few seconds without extra timers.
struct RateSection: View {
    @ObservedObject var powerMonitor: PowerMonitorService
    @State private var confirmNotPaying = false

    var body: some View {
        let tariff = powerMonitor.tariff
        let offPeak = tariff.isOffPeak()

        NativeSectionView(title: "Tariff") {
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: offPeak ? "moon.stars.fill" : "sun.max.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(offPeak ? .indigo : .orange)
                        .frame(width: 16)

                    Text(offPeak ? "Off-peak hours" : "Peak hours")
                        .font(.system(size: 12, weight: .semibold))

                    Spacer()

                    Text(Money.rate(tariff.rate(), powerMonitor.currency))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }

                HStack(spacing: 6) {
                    Text(tariff.nextTransitionText ?? "")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(String(format: "%.0f%% of today", powerMonitor.todayOffPeakShare * 100))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                }

                // "I don't pay this wall" — coffee shop, train, hotel. Session-scoped:
                // a fresh launch meters again. Cost/Today stop accumulating; the W tile
                // and the history chart keep working.
                HStack(spacing: 6) {
                    if powerMonitor.notPayingWall {
                        Image(systemName: "cup.and.saucer.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .frame(width: 14)
                        Text("Not paying — cost paused")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                    } else {
                        Button(action: { confirmNotPaying = true }) {
                            Label("I don't pay this wall", systemImage: "cup.and.saucer")
                        }
                        .buttonStyle(FooterButtonStyle())
                    }

                    Spacer()

                    if powerMonitor.notPayingWall {
                        Button("Resume metering") {
                            powerMonitor.setNotPayingWall(false)
                        }
                        .buttonStyle(FooterButtonStyle())
                    }
                }
            }
            .padding(.vertical, 1)
        }
        .confirmationDialog(
            "I don't pay this wall",
            isPresented: $confirmNotPaying,
            titleVisibility: .visible
        ) {
            Button("Pause cost", role: .cancel) {
                powerMonitor.setNotPayingWall(true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Cost and today's energy stop accumulating while this wall is in use. Metering and the power display keep running; relaunch the app to resume automatically.")
        }
    }
}
