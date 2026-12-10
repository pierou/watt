import Foundation
import IOKit
import Darwin
import Combine

/// Main-actor by construction (audit F06/F26): all timers are scheduled from main (they
/// always were in practice — init and setAppVisible come from the UI), and the state they
/// mutate now lives on this actor instead of being hopped to main by hand per call.
@MainActor
class SystemMetricsService: ObservableObject {
    @Published var metrics: SystemMetrics = SystemMetrics()
    @Published var isReady: Bool = false

    private var cancellables = Set<AnyCancellable>()
    private var memoryTimer: Timer?
    private var cpuTimer: Timer?
    private var isAppVisible: Bool = false

    // CPU usage is measured from kernel tick deltas (host_processor_info), not from
    // powermetrics' idle_ratio. See sampleCpuUsage() below.
    private var lastCpuTicks: [UInt64]?
    private var cpuIsEfficiency: [Int: Bool] = [:]

    private let hostPort: mach_port_t = mach_host_self()

    let powerMetricsDaemon = PowerMetricsDaemon.shared

    init() {
        readChipInfo()
        readMemoryInfo()
        setupPowerMetricsBinding()
        startMemoryMonitoring()
        startCpuMonitoring()
        powerMetricsDaemon.isInstalled ? powerMetricsDaemon.startReading() : powerMetricsDaemon.install()
    }

    // No deinit cleanup: the deinit of a main-actor class is nonisolated under Swift 6 and
    // may not touch the timers (non-Sendable from there). It does not need to — both fire
    // into `[weak self]` hops, so a deallocated service simply stops updating anything.

    private func setupPowerMetricsBinding() {
        powerMetricsDaemon.$isInstalled.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] installed in
                Task { @MainActor in self?.isReady = installed }
            }.store(in: &cancellables)

        // GPU/ANE usage still come from the powermetrics feed. CPU usage is measured from
        // kernel tick deltas in sampleCpuUsage() — see the CPU section below.
        powerMetricsDaemon.$gpuUsage
            .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] g in
                Task { @MainActor in self?.metrics.gpu.usage = g }
            }.store(in: &cancellables)

        powerMetricsDaemon.$aneUsage
            .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] a in
                Task { @MainActor in self?.metrics.ane.usage = a }
            }.store(in: &cancellables)

        Publishers.CombineLatest4(powerMetricsDaemon.$cpuPower, powerMetricsDaemon.$gpuPower,
                                   powerMetricsDaemon.$anePower, powerMetricsDaemon.$packagePower)
            .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] cpu, gpu, ane, pkg in
                Task { @MainActor in
                    guard let self = self else { return }
                    self.metrics.cpuPower = cpu; self.metrics.gpuPower = gpu
                    self.metrics.anePower = ane; self.metrics.packagePower = pkg
                }
            }.store(in: &cancellables)
    }

    private func readChipInfo() {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        let chipName = String(cString: buffer).contains("Apple") ? String(cString: buffer).trimmingCharacters(in: .whitespaces) : "Apple Silicon"

        var (eCores, pCores) = (0, 0)
        var perfLevelCount: Int32 = 0, perfLevelSize = MemoryLayout<Int32>.size
        if sysctlbyname("hw.nperflevels", &perfLevelCount, &perfLevelSize, nil, 0) == 0 && perfLevelCount > 0 {
            for level in 0..<perfLevelCount {
                var coreCount: Int32 = 0, coreSize = MemoryLayout<Int32>.size
                if sysctlbyname("hw.perflevel\(level).logicalcpu", &coreCount, &coreSize, nil, 0) == 0 {
                    if level == 0 { pCores = Int(coreCount) } else { eCores = Int(coreCount) }
                }
            }
        }

        if eCores == 0 && pCores == 0 {
            var totalCores: Int32 = 0, totalSize = MemoryLayout<Int32>.size
            sysctlbyname("hw.ncpu", &totalCores, &totalSize, nil, 0)
            pCores = Int(totalCores)
        }

        let gpuCores = getGPUCoreCount()
        // Direct assignment: init runs on main, and the class is main-isolated (F06).
        metrics.chip = ChipInfo(name: chipName, eCoreCount: eCores, pCoreCount: pCores, gpuCoreCount: gpuCores)
        (metrics.eCPU.coreCount, metrics.pCPU.coreCount, metrics.gpu.coreCount) = (eCores, pCores, gpuCores)
    }

    private func getGPUCoreCount() -> Int {
        let matching = IOServiceMatching("AGXAccelerator")
        var iterator: io_iterator_t = 0

        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == kIOReturnSuccess else {
            return 0
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }

            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == kIOReturnSuccess,
               let dict = props?.takeRetainedValue() as? [String: Any] {
                if let gpuCores = dict["gpu-core-count"] as? Int {
                    return gpuCores
                }
            }
        }
        return 0
    }

    func setAppVisible(_ visible: Bool) {
        isAppVisible = visible
        powerMetricsDaemon.setAppVisible(visible)
        restartMemoryTimer()
        restartCpuTimer()
    }

    private func startMemoryMonitoring() { restartMemoryTimer() }

    // MARK: - CPU usage (kernel tick deltas — matches Activity Monitor / top)

    private func startCpuMonitoring() {
        cpuIsEfficiency = buildCpuTypeMap()
        lastCpuTicks = readCpuTicks()
        restartCpuTimer()
    }

    private func restartCpuTimer() {
        cpuTimer?.invalidate()
        let (interval, tolerance) = isAppVisible ? (1.0, 0.1) : (2.0, 0.5)
        cpuTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleCpuUsage() }
        }
        cpuTimer?.tolerance = tolerance
    }

    /// logical CPU index -> isEfficiency, from IORegistry `cluster-type` ("E"/"P").
    /// Machine-independent: correct for any Apple Silicon core configuration.
    private func buildCpuTypeMap() -> [Int: Bool] {
        var result = [Int: Bool]()
        let matching = IOServiceMatching("IOPlatformDevice")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return result }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let cpuID = dict["logical-cpu-id"] as? Int else { continue }
            if let type = dict["cluster-type"] as? Data, let firstByte = type.first {
                result[cpuID] = (firstByte == 0x45) // 0x45 = 'E'
            }
        }
        return result
    }

    /// Per-CPU [user, system, idle, nice] tick snapshot via host_processor_info.
    private func readCpuTicks() -> [UInt64]? {
        var cpuCount: natural_t = 0
        var array: processor_info_array_t? = nil
        var count: mach_msg_type_number_t = 0
        let result = host_processor_info(hostPort, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &array, &count)
        guard result == KERN_SUCCESS, let info = array else { return nil }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(UInt(bitPattern: OpaquePointer(info))),
                          vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride))
        }
        let buffer = UnsafeMutableBufferPointer(start: info, count: Int(count))
        var ticks = [UInt64]()
        ticks.reserveCapacity(Int(cpuCount) * 4)
        for cpu in 0..<Int(cpuCount) {
            ticks.append(contentsOf: [UInt64(buffer[cpu*4]), UInt64(buffer[cpu*4+1]),
                                      UInt64(buffer[cpu*4+2]), UInt64(buffer[cpu*4+3])])
        }
        return ticks
    }

    private func sampleCpuUsage() {
        guard let current = readCpuTicks(), let previous = lastCpuTicks else { return }
        lastCpuTicks = current
        let cpuCount = current.count / 4
        guard cpuCount > 0 else { return }

        var eSum = 0.0, eCount = 0, pSum = 0.0, pCount = 0
        var allSum = 0.0, allCount = 0
        for cpu in 0..<cpuCount {
            let user = Double(current[cpu*4]   &- previous[cpu*4])
            let sys  = Double(current[cpu*4+1] &- previous[cpu*4+1])
            let idle = Double(current[cpu*4+2] &- previous[cpu*4+2])
            let nice = Double(current[cpu*4+3] &- previous[cpu*4+3])
            let total = user + sys + idle + nice
            guard total > 0 else { continue }
            let busy = (user + sys + nice) / total * 100
            allSum += busy; allCount += 1
            if cpuIsEfficiency[cpu] == true { eSum += busy; eCount += 1 }
            else if cpuIsEfficiency[cpu] == false { pSum += busy; pCount += 1 }
        }

        let overall = allCount > 0 ? allSum / Double(allCount) : 0
        // If the core-type map is unavailable, show overall usage rather than blank tiles.
        let eUsage = eCount > 0 ? eSum / Double(eCount) : overall
        let pUsage = pCount > 0 ? pSum / Double(pCount) : overall
        metrics.eCPU.usage = min(max(eUsage, 0), 100)
        metrics.pCPU.usage = min(max(pUsage, 0), 100)
        objectWillChange.send()
    }

    private func restartMemoryTimer() {
        memoryTimer?.invalidate()
        let (interval, tolerance) = isAppVisible ? (2.0, 0.5) : (5.0, 1.0)
        memoryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readMemoryInfo() }
        }
        memoryTimer?.tolerance = tolerance
    }

    private func readMemoryInfo() {
        var memMetrics = MemoryMetrics()

        var totalMem: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &totalMem, &size, nil, 0)
        memMetrics.total = totalMem

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)

        let result = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }

        if result == KERN_SUCCESS {
            // host_page_size, not the exported `vm_kernel_page_size` variable: the latter is
            // shared mutable state from Swift 6's point of view and refuses to be read here.
            var rawPageSize: vm_size_t = 0
            if host_page_size(hostPort, &rawPageSize) == KERN_SUCCESS {
                let pageSize = UInt64(rawPageSize)

                let free = UInt64(vmStats.free_count) * pageSize
                let inactive = UInt64(vmStats.inactive_count) * pageSize
                let available = free + inactive

                memMetrics.used = totalMem - available

                memMetrics.pressure = Double(memMetrics.used) / Double(totalMem) * 100
            }
        }

        var swapUsage = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swapUsage, &swapSize, nil, 0) == 0 {
            memMetrics.swapUsed = swapUsage.xsu_used
            memMetrics.swapTotal = swapUsage.xsu_total
        }

        metrics.memory = memMetrics
        objectWillChange.send()
    }
}
