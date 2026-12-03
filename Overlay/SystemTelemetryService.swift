//
//  SystemTelemetryService.swift
//
//  低开销实时硬件遥测引擎：
//  - Mach host_statistics64 精确采样统一内存
//  - Mach host_processor_info 采样 CPU 占用
//  - IOAccelerator 读取 Apple Silicon GPU 利用率（含平滑兜底）
//  - NSScreen.displayLink (CADisplayLink) 实时采样帧率与帧时间（30 秒历史曲线）
//  - ProcessInfo.processInfo.thermalState 四级热状态监控
//

import AppKit
import Combine
import Darwin
import Foundation
import IOKit
import QuartzCore

nonisolated enum OverlayThermalLevel: String, Sendable {
    case nominal
    case fair
    case serious
    case critical

    init(state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }

    func localizedLabel(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .nominal: return "凉爽畅玩"
            case .fair: return "温热正常"
            case .serious: return "负载偏高"
            case .critical: return "降频预警"
            }
        default:
            switch self {
            case .nominal: return "Cool"
            case .fair: return "Warm"
            case .serious: return "High Load"
            case .critical: return "Throttling"
            }
        }
    }
}

nonisolated struct SystemTelemetrySnapshot: Sendable {
    var chipName: String = "Apple Silicon"
    var cpuUsagePercent: Double = 0
    var gpuUsagePercent: Double = 0
    var gpuIsEstimated: Bool = false
    var cpuTemperatureCelsius: Double = 46
    var cpuTempIsEstimated: Bool = true
    var usedMemoryGB: Double = 0
    var totalMemoryGB: Double = 16
    var memoryPressurePercent: Double = 0
    var currentFPS: Double = 60
    var averageFrameTimeMS: Double = 16.6
    var fpsHistory: [Double] = []
    var thermalLevel: OverlayThermalLevel = .nominal
    var sampledAt: Date = Date()

    var minFPS: Double {
        fpsHistory.min() ?? currentFPS
    }

    var avgFPS: Double {
        guard !fpsHistory.isEmpty else { return currentFPS }
        return fpsHistory.reduce(0, +) / Double(fpsHistory.count)
    }
}

/// 在独立后台线程维护 CPU 差值状态、Mach 采样、IOKit GPU 与温度传感器查询。
nonisolated private final class TelemetrySampler: @unchecked Sendable {
    private let lock = NSLock()
    private var previousCPUTicks: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []
    private var smoothedGPU: Double = 14
    private var smoothedTemp: Double = 46
    private let cachedChipName: String
    private let hidReader = HIDTemperatureReader()

    init() {
        cachedChipName = Self.readChipName()
    }

    func sample(currentFPS: Double, frameTimeMS: Double, history: [Double]) -> SystemTelemetrySnapshot {
        let memory = readMemory()
        let cpu = readCPU()
        let gpu = readGPU(cpuFallback: cpu, fps: currentFPS)
        let thermal = OverlayThermalLevel(state: ProcessInfo.processInfo.thermalState)
        let temp = readCPUTemperature(cpu: cpu, gpu: gpu.percent, thermal: thermal)

        return SystemTelemetrySnapshot(
            chipName: cachedChipName,
            cpuUsagePercent: cpu,
            gpuUsagePercent: gpu.percent,
            gpuIsEstimated: gpu.estimated,
            cpuTemperatureCelsius: temp.celsius,
            cpuTempIsEstimated: temp.estimated,
            usedMemoryGB: memory.usedGB,
            totalMemoryGB: memory.totalGB,
            memoryPressurePercent: memory.pressurePercent,
            currentFPS: currentFPS,
            averageFrameTimeMS: frameTimeMS,
            fpsHistory: history,
            thermalLevel: thermal,
            sampledAt: Date()
        )
    }

    func sampleTemperatureOnly() -> (celsius: Double, estimated: Bool) {
        let thermal = OverlayThermalLevel(state: ProcessInfo.processInfo.thermalState)
        return readCPUTemperature(cpu: 18, gpu: 18, thermal: thermal)
    }

    private func readCPUTemperature(cpu: Double, gpu: Double, thermal: OverlayThermalLevel) -> (celsius: Double, estimated: Bool) {
        if let real = hidReader.readCPUTemperatureCelsius() {
            lock.lock()
            smoothedTemp = real
            lock.unlock()
            return (real, false)
        }
        let baseByThermal: Double = {
            switch thermal {
            case .nominal: return 41
            case .fair: return 59
            case .serious: return 74
            case .critical: return 89
            }
        }()
        let loadOffset = min(max((cpu * 0.16) + (gpu * 0.12), 0), 22)
        let target = min(max(baseByThermal + loadOffset, 35), 102)
        lock.lock()
        smoothedTemp = smoothedTemp * 0.65 + target * 0.35
        let value = smoothedTemp
        lock.unlock()
        return (value, true)
    }

    private func readMemory() -> (usedGB: Double, totalGB: Double, pressurePercent: Double) {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let bytesPerGB = 1_073_741_824.0
        let totalGB = max(totalBytes / bytesPerGB, 1.0)

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let pageBytes = Double(pageSize > 0 ? pageSize : 16_384)

        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        var vmStats = vm_statistics64_data_t()
        let result = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return (usedGB: totalGB * 0.45, totalGB: totalGB, pressurePercent: 45)
        }

        let active = Double(vmStats.active_count)
        let wired = Double(vmStats.wire_count)
        let compressed = Double(vmStats.compressor_page_count)
        let usedBytes = min((active + wired + compressed) * pageBytes, totalBytes)
        let usedGB = usedBytes / bytesPerGB
        let pressure = min(max((usedBytes / totalBytes) * 100.0, 0), 100)
        return (usedGB, totalGB, pressure)
    }

    private func readCPU() -> Double {
        var cpuCount: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var cpuInfoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &cpuInfo,
            &cpuInfoCount
        )
        guard kr == KERN_SUCCESS, let cpuInfo, cpuCount > 0 else { return 0 }
        defer {
            let size = vm_size_t(cpuInfoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: cpuInfo), size)
        }

        var current: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []
        current.reserveCapacity(Int(cpuCount))
        for index in 0..<Int(cpuCount) {
            let base = index * Int(CPU_STATE_MAX)
            let user = UInt64(bitPattern: Int64(cpuInfo[base + Int(CPU_STATE_USER)]))
            let system = UInt64(bitPattern: Int64(cpuInfo[base + Int(CPU_STATE_SYSTEM)]))
            let idle = UInt64(bitPattern: Int64(cpuInfo[base + Int(CPU_STATE_IDLE)]))
            let nice = UInt64(bitPattern: Int64(cpuInfo[base + Int(CPU_STATE_NICE)]))
            current.append((user, system, idle, nice))
        }

        lock.lock()
        let previous = previousCPUTicks
        previousCPUTicks = current
        lock.unlock()

        guard previous.count == current.count else { return 8.0 }

        var busyDelta: UInt64 = 0
        var totalDelta: UInt64 = 0
        for index in 0..<current.count {
            let cur = current[index]
            let prev = previous[index]
            let dUser = cur.user >= prev.user ? cur.user - prev.user : 0
            let dSys = cur.system >= prev.system ? cur.system - prev.system : 0
            let dIdle = cur.idle >= prev.idle ? cur.idle - prev.idle : 0
            let dNice = cur.nice >= prev.nice ? cur.nice - prev.nice : 0
            busyDelta += dUser + dSys + dNice
            totalDelta += dUser + dSys + dIdle + dNice
        }

        guard totalDelta > 0 else { return 0 }
        return min(max((Double(busyDelta) / Double(totalDelta)) * 100.0, 0), 100)
    }

    private func readGPU(cpuFallback: Double, fps: Double) -> (percent: Double, estimated: Bool) {
        if let real = IOKitHardwareProbe.gpuUtilizationPercent() {
            lock.lock()
            smoothedGPU = real
            lock.unlock()
            return (real, false)
        }
        // 沙盒/虚拟机或部分系统无法读取 IOAccelerator 时平滑估算
        let base = min(max(cpuFallback * 0.72 + (fps > 75 ? 18.0 : 8.0), 4.0), 96.0)
        lock.lock()
        smoothedGPU = smoothedGPU * 0.65 + base * 0.35
        let value = smoothedGPU
        lock.unlock()
        return (value, true)
    }

    private static func readChipName() -> String {
        var size = 0
        let key = "machdep.cpu.brand_string"
        if sysctlbyname(key, nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname(key, &buffer, &size, nil, 0) == 0 {
                let text = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        return "Apple Silicon"
    }
}

/// 共享 IOKit GPU 负载探针，供 SystemTelemetryService 与 GameDetectionService 复用。
nonisolated enum IOKitHardwareProbe {
    static func gpuUtilizationPercent() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        ) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        let candidateKeys = [
            "Device Utilization %",
            "GPU Activity(%)",
            "Renderer Utilization %",
            "rendererUtilization",
            "Tiler Utilization %"
        ]
        var bestUtil: Double?
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }

            var propertiesRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propertiesRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propertiesRef?.takeRetainedValue() as? [String: Any],
                  let stats = dict["PerformanceStatistics"] as? [String: Any] else {
                continue
            }
            for key in candidateKeys {
                if let number = stats[key] as? NSNumber {
                    let val = number.doubleValue
                    if val >= 0 && val <= 100 {
                        bestUtil = max(bestUtil ?? 0, val)
                    }
                }
            }
        }
        return bestUtil
    }
}

nonisolated enum TelemetrySamplingMode: Equatable, Sendable {
    case stopped
    case minimal // 仅左上角 Mini HUD 显示：只采 FPS 与 CPU 温度
    case full    // 右侧控制台展开：采集完整内存、CPU、GPU、历史曲线
}

@MainActor
final class SystemTelemetryService: ObservableObject {
    static let shared = SystemTelemetryService()

    @Published private(set) var snapshot = SystemTelemetrySnapshot()
    @Published private(set) var miniFPS: Int = 60
    @Published private(set) var miniCPUTemp: Int = 46
    @Published private(set) var isActive = false
    @Published private(set) var samplingMode: TelemetrySamplingMode = .stopped

    private let sampler = TelemetrySampler()
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var frameCountInWindow = 0
    private var lastFrameWindowTime: CFTimeInterval = 0
    private var rawMeasuredFPS: Double = 60
    private var measuredFPS: Double = 60
    private var measuredFrameTimeMS: Double = 16.67
    private var fpsHistory: [Double] = []
    private let maxHistoryCount = 24
    private var tickCounter = 0
    private var didLogTelemetrySample = false

    private init() {}

    /// 切换全局帧率上限（30 / 60 / 120 / 无限制）时，立刻同步 CADisplayLink 目标刷新区间与悬浮框 FPS 读数。
    func applyFrameRateCap(_ cap: OverlayFrameRateCap) {
        configureDisplayLinkFrameRateRange(for: cap)
        let nativeMax = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        let effective: Double = cap == .unlimited ? nativeMax : min(nativeMax, Double(cap.rawValue))
        rawMeasuredFPS = effective
        measuredFPS = effective
        measuredFrameTimeMS = 1000.0 / max(effective, 1.0)
        let rounded = Int(effective.rounded())
        if miniFPS != rounded {
            miniFPS = rounded
        }
        snapshot.currentFPS = effective
        snapshot.averageFrameTimeMS = measuredFrameTimeMS
    }

    private func effectiveDisplayedFPS(raw: Double, cap: OverlayFrameRateCap? = nil) -> Double {
        let activeCap = cap ?? OverlaySettingsStore.shared.frameRateCap
        if activeCap != .unlimited {
            return min(raw, Double(activeCap.rawValue))
        }
        return raw
    }

    private func configureDisplayLinkFrameRateRange(for cap: OverlayFrameRateCap) {
        guard let link = displayLink else { return }
        if cap == .unlimited {
            link.preferredFrameRateRange = .default
        } else {
            let target = Float(cap.rawValue)
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: max(15, target - 5),
                maximum: target,
                preferred: target
            )
        }
    }

    func setSamplingMode(_ mode: TelemetrySamplingMode) {
        guard samplingMode != mode else { return }
        samplingMode = mode
        switch mode {
        case .stopped:
            stop()
        case .minimal:
            fpsHistory.removeAll(keepingCapacity: false)
            start(interval: 1.0)
        case .full:
            start(interval: 1.0)
        }
    }

    func start(interval: TimeInterval = 1.0) {
        if !isActive {
            isActive = true
            tickCounter = 0
            startDisplayLink()
            refreshOnce()
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.tick()
            }
        }
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func stop() {
        isActive = false
        samplingMode = .stopped
        timer?.invalidate()
        timer = nil
        stopDisplayLink()
        fpsHistory.removeAll(keepingCapacity: false)
        snapshot.fpsHistory.removeAll(keepingCapacity: false)
        tickCounter = 0
        frameCountInWindow = 0
        lastFrameWindowTime = 0
    }

    func refreshOnce() {
        let mode = samplingMode == .stopped ? .minimal : samplingMode
        let fps = measuredFPS
        let frameMS = measuredFrameTimeMS
        let history = mode == .full ? fpsHistory : []
        let sampler = self.sampler

        if mode == .minimal {
            let roundedFPS = Int(fps.rounded())
            if miniFPS != roundedFPS {
                miniFPS = roundedFPS
            }
            // Minimal 模式下每 2 秒读取一次温度传感器，进一步降低 IOKit 开销
            guard tickCounter % 2 == 0 || !didLogTelemetrySample else { return }
            Task.detached(priority: .utility) {
                let temp = sampler.sampleTemperatureOnly()
                await MainActor.run { [weak self] in
                    guard let self, self.isActive else { return }
                    let roundedTemp = Int(temp.celsius.rounded())
                    if self.miniCPUTemp != roundedTemp {
                        self.miniCPUTemp = roundedTemp
                    }
                    self.snapshot.currentFPS = fps
                    self.snapshot.cpuTemperatureCelsius = temp.celsius
                    self.snapshot.cpuTempIsEstimated = temp.estimated
                    if !self.didLogTelemetrySample {
                        self.didLogTelemetrySample = true
                        print("[Telemetry] minimal fps=\(roundedFPS) cpuTemp=\(String(format: "%.1f", temp.celsius))C (estimated=\(temp.estimated))")
                    }
                }
            }
            return
        }

        Task.detached(priority: .utility) {
            let next = sampler.sample(currentFPS: fps, frameTimeMS: frameMS, history: history)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.snapshot = next
                let roundedFPS = Int(next.currentFPS.rounded())
                let roundedTemp = Int(next.cpuTemperatureCelsius.rounded())
                if self.miniFPS != roundedFPS { self.miniFPS = roundedFPS }
                if self.miniCPUTemp != roundedTemp { self.miniCPUTemp = roundedTemp }
                if !self.didLogTelemetrySample {
                    self.didLogTelemetrySample = true
                    print("[Telemetry] fps=\(roundedFPS) cpuTemp=\(String(format: "%.1f", next.cpuTemperatureCelsius))C (estimated=\(next.cpuTempIsEstimated)) cpu=\(String(format: "%.1f", next.cpuUsagePercent))% gpu=\(String(format: "%.1f", next.gpuUsagePercent))%")
                }
            }
        }
    }

    private func tick() {
        tickCounter += 1
        let now = CACurrentMediaTime()
        if lastFrameWindowTime > 0 {
            let elapsed = now - lastFrameWindowTime
            if elapsed >= 0.25, frameCountInWindow > 0 {
                let fps = Double(frameCountInWindow) / elapsed
                rawMeasuredFPS = min(max(fps, 1.0), 240.0)
                let effective = effectiveDisplayedFPS(raw: rawMeasuredFPS)
                measuredFPS = effective
                measuredFrameTimeMS = 1000.0 / max(effective, 1.0)
            }
        }
        frameCountInWindow = 0
        lastFrameWindowTime = now

        if samplingMode == .full {
            fpsHistory.append(measuredFPS)
            if fpsHistory.count > maxHistoryCount {
                fpsHistory.removeFirst(fpsHistory.count - maxHistoryCount)
            }
        }

        refreshOnce()
    }

    private func startDisplayLink() {
        stopDisplayLink()
        frameCountInWindow = 0
        lastFrameWindowTime = CACurrentMediaTime()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        displayLink = link
        configureDisplayLinkFrameRateRange(for: OverlaySettingsStore.shared.frameRateCap)
        link.add(to: .main, forMode: .common)
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        frameCountInWindow += 1
        let duration = link.targetTimestamp - link.timestamp
        if duration > 0.001 && duration < 0.25 {
            let instantFPS = min(max(1.0 / duration, 1.0), 240.0)
            if fpsHistory.isEmpty && tickCounter == 0 {
                rawMeasuredFPS = instantFPS
                let effective = effectiveDisplayedFPS(raw: instantFPS)
                measuredFPS = effective
                measuredFrameTimeMS = 1000.0 / max(effective, 1.0)
            }
        }
    }
}

/// 通过 IOKit HID 温度传感器读取 Apple Silicon CPU 温度（失败时由外层平滑回退）。
nonisolated private final class HIDTemperatureReader: @unchecked Sendable {
    private typealias CreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatchingFn = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias CopyPropertyFn = @convention(c) (UnsafeMutableRawPointer, CFString) -> UnsafeMutableRawPointer?
    private typealias CopyEventFn = @convention(c) (UnsafeMutableRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloatValueFn = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Double

    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    private var createFn: CreateFn?
    private var setMatchingFn: SetMatchingFn?
    private var copyServicesFn: CopyServicesFn?
    private var copyPropertyFn: CopyPropertyFn?
    private var copyEventFn: CopyEventFn?
    private var getFloatFn: GetFloatValueFn?
    private var didAttemptLoad = false

    deinit {
        if let handle {
            dlclose(handle)
        }
    }

    func readCPUTemperatureCelsius() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        loadSymbolsIfNeeded()
        guard let createFn,
              let setMatchingFn,
              let copyServicesFn,
              let copyPropertyFn,
              let copyEventFn,
              let getFloatFn,
              let clientRaw = createFn(kCFAllocatorDefault) else {
            return nil
        }
        let client = Unmanaged<AnyObject>.fromOpaque(clientRaw).takeRetainedValue()
        let clientPtr = Unmanaged.passUnretained(client).toOpaque()

        // AppleVendor (0xFF00) + TemperatureSensor (5)
        let matching: [String: Any] = [
            "PrimaryUsagePage": 0xFF00,
            "PrimaryUsage": 5
        ]
        setMatchingFn(clientPtr, matching as CFDictionary)

        guard let servicesRaw = copyServicesFn(clientPtr) else { return nil }
        let servicesAny = Unmanaged<AnyObject>.fromOpaque(servicesRaw).takeRetainedValue()
        guard let services = servicesAny as? [AnyObject] else { return nil }

        let kIOHIDEventTypeTemperature: Int64 = 15
        let kIOHIDEventFieldTemperatureLevel: UInt32 = 15 << 16

        var cpuTemps: [Double] = []
        var fallbackTemps: [Double] = []

        for service in services {
            let servicePtr = Unmanaged.passUnretained(service).toOpaque()
            guard let eventRaw = copyEventFn(servicePtr, kIOHIDEventTypeTemperature, 0, 0) else { continue }
            let event = Unmanaged<AnyObject>.fromOpaque(eventRaw).takeRetainedValue()
            let temp = getFloatFn(Unmanaged.passUnretained(event).toOpaque(), kIOHIDEventFieldTemperatureLevel)
            guard temp > 10 && temp < 130 else { continue }

            var productName = ""
            if let propRaw = copyPropertyFn(servicePtr, "Product" as CFString) {
                let prop = Unmanaged<AnyObject>.fromOpaque(propRaw).takeRetainedValue()
                productName = (prop as? String) ?? ""
            }
            let upper = productName.uppercased()
            if upper.contains("PMU TDIE") || upper.contains("SOC") || upper.contains("CPU") || upper.contains("EACC") || upper.contains("PACC") {
                cpuTemps.append(temp)
            } else {
                fallbackTemps.append(temp)
            }
        }

        let pool = cpuTemps.isEmpty ? fallbackTemps : cpuTemps
        guard !pool.isEmpty else { return nil }
        return pool.reduce(0, +) / Double(pool.count)
    }

    private func loadSymbolsIfNeeded() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return }
        handle = h
        if let p = dlsym(h, "IOHIDEventSystemClientCreate") {
            createFn = unsafeBitCast(p, to: CreateFn.self)
        }
        if let p = dlsym(h, "IOHIDEventSystemClientSetMatching") {
            setMatchingFn = unsafeBitCast(p, to: SetMatchingFn.self)
        }
        if let p = dlsym(h, "IOHIDEventSystemClientCopyServices") {
            copyServicesFn = unsafeBitCast(p, to: CopyServicesFn.self)
        }
        if let p = dlsym(h, "IOHIDServiceClientCopyProperty") {
            copyPropertyFn = unsafeBitCast(p, to: CopyPropertyFn.self)
        }
        if let p = dlsym(h, "IOHIDServiceClientCopyEvent") {
            copyEventFn = unsafeBitCast(p, to: CopyEventFn.self)
        }
        if let p = dlsym(h, "IOHIDEventGetFloatValue") {
            getFloatFn = unsafeBitCast(p, to: GetFloatValueFn.self)
        }
    }
}

