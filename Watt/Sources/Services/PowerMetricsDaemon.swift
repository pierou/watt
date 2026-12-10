import Foundation

/// Main-actor by construction (audit F06/F26). The old code created its timers on whatever
/// thread happened to call `startReading`/`setAppVisible` — a background caller got a timer
/// on a runloop that never runs, i.e. a silent stall. Every timer here is scheduled from
/// main, and the privileged install/uninstall work runs off-main but only touches captured
/// constants, hopping back to the actor for every piece of state.
@MainActor
class PowerMetricsDaemon: ObservableObject {
    static let shared = PowerMetricsDaemon()

    private let daemonLabel = "com.watt.powermetrics"
    private let daemonPlistPath = "/Library/LaunchDaemons/com.watt.powermetrics.plist"
    /// The metrics feed lives in a root-owned directory, not /tmp (audit N04/F14): the old
    /// /tmp path let any local user pre-establish the inode a root process writes into, and
    /// left the machine's power telemetry world-readable. /Library/Caches/watt is created
    /// root:wheel 755 by the installer; the wrapper installs the feed 640 root:admin.
    private let feedDir = "/Library/Caches/watt"
    private let metricsFilePath = "/Library/Caches/watt/powermetrics.plist"
    /// Legacy feed path, still removed on uninstall so old installs clean up after themselves.
    private let legacyMetricsFilePath = "/tmp/watt_powermetrics.plist"
    /// The cycle wrapper's installed location; when present, the daemon runs it instead of
    /// plain powermetrics so the feed stays bounded (~35 MB per 15-min cycle). Measured
    /// 2026-12-01: a plain daemon grew the feed ~2.7 GB/day and truncation could not bound it.
    private let cycleWrapperPath = "/usr/local/sbin/powermetrics-cycle.sh"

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
    private let sampleIntervalMs: Double = 1000
    private var lastFileModDate: Date?
    private var isAppVisible: Bool = false

    init() {
        checkInstallation()
    }

    // No deinit cleanup: the deinit of a main-actor class is nonisolated under Swift 6 and
    // may not touch the timer. It does not need to — the timer fires into a `[weak self]`
    // hop, so a deallocated daemon simply stops updating.

    func checkInstallation() {
        isInstalled = FileManager.default.fileExists(atPath: daemonPlistPath)
        if isInstalled { startReading() }
    }

    func install() {
        // Everything the background work needs is captured as a constant first: the
        // privileged step must not read actor state from another thread (F06/Swift 6).
        let label = daemonLabel
        let plistPath = daemonPlistPath
        let feedDirPath = feedDir
        let feedPath = metricsFilePath
        let wrapperPath = cycleWrapperPath
        let intervalMs = Int(sampleIntervalMs)
        let useCycleWrapper = FileManager.default.fileExists(atPath: wrapperPath)

        DispatchQueue.global(qos: .userInitiated).async {
            // Prefer the cycle wrapper when it is installed: a plain powermetrics daemon
            // re-opens the unbounded-feed bug (see cycleWrapperPath). The wrapper installs
            // via scripts/install-cycle-paste.sh (one sudo run by the user); without it this
            // falls back to the plain daemon, as before.
            let programArgs: [String]
            if useCycleWrapper {
                programArgs = ["/bin/bash", wrapperPath, "900"]
            } else {
                programArgs = ["/usr/bin/powermetrics", "--samplers", "cpu_power,gpu_power,ane_power",
                               "-f", "plist", "-i", "\(intervalMs)", "-o", feedPath]
            }
            let argsXML = programArgs.map { "        <string>\($0)</string>" }.joined(separator: "\n")

            let daemonPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>\(label)</string>
        <key>ProgramArguments</key>
        <array>
    \(argsXML)
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <true/>
    </dict>
    </plist>
    """.trimmingCharacters(in: .whitespaces)

            // F14: no /tmp staging. The old flow wrote the plist from user space to
            // /tmp/watt-install-plist.plist and had root `cp` it — a user-writable file was
            // the direct input to a persistent root daemon, racable by any local process.
            // Root now writes the plist itself, via a quoted heredoc: the content above is
            // fixed (label, paths, powermetrics args) and no user-writable intermediate
            // exists at any point.
            let installCmd = """
    mkdir -p '\(feedDirPath)' && chown root:wheel '\(feedDirPath)' && chmod 755 '\(feedDirPath)' && \
    cat > '\(plistPath)' <<'WATT_PLIST'
    \(daemonPlist)
    WATT_PLIST
    chmod 644 '\(plistPath)' && chown root:wheel '\(plistPath)' && \
    launchctl bootout system '\(plistPath)' 2>/dev/null; \
    launchctl bootstrap system '\(plistPath)'
    """.trimmingCharacters(in: .whitespaces)

            let promptText = """
    Watt needs administrator privileges to install a system service for accurate hardware monitoring.

    What this does:
    • Runs Apple's 'powermetrics' tool to read CPU, GPU, and ANE usage
    • Provides real-time usage data updated every \(intervalMs)ms

    Files installed:
    • /Library/LaunchDaemons/com.watt.powermetrics.plist
    • /Library/Caches/watt/ (the metrics feed directory)

    This is a one-time setup that persists across reboots.
    """.trimmingCharacters(in: .whitespaces)

            let appleScript = """
    do shell script "\(installCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))" with administrator privileges with prompt "\(promptText.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n"))"
    """

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            var failed = false
            var errorMessage = "Installation failed"
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    failed = true
                    let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    if output.contains("User canceled") || output.contains("-128") {
                        errorMessage = "Setup cancelled"
                    }
                }
            } catch {
                failed = true
                errorMessage = error.localizedDescription
            }

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if failed {
                    self.lastError = errorMessage
                    self.isInstalled = false
                } else {
                    self.isInstalled = true
                    self.isRunning = true
                    self.lastError = nil
                    self.startReading()
                }
            }
        }
    }

    func uninstall() {
        let plistPath = daemonPlistPath
        let feedPath = metricsFilePath
        let legacyFeedPath = legacyMetricsFilePath
        let uninstallCmd = """
        launchctl bootout system '\(plistPath)' 2>/dev/null; \
        rm -f '\(plistPath)' '\(feedPath)' '\(legacyFeedPath)'
        """

        let uninstallPrompt = """
        Watt will remove the system monitoring service.

        Files to be removed:
        • /Library/LaunchDaemons/com.watt.powermetrics.plist

        CPU, GPU, and ANE metrics will no longer be available after removal.
        """
        let appleScript = """
        do shell script "\(uninstallCmd)" with administrator privileges with prompt "\(uninstallPrompt.replacingOccurrences(of: "\"", with: "\\\""))"
        """

        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]

            var errorMessage: String?
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                errorMessage = error.localizedDescription
            }

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let errorMessage = errorMessage {
                    self.lastError = errorMessage
                } else {
                    self.isInstalled = false
                    self.isRunning = false
                    self.stopReading()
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
            Task { @MainActor in self?.readMetricsFile() }
        }
        readTimer?.tolerance = tolerance
    }

    // The old tail-truncate machinery (truncateTimer / truncateIfLarge / truncateMetricsFile)
    // was deleted 2026-12-10 (audit N03): it could never succeed — the feed is root-owned and
    // a user-run Watt cannot open it for writing — and truncation could not bound the feed
    // anyway, because powermetrics writes at a fixed file offset (measured 2026-12-01: 4.65 GB
    // logical / 192 MB allocated, re-inflating). Bounding is the cycle wrapper's job
    // (scripts/powermetrics-cycle.sh), which restarts powermetrics so the offset resets.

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

        gpuUsage = min(max(gpu, 0), 100)
        aneUsage = min(max(anePwr > 0 ? (anePwr / 8.0) * 100.0 : 0, 0), 100)
        (anePower, cpuPower, gpuPower, packagePower) = (max(anePwr, 0), max(cpuPwr, 0), max(gpuPwr, 0), max(pkgPwr, 0))
    }
}