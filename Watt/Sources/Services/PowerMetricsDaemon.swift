import Foundation

class PowerMetricsDaemon: ObservableObject {
    static let shared = PowerMetricsDaemon()

    private let daemonLabel = "com.watt.powermetrics"
    private let daemonPlistPath = "/Library/LaunchDaemons/com.watt.powermetrics.plist"
    private let metricsFilePath = "/tmp/watt_powermetrics.plist"

    @Published var isInstalled: Bool = false
    @Published var isRunning: Bool = false
    @Published var lastError: String?

    @Published var gpuUsage: Double = 0
    @Published var aneUsage: Double = 0
    @Published var anePower: Double = 0
    @Published var cpuPower: Double = 0
    @Published var gpuPower: Double = 0
    @Published var packagePower: Double = 0

    private var readTimer: Timer?
    private var truncateTimer: Timer?
    private let sampleIntervalMs: Double = 1000
    private var lastFileModDate: Date?
    private var lastTruncateTime: Date = Date()
    private let truncateIntervalSeconds: TimeInterval = 300
    private var isAppVisible: Bool = false

    init() {
        checkInstallation()
        startTruncationTimer()
    }

    deinit {
        truncateTimer?.invalidate()
        stopReading()
    }

    func checkInstallation() {
        isInstalled = FileManager.default.fileExists(atPath: daemonPlistPath)
        if isInstalled { startReading() }
    }

    func install() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let daemonPlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>\(self.daemonLabel)</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/powermetrics</string>
        <string>--samplers</string>
        <string>cpu_power,gpu_power,ane_power</string>
        <string>-f</string>
        <string>plist</string>
        <string>-i</string>
        <string>\(Int(self.sampleIntervalMs))</string>
        <string>-o</string>
        <string>\(self.metricsFilePath)</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
"""

            let tempPlist = "/tmp/watt-install-plist.plist"

            do {
                try daemonPlist.write(toFile: tempPlist, atomically: true, encoding: .utf8)
            } catch {
                DispatchQueue.main.async {
                    self.lastError = "Failed to create temp file: \(error.localizedDescription)"
                }
                return
            }

            let installCmd = """
cp '\(tempPlist)' '\(self.daemonPlistPath)' && \
chmod 644 '\(self.daemonPlistPath)' && \
chown root:wheel '\(self.daemonPlistPath)' && \
launchctl bootout system '\(self.daemonPlistPath)' 2>/dev/null; \
launchctl bootstrap system '\(self.daemonPlistPath)' && \
rm -f '\(tempPlist)'
"""

            let promptText = """
Watt needs administrator privileges to install a system service for accurate hardware monitoring.

What this does:
• Runs Apple's 'powermetrics' tool to read CPU, GPU, and ANE usage
• Provides real-time usage data updated every \(Int(self.sampleIntervalMs))ms

Files installed:
• /Library/LaunchDaemons/com.watt.powermetrics.plist

This is a one-time setup that persists across reboots.
"""
            let appleScript = """
do shell script "\(installCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))" with administrator privileges with prompt "\(promptText.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n"))"
"""

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            do {
                try process.run()
                process.waitUntilExit()

                DispatchQueue.main.async {
                    if process.terminationStatus == 0 {
                        self.isInstalled = true
                        self.isRunning = true
                        self.lastError = nil
                        self.startReading()
                    } else {
                        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                        if output.contains("User canceled") || output.contains("-128") {
                            self.lastError = "Setup cancelled"
                        } else {
                            self.lastError = "Installation failed"
                        }
                        self.isInstalled = false
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.lastError = error.localizedDescription
                    self.isInstalled = false
                }
            }
        }
    }

    func uninstall() {
        let uninstallCmd = """
launchctl bootout system '\(daemonPlistPath)' 2>/dev/null; \
rm -f '\(daemonPlistPath)' '\(metricsFilePath)'
"""

        let uninstallPrompt = """
Watt will remove the system monitoring service.

Files to be removed:
• /Library/LaunchDaemons/com.watt.powermetrics.plist

CPU, GPU, and ANE metrics will no longer be available after removal.
"""
        let appleScript = """
do shell script "\(uninstallCmd)" with administrator privileges with prompt "\(uninstallPrompt.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n"))"
"""

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]

            do {
                try process.run()
                process.waitUntilExit()

                DispatchQueue.main.async {
                    self?.isInstalled = false
                    self?.isRunning = false
                    self?.stopReading()
                }
            } catch {
                DispatchQueue.main.async {
                    self?.lastError = error.localizedDescription
                }
            }
        }
    }

    func startReading() {
        stopReading()
        readMetricsFile()
        restartTimerWithCurrentInterval()
    }

    func stopReading() {
        readTimer?.invalidate()
        readTimer = nil
        truncateTimer?.invalidate()
        truncateTimer = nil
    }

    func setAppVisible(_ visible: Bool) {
        isAppVisible = visible
        restartTimerWithCurrentInterval()
    }

    private func restartTimerWithCurrentInterval() {
        readTimer?.invalidate()

        let interval: TimeInterval = isAppVisible ? 1.0 : 2.0
        let tolerance: TimeInterval = isAppVisible ? 0.1 : 0.5

        readTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.readMetricsFile()
        }
        readTimer?.tolerance = tolerance
    }

    // Best-effort tail truncate every truncateIntervalSeconds, independent of app visibility.
    // REALITY CHECK (2026-12-08): this CANNOT bound the feed. The file is root:wheel mode 644,
    // so a user-run Watt can never open it for writing; and powermetrics writes at a fixed file
    // offset, so truncation only leaves a sparse file that re-inflates — only restarting the
    // process resets the offset (measured 2026-12-01: 4.65 GB logical / 192 MB allocated).
    // The durable fix is the root cycling wrapper: scripts/powermetrics-cycle.sh installed via
    // scripts/install-cycle-paste.sh (one sudo run by the user). Kept here as harmless
    // best-effort; do not rely on it for bounding.
    private func startTruncationTimer() {
        truncateTimer = Timer.scheduledTimer(withTimeInterval: truncateIntervalSeconds, repeats: true) { [weak self] _ in
            self?.truncateIfLarge()
        }
    }

    private func truncateIfLarge() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: metricsFilePath) else { return }

        do {
            let attrs = try fm.attributesOfItem(atPath: metricsFilePath)
            let fileSize = attrs[.size] as? UInt64 ?? 0
            if fileSize > 1_000_000 && Date().timeIntervalSince(lastTruncateTime) > truncateIntervalSeconds {
                truncateMetricsFile()
                lastTruncateTime = Date()
            }
        } catch {
            // Ignore — likely a permissions or path issue.
        }
    }

    private func readMetricsFile() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: metricsFilePath) else { return }

        if let modDate = (try? fm.attributesOfItem(atPath: metricsFilePath))?[.modificationDate] as? Date {
            if let lastMod = lastFileModDate, modDate <= lastMod { return }
            lastFileModDate = modDate
        }

        // CRITICAL FIX: Only read the TAIL of the file (last 64KB) instead of the entire file.
        // The powermetrics file grows unbounded and can reach several GB,
        // causing massive memory usage if we read it entirely.
        guard let handle = FileHandle(forReadingAtPath: metricsFilePath) else { return }
        defer { try? handle.close() }

        let tailSize: UInt64 = 65536  // 64KB is plenty for a single plist sample (~8-15KB)
        let fileSize = handle.seekToEndOfFile()

        let readStart: UInt64
        if fileSize > tailSize {
            readStart = fileSize - tailSize
            handle.seek(toFileOffset: readStart)
        } else {
            handle.seek(toFileOffset: 0)
        }

        let data = handle.readDataToEndOfFile()
        guard !data.isEmpty else { return }

        let plistData: Data
        if let nullIdx = data.lastIndex(of: 0), nullIdx < data.count - 100 {
            plistData = Data(data.suffix(from: data.index(after: nullIdx)))
        } else {
            plistData = data
        }

        guard plistData.count > 100,
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else { return }
        parseMetrics(plist)
    }

    private func truncateMetricsFile() {
        guard let handle = FileHandle(forUpdatingAtPath: metricsFilePath) else { return }
        defer { try? handle.close() }
        let fileSize = handle.seekToEndOfFile()
        guard fileSize > 100_000 else { return }

        // Scan back up to 1 MB for the last NUL separator. Samples are ~38 KB each and the NUL
        // sits at the END of each document, so a 32 KB tail window frequently contains no NUL at
        // all and the truncate silently skips (measured 2026-12-08: tail 32 KB = 0 NULs while the
        // feed sat at 262 MB and grew ~137 MB/h).
        let scanSize = min(fileSize, 1_048_576)
        handle.seek(toFileOffset: fileSize - scanSize)
        let lastData = handle.readDataToEndOfFile()
        guard let nullIdx = lastData.firstIndex(of: 0) else { return }
        let cleanData = Data(lastData.suffix(from: lastData.index(after: nullIdx)))
        guard !cleanData.isEmpty else { return }

        handle.seek(toFileOffset: 0)
        handle.write(cleanData)
        handle.truncateFile(atOffset: UInt64(cleanData.count))
    }

    private func parseMetrics(_ plist: [String: Any]) {
        // CPU usage is deliberately NOT taken from powermetrics here. Its cluster `idle_ratio`
        // is a hardware idle-state / frequency-residency statistic that over-reports busy: on this
        // machine the E-cluster reads ~77-100% even when the E cores are >90% idle per the kernel's
        // own tick counters. CPU usage is measured from tick deltas in
        // SystemMetricsService.sampleCpuUsage() instead. This sampler keeps the power readouts,
        // where powermetrics is the right source.
        var (gpu, cpuPwr, gpuPwr, anePwr, pkgPwr) = (0.0, 0.0, 0.0, 0.0, 0.0)

        if let proc = plist["processor"] as? [String: Any] {
            if let e = proc["cpu_energy"] as? Double { cpuPwr = e / sampleIntervalMs }
            pkgPwr = ((proc["combined_power"] ?? proc["package_energy"]) as? Double ?? 0) / sampleIntervalMs
            if let e = proc["ane_energy"] as? Double { anePwr = e / sampleIntervalMs }
        }

        if let g = plist["gpu"] as? [String: Any] {
            // GPU `idle_ratio` is VERIFIED HONEST here (2026-12-08) — do not "fix" it like the CPU
            // one above. Unlike the E-cluster's residency stat, the GPU's idle_ratio tracks real
            // load: measured idle 0.80-0.94 @ 41-100 mW / ~470 MHz, Metal burn 0.000 @ 35-39 W /
            // 1398 MHz, decay 0.52 @ 14 W — and gpu_energy (independent) corroborates every point.
            // When this tile pins near 100% it is because the GPU genuinely is busy (on this machine:
            // oMLX serving 100k-token prompts, SSD prefetch/cache rebuilds between turns, Spotlight).
            // The IORegistry "Renderer/Device Utilization %" fields are NOT a better source: they read
            // 0 at 33 W and 100 at 0.3 W (stale/aliased snapshots) — checked same day.
            if let idle = g["idle_ratio"] as? Double { gpu = (1.0 - idle) * 100.0 }
            if let e = g["gpu_energy"] as? Double { gpuPwr = e / sampleIntervalMs }
        }

        DispatchQueue.main.async {
            self.gpuUsage = min(max(gpu, 0), 100)
            self.aneUsage = min(max(anePwr > 0 ? (anePwr / 8.0) * 100.0 : 0, 0), 100)
            (self.anePower, self.cpuPower, self.gpuPower, self.packagePower) = (max(anePwr, 0), max(cpuPwr, 0), max(gpuPwr, 0), max(pkgPwr, 0))
        }
    }
}
