//
//  GameDetectionService.swift
//
//  低开销后台游戏状态检测服务（每 1.5 秒轮询一次）：
//  1. 追踪 Vesta 启动/托管的游戏进程 PID 或原生 .app
//  2. 扫描 Wine / CrossOver / GPTK / .exe 运行时与已知游戏进程
//  3. 检测非办公/非浏览器/非开发工具的前台全屏窗口 + GPU/CPU 活跃度
//  4. 内置 3 秒防抖动延迟，防止切屏或过场读条导致悬浮框闪烁
//

import AppKit
import Combine
import CoreGraphics
import Darwin
import Foundation

nonisolated struct GameDetectionReport: Equatable, Sendable {
    var detected: Bool
    var matchedName: String
    var reason: String
}

/// 在后台线程安全收集进程、全屏窗口与 GPU 活跃度信号，避免阻塞主线程。
nonisolated private enum GameProcessScanner {
    private static let excludedBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.systempreferences",
        "com.apple.controlcenter",
        "com.apple.Safari",
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "com.apple.dt.Xcode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.hnc.Discord",
        "com.tinyspeck.slackmacgap",
        "ru.keepcoder.Telegram",
        "com.colliderli.iina",
        "org.videolan.vlc",
        "com.apple.QuickTimePlayerX",
        "com.apple.Preview",
        "com.apple.mail",
        "com.apple.Notes",
        "com.microsoft.Word",
        "com.microsoft.Excel",
        "com.microsoft.Powerpoint"
    ]

    private static let excludedAppNameTokens: [String] = [
        "vesta", "finder", "xcode", "antigravity", "cursor", "visual studio code",
        "vscode", "windsurf", "zed", "terminal", "iterm", "warp", "safari",
        "chrome", "arc", "firefox", "edge", "brave", "wechat", "微信", "qq",
        "discord", "slack", "telegram", "iina", "vlc", "quicktime", "preview",
        "system settings", "系统设置", "activity monitor", "活动监视器",
        "word", "excel", "powerpoint", "pages", "numbers", "keynote"
    ]

    private static let wineRuntimePrefixes: [String] = [
        "wine64-preloader",
        "wine-preloader",
        "wine64",
        "wineloader",
        "d3dmetal",
        "gptk"
    ]

    private static let knownGameKeywords: [String] = [
        "blackmyth", "b1-win64", "cyberpunk", "eldenring", "gta5", "rdr2",
        "bg3", "baldur", "witcher3", "monsterhunter", "stardew", "resident evil",
        "death stranding", "no man's sky", "nomanssky", "valorant", "pubg",
        "cs2", "dota2", "genshin", "honkai", "zenless"
    ]

    static func probe(
        trackedPIDs: [Int32],
        trackedContext: OverlayGameContext?,
        frontmostInfo: (pid: Int32, name: String, bundleID: String)?,
        runningApps: [(pid: Int32, name: String, bundleID: String, executableName: String)],
        screenFrames: [CGRect]
    ) -> GameDetectionReport {
        // 1. Vesta 自身托管的运行中进程
        if !trackedPIDs.isEmpty {
            let title = trackedContext?.displayName ?? "Vesta Game"
            return GameDetectionReport(detected: true, matchedName: title, reason: "vesta_tracked_pid")
        }

        if let trackedContext, trackedContext.isRunning, trackedContext.platform == .macOS {
            let target = URL(fileURLWithPath: trackedContext.installPath)
                .deletingPathExtension()
                .lastPathComponent
                .lowercased()
            if !target.isEmpty, runningApps.contains(where: {
                $0.name.lowercased().contains(target) || $0.executableName.lowercased().contains(target)
            }) {
                return GameDetectionReport(detected: true, matchedName: trackedContext.displayName, reason: "vesta_tracked_mac_app")
            }
        }

        // 2. 扫描内核进程表与运行中应用：识别 Wine / CrossOver / GPTK / .exe / 已知游戏
        let processNames = readAllProcessNames()
        for proc in processNames {
            let lower = proc.lowercased()
            if wineRuntimePrefixes.contains(where: { lower.hasPrefix($0.prefix(15)) }) || lower.hasSuffix(".exe") {
                let label = trackedContext?.displayName ?? proc
                return GameDetectionReport(detected: true, matchedName: label, reason: "wine_runtime")
            }
            if knownGameKeywords.contains(where: { lower.contains($0) }) {
                return GameDetectionReport(detected: true, matchedName: proc, reason: "known_game_process")
            }
        }

        for app in runningApps {
            let combined = "\(app.name) \(app.executableName)".lowercased()
            if knownGameKeywords.contains(where: { combined.contains($0) }) {
                return GameDetectionReport(detected: true, matchedName: app.name, reason: "known_game_app")
            }
        }

        // 3. 前台全屏窗口 Heuristic（排除浏览器、聊天软件、编辑器、Vesta 等常规桌面应用）
        if let frontmost = frontmostInfo, !isExcludedApp(name: frontmost.name, bundleID: frontmost.bundleID) {
            if hasFullscreenWindow(ownerPID: frontmost.pid, screenFrames: screenFrames) {
                let gpuUtil = IOKitHardwareProbe.gpuUtilizationPercent() ?? 0
                let knownGame = knownGameKeywords.contains(where: { frontmost.name.lowercased().contains($0) })
                if knownGame || gpuUtil >= 18.0 {
                    return GameDetectionReport(detected: true, matchedName: frontmost.name, reason: "fullscreen_gpu_active")
                }
            }
        }

        return GameDetectionReport(detected: false, matchedName: "", reason: "idle")
    }

    private static func isExcludedApp(name: String, bundleID: String) -> Bool {
        if let selfID = Bundle.main.bundleIdentifier, !selfID.isEmpty, bundleID == selfID {
            return true
        }
        if excludedBundleIDs.contains(bundleID) {
            return true
        }
        let lowerName = name.lowercased()
        let lowerBundle = bundleID.lowercased()
        return excludedAppNameTokens.contains { token in
            lowerName.contains(token) || lowerBundle.contains(token)
        }
    }

    private static func hasFullscreenWindow(ownerPID: Int32, screenFrames: [CGRect]) -> Bool {
        guard !screenFrames.isEmpty else { return false }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid == ownerPID else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            for screenFrame in screenFrames {
                if rect.width >= screenFrame.width * 0.94 && rect.height >= screenFrame.height * 0.92 {
                    return true
                }
            }
        }
        return false
    }

    private static func readAllProcessNames() -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else {
            return []
        }
        let stride = MemoryLayout<kinfo_proc>.stride
        let count = (size / stride) + 16
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: count)
        var actualSize = count * stride
        guard sysctl(&mib, UInt32(mib.count), &buffer, &actualSize, nil, 0) == 0 else {
            return []
        }
        let actualCount = min(actualSize / stride, buffer.count)
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var names: [String] = []
        names.reserveCapacity(actualCount)
        for index in 0..<actualCount {
            let proc = buffer[index].kp_proc
            guard proc.p_pid > 0, proc.p_pid != selfPID else { continue }
            let comm = withUnsafeBytes(of: proc.p_comm) { raw -> String in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
                return String(cString: ptr)
            }
            if !comm.isEmpty {
                names.append(comm)
            }
        }
        return names
    }
}

@MainActor
final class GameDetectionService: ObservableObject {
    static let shared = GameDetectionService()

    @Published private(set) var isPlayingGame = false
    @Published private(set) var detectedGameName = ""
    @Published private(set) var detectionReason = "idle"
    @Published private(set) var isMonitoring = false

    private var timer: Timer?
    private var currentInterval: TimeInterval = 0
    private var isAppInBackground = false
    private var isPolling = false
    private var lastPositiveAt: Date?
    private let hideDebounceInterval: TimeInterval = 3.0
    private var didLogInitialProbe = false

    private init() {}

    /// 当应用切至后台/隐藏且无游戏运行时，自动降低轮询频率至 6 秒，减少后台唤醒与内存分配。
    func setBackgroundMode(_ inBackground: Bool) {
        guard isAppInBackground != inBackground else { return }
        isAppInBackground = inBackground
        if isMonitoring {
            rescheduleTimerIfNeeded()
        }
    }

    func setMonitoring(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        pollOnce()
        rescheduleTimerIfNeeded()
    }

    private func desiredPollingInterval() -> TimeInterval {
        if isPlayingGame {
            return 1.5
        }
        return isAppInBackground ? 6.0 : 3.0
    }

    private func rescheduleTimerIfNeeded() {
        let target = desiredPollingInterval()
        guard timer == nil || abs(currentInterval - target) > 0.1 else { return }
        currentInterval = target
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: target, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.pollOnce()
            }
        }
        if let timer {
            timer.tolerance = min(target * 0.25, 1.0)
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func stop() {
        isMonitoring = false
        timer?.invalidate()
        timer = nil
        currentInterval = 0
        isPolling = false
        lastPositiveAt = nil
        isPlayingGame = false
        detectedGameName = ""
        detectionReason = "stopped"
    }

    func pollOnce() {
        guard isMonitoring, !isPolling else { return }
        isPolling = true

        let trackedPIDs = LaunchSessionStore.shared.runningProcessIDs()
        let trackedContext = OverlaySettingsStore.shared.activeGame

        // 若已有 Vesta 托管运行中进程，跳过 NSWorkspace.runningApplications / NSScreen 数组分配
        let front: (pid: Int32, name: String, bundleID: String)?
        let runningApps: [(pid: Int32, name: String, bundleID: String, executableName: String)]
        let screenFrames: [CGRect]
        if !trackedPIDs.isEmpty {
            front = nil
            runningApps = []
            screenFrames = []
        } else {
            front = NSWorkspace.shared.frontmostApplication.map {
                (pid: $0.processIdentifier, name: $0.localizedName ?? "", bundleID: $0.bundleIdentifier ?? "")
            }
            runningApps = NSWorkspace.shared.runningApplications.map {
                (
                    pid: $0.processIdentifier,
                    name: $0.localizedName ?? "",
                    bundleID: $0.bundleIdentifier ?? "",
                    executableName: $0.executableURL?.lastPathComponent ?? ""
                )
            }
            screenFrames = NSScreen.screens.map(\.frame)
        }

        Task.detached(priority: .utility) {
            let report = autoreleasepool {
                GameProcessScanner.probe(
                    trackedPIDs: trackedPIDs,
                    trackedContext: trackedContext,
                    frontmostInfo: front,
                    runningApps: runningApps,
                    screenFrames: screenFrames
                )
            }
            await MainActor.run { [weak self] in
                guard let self, self.isMonitoring else {
                    self?.isPolling = false
                    return
                }
                self.apply(report)
                self.rescheduleTimerIfNeeded()
                self.isPolling = false
            }
        }
    }

    private func apply(_ report: GameDetectionReport) {
        let now = Date()
        if !didLogInitialProbe {
            didLogInitialProbe = true
            print("[GameDetection] initial probe detected=\(report.detected) reason=\(report.reason) name=\(report.matchedName)")
        }
        if report.detected {
            lastPositiveAt = now
            detectedGameName = report.matchedName
            detectionReason = report.reason
            if !isPlayingGame {
                isPlayingGame = true
                print("[GameDetection] state -> inGame (\(report.matchedName), reason=\(report.reason))")
            }
            return
        }

        // 3 秒防抖动：切屏/过场读条期间保持已激活状态，连续 3 秒未检测到游戏再隐藏
        if isPlayingGame {
            if let lastPositiveAt, now.timeIntervalSince(lastPositiveAt) < hideDebounceInterval {
                return
            }
            isPlayingGame = false
            detectedGameName = ""
            detectionReason = "idle"
            print("[GameDetection] state -> desktopStandby (after 3s debounce)")
        } else {
            detectedGameName = ""
            detectionReason = "idle"
        }
    }
}
