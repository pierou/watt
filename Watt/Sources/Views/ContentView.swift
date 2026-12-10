import SwiftUI
import ServiceManagement

private func batteryColor(for level: Int) -> Color { level <= 20 ? .red : level <= 40 ? .orange : .green }
private func batteryIcon(for level: Int) -> String { level <= 10 ? "battery.0" : level <= 25 ? "battery.25" : level <= 50 ? "battery.50" : level <= 75 ? "battery.75" : "battery.100" }
private func batteryRateText(_ rate: Double) -> String { String(format: "%@%.2f%%/m", rate >= 0 ? "+" : "", rate) }

// MARK: - Liquid Glass helpers (macOS 26+), with graceful fallback

extension View {
    /// Applies a Liquid Glass material clipped to `shape` on macOS 26+,
    /// falling back to a translucent material + hairline on older systems.
    @ViewBuilder
    func glassCard<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self
                .background(Color.primary.opacity(0.035))
                .clipShape(shape)
                .overlay(shape.stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
        }
    }

    /// A circular glass control on macOS 26+, falling back to the custom footer style.
    @ViewBuilder
    func glassControl() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass).buttonBorderShape(.circle)
        } else {
            self.buttonStyle(FooterButtonStyle())
        }
    }
}

struct ContentView: View {
    @ObservedObject var powerMonitor: PowerMonitorService
    @ObservedObject var systemMetrics: SystemMetricsService
    @Environment(\.colorScheme) var colorScheme
    @State private var route: PanelRoute = .main

    var body: some View {
        panel
            .frame(width: 288)
            .fixedSize()
    }

    @ViewBuilder
    private var panel: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                routedContent
            }
        } else {
            routedContent
        }
    }

    @ViewBuilder
    private var routedContent: some View {
        ZStack(alignment: .top) {
            panelBackground
                .ignoresSafeArea()

            Group {
                switch route {
                case .main:
                    mainPanel
                        .transition(.opacity)
                case .settings:
                    SettingsView(powerMonitor: powerMonitor, onBack: { goMain() })
                        .transition(.opacity)
                case .about:
                    AboutView(onBack: { goMain() })
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.22), value: route)
    }

    private func goMain() { route = .main }

    /// The whole-panel backing: the standard legible menu material (as native menus use),
    /// so text stays readable. Liquid Glass is reserved for the cards and control chips.
    ///
    /// `state: .active` on purpose, not the representable's default
    /// `.followsWindowActiveState`: when the panel loses key focus (another app clicked,
    /// menu-bar dropdown dismissed), AppKit drops the material to its inactive appearance —
    /// a flat, near-opaque fill. Pinning the active state keeps the blur alive while the
    /// user works elsewhere, which is the whole point of a floating panel.
    private var panelBackground: some View {
        VisualEffectView(material: .menu, blendingMode: .behindWindow, state: .active)
    }

    private var mainPanel: some View {
        VStack(spacing: 0) {
            HeroHeaderView(powerMonitor: powerMonitor)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    SystemMetricsSection(metricsService: systemMetrics)
                    PowerFlowSection(powerMonitor: powerMonitor)
                    BatterySection(powerMonitor: powerMonitor)
                    // Always shown: it also carries the "I don't pay this wall" button,
                    // which must work under a flat tariff too (coffee shop, train...).
                    RateSection(powerMonitor: powerMonitor)
                    HistorySection(powerMonitor: powerMonitor)
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .padding(.bottom, 2)
            }

            AppFooterView(powerMonitor: powerMonitor, route: $route)
        }
    }
}

enum PanelRoute {
    case main, settings, about
}

// MARK: - Inline panel header with a back control

struct InlinePanelHeader: View {
    let title: String
    let onBack: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .glassControl()

            Text(title)
                .font(.system(size: 15, weight: .semibold))

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }
}

// MARK: - Hero Header

struct HeroHeaderView: View {
    @ObservedObject var powerMonitor: PowerMonitorService

    var body: some View {
        VStack(spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(String(format: "%.1f", powerMonitor.currentPower))
                    .font(.system(size: 44, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                Text("W")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 10)

            if let time = timeText {
                Text(time)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    private var timeText: String? {
        guard let b = powerMonitor.batteryInfo else { return nil }
        if b.isCharging { return b.formattedTimeToFull == "--" ? nil : "\(b.formattedTimeToFull) to full" }
        if !b.isPluggedIn { return b.formattedTimeRemaining == "--" ? nil : "\(b.formattedTimeRemaining) left" }
        return "Fully Charged"
    }
}

// MARK: - Battery Section

struct BatterySection: View {
    @ObservedObject var powerMonitor: PowerMonitorService

    var body: some View {
        NativeSectionView(id: "battery", title: "Battery") {
            if let battery = powerMonitor.batteryInfo {
                HStack(alignment: .top, spacing: 8) {
                    BatteryIconView(
                        percentage: battery.currentCapacity,
                        voltage: battery.voltage,
                        currentCapacityRaw: battery.currentCapacityRaw,
                        maxCapacity: battery.maxCapacity,
                        nominalVoltage: battery.nominalVoltage,
                        color: batteryColor(for: battery.currentCapacity)
                    )
                    .frame(maxHeight: .infinity, alignment: .center)

                    VStack(alignment: .leading, spacing: 4) {
                        StatRow(label: "Cycles", value: "\(battery.cycleCount)")
                        StatRow(label: "Temp", value: battery.temperature > 0 ? String(format: "%.0f°C", battery.temperature) : "—")
                        StatRow(label: "Health", value: battery.batteryHealth > 0 ? String(format: "%.0f%%", battery.batteryHealth) : "—")
                        StatRow(
                            label: "Rate",
                            value: batteryRateText(powerMonitor.batteryRatePerMinute),
                            valueColor: powerMonitor.batteryRatePerMinute >= 0 ? .green : .orange
                        )
                    }

                    Spacer()

                    if let charger = powerMonitor.chargerInfo, charger.isConnected {
                        VStack(alignment: .trailing, spacing: 4) {
                            HStack(spacing: 3) {
                                if charger.isAppleAdapter {
                                    Image(systemName: "apple.logo")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                }
                                if charger.watts > 0 {
                                    Text("\(charger.watts)W")
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }

                            if charger.watts > 0 {
                                let (voltage, current) = usbcPDSpecs(watts: charger.watts)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(String(format: "%.0fV", voltage))
                                    Text(String(format: "%.1fA", current))
                                }
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.green)
                                .fixedSize()
                            }
                        }
                    }
                }
            }
        }
    }

    private func usbcPDSpecs(watts: Int) -> (Double, Double) {
        let v: Double = watts <= 15 ? 5 : watts <= 27 ? 9 : watts <= 45 ? 15 : watts <= 100 ? 20 : watts <= 140 ? 28 : watts <= 180 ? 36 : 48
        return (v, Double(watts) / v)
    }
}

enum BatteryDisplayMode: CaseIterable {
    case percentage
    case voltage
    case wattHours
}

struct BatteryIconView: View {
    let percentage: Int
    let voltage: Double
    let currentCapacityRaw: Int
    let maxCapacity: Int
    let nominalVoltage: Double
    let color: Color

    @State private var displayMode: BatteryDisplayMode = .percentage
    @State private var isHovered: Bool = false

    private let batteryWidth: CGFloat = 72
    private let batteryHeight: CGFloat = 36

    private var currentWh: Double { Double(currentCapacityRaw) * nominalVoltage / 1000.0 }
    private var maxWh: Double { Double(maxCapacity) * nominalVoltage / 1000.0 }

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(Color.primary.opacity(isHovered ? 0.35 : 0.2), lineWidth: 1)
                .frame(width: batteryWidth, height: batteryHeight)

            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.4 : 0.25))
                .frame(width: 3, height: 12)
                .offset(x: batteryWidth + 0.5)

            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(color.gradient)
                .frame(width: max(3, (batteryWidth - 4) * CGFloat(percentage) / 100), height: batteryHeight - 4)
                .padding(.leading, 2)

            displayText
                .foregroundStyle(percentage > 50 ? .black : .white)
                .frame(width: batteryWidth, height: batteryHeight)
        }
        .frame(width: batteryWidth + 4, height: batteryHeight)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.1)) {
                cycleDisplayMode()
            }
        }
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: isHovered)
    }

    @ViewBuilder
    private var displayText: some View {
        switch displayMode {
        case .percentage:
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("\(percentage)")
                    .font(.system(size: 14, weight: .semibold))
                Text("%")
                    .font(.system(size: 10, weight: .medium))
                    .opacity(0.7)
            }
        case .voltage:
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(String(format: "%.2f", voltage))
                    .font(.system(size: 13, weight: .semibold))
                Text("V")
                    .font(.system(size: 9, weight: .medium))
                    .opacity(0.7)
            }
        case .wattHours:
            VStack(spacing: 0) {
                Text(String(format: "%.1f", currentWh))
                    .font(.system(size: 12, weight: .semibold))
                Text(String(format: "/ %.0f Wh", maxWh))
                    .font(.system(size: 8, weight: .medium))
                    .opacity(0.7)
            }
        }
    }

    private func cycleDisplayMode() {
        let allModes = BatteryDisplayMode.allCases
        if let currentIndex = allModes.firstIndex(of: displayMode) {
            let nextIndex = (currentIndex + 1) % allModes.count
            displayMode = allModes[nextIndex]
        }
    }
}

struct StatRow: View {
    let label: String
    let value: String
    var valueColor: Color? = nil

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Text(value)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(valueColor ?? .primary)
                // Keep the value on a single line (e.g. "+8.80%/m" must not wrap).
                .lineLimit(1)
                .fixedSize()
        }
        // 92 pt fits "Rate" + a full "+8.80%/m" value on one line. The Battery
        // row's gap is 8 pt (not 10) to keep the row from overflowing and
        // squeezing the charger block (which wrapped "140W" at 96 pt).
        .frame(width: 92)
    }
}

// MARK: - Power Flow Section

struct PowerFlowSection: View {
    @ObservedObject var powerMonitor: PowerMonitorService

    private var isPluggedIn: Bool { powerMonitor.batteryInfo?.isPluggedIn ?? false }
    private var batteryPower: Double { powerMonitor.batteryPower }
    private var wallPower: Double { powerMonitor.wallPower }
    private var systemPower: Double { powerMonitor.systemPower }

    private var isBatteryCharging: Bool { batteryPower < -0.5 }
    private var isBatteryDischarging: Bool { batteryPower > 0.5 }
    /// Total delivery across all attached USB-C ports, W.
    private var totalUSBPower: Double { powerMonitor.usbPorts.reduce(0) { $0 + $1.watts } }
    /// Input through USB-C ports (dock/display feeding the Mac), W.
    private var powerInputViaUSB: Bool { powerMonitor.powerInputViaUSB }
    /// The machine's own draw: system metering includes USB delivery, so
    /// subtract it to show compute/storage separately from peripherals. A port
    /// the user has folded into System (tapped its row) is added back.
    private var foldedUSBWatts: Double {
        powerMonitor.usbPorts
            .filter { powerMonitor.foldedUSBPorts.contains($0.portIndex) }
            .reduce(0) { $0 + $1.watts }
    }
    private var systemPowerNet: Double { max(0, systemPower - totalUSBPower + foldedUSBWatts) }

    var body: some View {
        NativeSectionView(id: "powerFlow", title: "Power Flow") {
            HStack(alignment: .center, spacing: 6) {
                if isPluggedIn {
                    VStack(spacing: 4) {
                        // One input node, labelled by the path the power
                        // actually takes: the MagSafe transport is active for
                        // the power cable; external power without it arrives
                        // through a USB-C port. Same look either way.
                        if wallPower >= 0.05 {
                            PowerNodeView(
                                label: powerInputViaUSB ? "USB In" : "Power Cable",
                                value: String(format: "%.1fW", wallPower),
                                icon: "bolt.fill",
                                color: .orange
                            )
                        }
                        if isBatteryDischarging {
                            PowerNodeView(
                                label: "Battery",
                                value: String(format: "%.1fW", batteryPower),
                                icon: batteryIcon(for: powerMonitor.batteryInfo?.currentCapacity ?? 50),
                                color: .orange
                            )
                        }
                    }
                } else {
                    PowerNodeView(
                        label: "Battery",
                        value: String(format: "%.1fW", batteryPower),
                        icon: batteryIcon(for: powerMonitor.batteryInfo?.currentCapacity ?? 50),
                        color: batteryColor(for: powerMonitor.batteryInfo?.currentCapacity ?? 50)
                    )
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)

                if isPluggedIn && isBatteryCharging {
                    VStack(spacing: 4) {
                        PowerNodeView(
                            label: "System",
                            value: String(format: "%.1fW", systemPowerNet),
                            icon: "laptopcomputer",
                            color: .blue
                        )
                        // One node per attached port, including a freshly
                        // replugged one still waiting for its metered watts.
                        // Tap a row to fold its watts into System (dimmed,
                        // persisted); tap again to restore the row.
                        ForEach(powerMonitor.usbPorts) { port in
                            let folded = powerMonitor.foldedUSBPorts.contains(port.portIndex)
                            PowerNodeView(
                                label: "USB \(port.portIndex)",
                                value: port.watts >= 0.05 ? String(format: "%.1fW", port.watts) : "—",
                                icon: "cable.coaxial",
                                color: .purple,
                                folded: folded
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                powerMonitor.toggleUSBPortFolded(port.portIndex)
                            }
                            .help(folded ? "Restore this port's row" : "Fold this port's watts into System")
                        }
                        PowerNodeView(
                            label: "Battery",
                            value: String(format: "%.1fW", abs(batteryPower)),
                            icon: "battery.100.bolt",
                            color: .green
                        )
                    }
                } else {
                    VStack(spacing: 4) {
                        PowerNodeView(
                            label: "System",
                            value: String(format: "%.1fW", systemPowerNet),
                            icon: "laptopcomputer",
                            color: .blue
                        )
                        ForEach(powerMonitor.usbPorts) { port in
                            let folded = powerMonitor.foldedUSBPorts.contains(port.portIndex)
                            PowerNodeView(
                                label: "USB \(port.portIndex)",
                                value: port.watts >= 0.05 ? String(format: "%.1fW", port.watts) : "—",
                                icon: "cable.coaxial",
                                color: .purple,
                                folded: folded
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                powerMonitor.toggleUSBPortFolded(port.portIndex)
                            }
                            .help(folded ? "Restore this port's row" : "Fold this port's watts into System")
                        }
                    }
                }
            }
            .animation(.easeInOut(duration: 0.25), value: flowLayoutKey)
        }
    }

    /// Changes whenever the number of rows on either side flips, so the
    /// resize can animate smoothly instead of snapping the whole window.
    private var flowLayoutKey: Int {
        (isPluggedIn ? 1 : 0) | (isBatteryCharging ? 2 : 0) | (isBatteryDischarging ? 4 : 0) | (powerMonitor.usbPorts.isEmpty ? 0 : 8) | (powerInputViaUSB ? 16 : 0)
    }
}
// MARK: - Native Section View

struct NativeSectionView<Content: View>: View {
    let title: String?
    let sectionID: String
    @ViewBuilder let content: Content
    @State private var isCollapsed: Bool

    init(id: String? = nil, title: String? = nil, @ViewBuilder content: () -> Content) {
        let key = id ?? title ?? "section"
        self.sectionID = key
        self.title = title
        self.content = content()
        _isCollapsed = State(initialValue: UserDefaults.standard.bool(forKey: "com.watt.collapsedSection.\(key)"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = title {
                Button(action: toggleCollapsed) {
                    HStack(spacing: 4) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .frame(width: 8)
                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.leading, 2)
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? "Expand \(title)" : "Collapse \(title)")
            }
            if !isCollapsed {
                content
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .glassCard(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func toggleCollapsed() {
        withAnimation(.easeInOut(duration: 0.2)) { isCollapsed.toggle() }
        UserDefaults.standard.set(isCollapsed, forKey: "com.watt.collapsedSection.\(sectionID)")
    }
}

struct PowerNodeView: View {
    let label: String
    let value: String
    let icon: String
    let color: Color
    /// Compact look for a USB row folded into System: no wattage (System
    /// carries it), just the icon + the "USB n" label, so the row stays
    /// identifiable and tappable without adding information to the panel.
    var folded: Bool = false

    var body: some View {
        if folded {
            // Minimal: no wattage (System carries it now), just the icon and
            // the "USB n" label, so the row stays identifiable and tappable
            // without adding information to the panel.
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        } else {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(color)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 0) {
                    Text(value)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    Text(label)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.03))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}

// MARK: - History Section

struct HistorySection: View {
    @ObservedObject var powerMonitor: PowerMonitorService

    var body: some View {
        NativeSectionView(id: "statistics", title: "Statistics") {
            VStack(spacing: 8) {
                PowerGraph(readings: powerMonitor.energyHistory)
                    .frame(height: 72)

                Divider()
                    .opacity(0.3)

                HStack(spacing: 0) {
                    StatColumn(
                        items: [
                            ("Now", Money.minor(powerMonitor.costPerHour, powerMonitor.currency) + "/hr", nil)
                        ]
                    )

                    Divider()
                        .opacity(0.3)
                        .frame(height: 36)

                    StatColumn(
                        items: [
                            ("Today", formatEnergy(powerMonitor.todayEnergyUsed), nil),
                            ("", Money.minor(powerMonitor.todayCost, powerMonitor.currency), nil)
                        ]
                    )

                    Divider()
                        .opacity(0.3)
                        .frame(height: 36)

                    StatColumn(
                        items: [
                            ("Lifetime", formatEnergy(powerMonitor.lifetimeEnergyUsed), nil),
                            ("", Money.minor(powerMonitor.lifetimeCost, powerMonitor.currency), nil)
                        ]
                    )
                }
            }
        }
    }

    private func formatEnergy(_ wh: Double) -> String { wh >= 1000 ? String(format: "%.1f kWh", wh / 1000) : String(format: "%.0f Wh", wh) }
}

struct StatColumn: View {
    let items: [(label: String, value: String, color: Color?)]

    var body: some View {
        VStack(alignment: .center, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if !item.label.isEmpty {
                    Text(item.label)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                Text(item.value)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(item.color ?? .primary)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct PowerGraph: View {
    let readings: [EnergyReading]

    /// Fixed Y axis, 0…150 W, values clamped to the top. The old axis rescaled
    /// to the visible window's own min/max every tick, so the same load looked
    /// identical at every scale — a fixed axis makes the line's height mean
    /// the same thing across time. 150 W covers the observed full range
    /// (idle ~12 W up to the 140 W adapter's ceiling). `nonisolated` because the Canvas
    /// draw closure reads it off the view's actor context (Swift 6 warning otherwise).
    nonisolated static let axisMaxW: Double = 150

    private var powerValues: [Double] { readings.map { min(max($0.power, 0), Self.axisMaxW) } }

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                guard readings.count > 1 else { return }

                let step = size.width / CGFloat(readings.count - 1)

                // A few points of headroom above the 150 W line so its label
                // can sit above the line like every other graduation. The curve
                // uses the same mapping, so the scale stays honest.
                let topPad: CGFloat = 7
                func yFor(_ watts: Double) -> CGFloat {
                    min(max(topPad + (size.height - topPad) * (1 - CGFloat(watts / Self.axisMaxW)), 0.5), size.height - 0.5)
                }

                var fillPath = Path()
                fillPath.move(to: CGPoint(x: 0, y: size.height))
                for (i, power) in powerValues.enumerated() {
                    let x = CGFloat(i) * step
                    fillPath.addLine(to: CGPoint(x: x, y: yFor(power)))
                }
                fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                fillPath.closeSubpath()

                var strokePath = Path()
                for (i, power) in powerValues.enumerated() {
                    let x = CGFloat(i) * step
                    let y = yFor(power)
                    if i == 0 { strokePath.move(to: CGPoint(x: x, y: y)) }
                    else { strokePath.addLine(to: CGPoint(x: x, y: y)) }
                }

                context.fill(
                    fillPath,
                    with: .linearGradient(
                        Gradient(colors: [Color.accentColor.opacity(0.15), Color.accentColor.opacity(0.02)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )

                context.stroke(
                    strokePath,
                    with: .color(.accentColor),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                )

                // Y-axis graduations every 50 W, including the 0 and 150 W
                // bounds: faint dashed rules with a tiny value, so the fixed
                // 0…150 W scale is readable at a glance.
                for v in stride(from: 0.0, through: Self.axisMaxW, by: 50.0) {
                    let y = yFor(v)
                    var rule = Path()
                    rule.move(to: CGPoint(x: 0, y: y))
                    rule.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(
                        rule,
                        with: .color(.primary.opacity(0.10)),
                        style: StrokeStyle(lineWidth: 0.5, dash: [2, 3])
                    )
                    let label = context.resolve(
                        Text("\(Int(v))")
                            .font(.system(size: 7, weight: .medium))
                            .foregroundColor(.secondary)
                    )
                    // Every label above its line; the top pad keeps "150" on
                    // canvas, and "0" sits just above the bottom edge.
                    context.draw(label, at: CGPoint(x: 9, y: y - 4), anchor: .center)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            // The axis is fixed, so the scale deserves a hint.
            Text("0–\(Int(Self.axisMaxW)) W")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.trailing, 2)
        }
    }
}

// MARK: - Footer

struct AppFooterView: View {
    @ObservedObject var powerMonitor: PowerMonitorService
    @Binding var route: PanelRoute
    @Environment(\.openWindow) private var openWindow
    @AppStorage(WattSettings.pinnedPanel) private var pinnedPanel = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: { NSApplication.shared.terminate(nil) }) {
                Image(systemName: "power")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20, height: 20)
            }
            .glassControl()

            Button(action: togglePin) {
                Image(systemName: pinnedPanel ? "pin.fill" : "pin")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20, height: 20)
            }
            .glassControl()
            .help(pinnedPanel ? "Unpin panel" : "Pin panel to a floating window")

            Spacer()

            Link(destination: URL(string: "https://github.com/zimengxiong/watt")!) {
                GitHubIcon()
                    .frame(width: 15, height: 15)
                    .frame(width: 20, height: 20)
            }
            .glassControl()

            Button(action: { route = .about }) {
                Image(systemName: "info.circle")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20, height: 20)
            }
            .glassControl()

            Button(action: { route = .settings }) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20, height: 20)
            }
            .glassControl()
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func togglePin() {
        if pinnedPanel {
            pinnedPanel = false
            WattWindows.closePanel()
        } else {
            pinnedPanel = true
            WattWindows.focusPanel(openWindow)
        }
    }
}

struct FooterButtonStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(isHovered ? Color.primary.opacity(0.06) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .onHover { isHovered = $0 }
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}

// MARK: - Settings View

struct SettingsView: View {
    @ObservedObject var powerMonitor: PowerMonitorService
    @ObservedObject var daemon = PowerMetricsDaemon.shared
    var onBack: () -> Void
    @State private var zipCodeInput: String = ""
    @State private var showResetConfirmation: Bool = false
    @State private var showUninstallConfirmation: Bool = false
    @State private var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            InlinePanelHeader(title: "Settings", onBack: onBack)

            VStack(alignment: .leading, spacing: 18) {
                TariffSettingsSection(powerMonitor: powerMonitor)

                SettingsSection(title: "Auto-detect Rate") {
                    HStack(spacing: 8) {
                        TextField("ZIP Code", text: $zipCodeInput)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)

                        Button("Lookup") {
                            powerMonitor.setZipCode(zipCodeInput)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()
                    }

                    Toggle(isOn: Binding(
                        get: { powerMonitor.autoFindElectricityCost },
                        set: { powerMonitor.setAutoFindCost($0) }
                    )) {
                        Text("Auto-detect by IP location")
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }

                SettingsSection(title: "Startup") {
                    Toggle(isOn: $launchAtLogin) {
                        Text("Launch at login")
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .onChange(of: launchAtLogin) { newValue in
                        do {
                            if newValue {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            launchAtLogin = !newValue
                        }
                    }
                }

                SettingsSection(title: "Data") {
                    if showResetConfirmation {
                        HStack(spacing: 8) {
                            Text("Reset all statistics?")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel") {
                                showResetConfirmation = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Reset") {
                                powerMonitor.resetAllStatistics()
                                showResetConfirmation = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(.red)
                        }
                    } else {
                        Button("Reset All Statistics") {
                            showResetConfirmation = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if daemon.isInstalled {
                    SettingsSection(title: "Metrics Service") {
                        if showUninstallConfirmation {
                            HStack(spacing: 8) {
                                Text("Remove service?")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Cancel") {
                                    showUninstallConfirmation = false
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("Remove") {
                                    daemon.uninstall()
                                    showUninstallConfirmation = false
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .tint(.red)
                            }
                        } else {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .font(.system(size: 10))
                                Text("Installed")
                                    .foregroundStyle(.secondary)

                                Spacer()

                                Button("Uninstall") {
                                    showUninstallConfirmation = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .font(.system(size: 11))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 16)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear {
            zipCodeInput = powerMonitor.zipCode
        }
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .font(.system(size: 12))
        }
    }
}

// MARK: - Preview

#Preview {
    ContentView(powerMonitor: PowerMonitorService(), systemMetrics: SystemMetricsService())
}