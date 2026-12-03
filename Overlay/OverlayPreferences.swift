//
//  OverlayPreferences.swift
//
//  Game Overlay 的配置、性能档位、环境变量注入与电源防休眠断言管理。
//

import AppKit
import Combine
import Foundation
import IOKit.pwr_mgt

nonisolated enum MiniHUDDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case auto
    case alwaysOn
    case off

    static let storageKey = "Vesta.miniHUD.displayMode"

    var id: String { rawValue }

    func localizedTitle(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .auto: return "自动识别"
            case .alwaysOn: return "始终显示"
            case .off: return "关闭"
            }
        default:
            switch self {
            case .auto: return "Auto (In-Game)"
            case .alwaysOn: return "Always On"
            case .off: return "Off"
            }
        }
    }

    func localizedDescription(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .auto: return "玩游戏时自动在左上角显示，退出游戏 3 秒后自动隐藏"
            case .alwaysOn: return "始终在左上角显示 FPS 与 CPU 温度（适合测试与随时查看）"
            case .off: return "彻底隐藏左上角性能小方框并停止后台检测与采样"
            }
        default:
            switch self {
            case .auto: return "Automatically shows in top-left during gameplay, hides 3s after exit"
            case .alwaysOn: return "Always show top-left FPS & CPU temperature HUD"
            case .off: return "Hide top-left HUD and stop background detection & sampling"
            }
        }
    }
}

nonisolated enum OverlayHotkeyPreset: String, CaseIterable, Identifiable, Sendable {
    case optionTab
    case commandShiftG
    case optionG

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .optionTab: return "⌥ Option + Tab"
        case .commandShiftG: return "⌘ + ⇧ + G"
        case .optionG: return "⌥ Option + G"
        }
    }

    func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant = modifiers.intersection([.command, .option, .control, .shift])
        switch self {
        case .optionTab:
            // Tab keyCode = 48
            return keyCode == 48 && relevant == [.option]
        case .commandShiftG:
            // G keyCode = 5
            return keyCode == 5 && relevant == [.command, .shift]
        case .optionG:
            // G keyCode = 5
            return keyCode == 5 && relevant == [.option]
        }
    }
}

nonisolated enum OverlayPerformanceMode: String, CaseIterable, Identifiable, Sendable {
    case eco
    case balanced
    case turbo

    var id: String { rawValue }

    func localizedTitle(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .eco: return "省电静音"
            case .balanced: return "智能均衡"
            case .turbo: return "狂暴性能"
            }
        default:
            switch self {
            case .eco: return "Eco"
            case .balanced: return "Balanced"
            case .turbo: return "Turbo"
            }
        }
    }

    func localizedSubtitle(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .eco: return "锁定 60 FPS 上限 · 节能调度 · 适合电池游玩"
            case .balanced: return "动态平衡帧率与发热 · 默认推荐档位"
            case .turbo: return "解除帧率上限 · 多线程渲染 · 阻止系统休眠"
            }
        default:
            switch self {
            case .eco: return "60 FPS cap · Low power scheduling · Ideal on battery"
            case .balanced: return "Dynamic FPS & thermals · Recommended default"
            case .turbo: return "Uncapped FPS · Async Metal queue · Prevent sleep"
            }
        }
    }

    var symbolName: String {
        switch self {
        case .eco: return "leaf.fill"
        case .balanced: return "gauge.with.dots.needle.50percent"
        case .turbo: return "flame.fill"
        }
    }
}

nonisolated enum OverlayMetalFXMode: String, CaseIterable, Identifiable, Sendable {
    case native
    case quality
    case performance

    var id: String { rawValue }

    func localizedTitle(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .native: return "原生画质"
            case .quality: return "MetalFX 质量"
            case .performance: return "MetalFX 性能"
            }
        default:
            switch self {
            case .native: return "Native"
            case .quality: return "MetalFX Quality"
            case .performance: return "MetalFX Perf"
            }
        }
    }
}

nonisolated extension Notification.Name {
    static let vestaOverlayFrameRateCapDidChange = Notification.Name("VestaOverlayFrameRateCapDidChange")
    static let vestaOpenOverlaySettings = Notification.Name("VestaOpenOverlaySettings")
}

nonisolated enum OverlayFrameRateCap: Int, CaseIterable, Identifiable, Sendable {
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120
    case unlimited = 0

    static let storageKey = "Vesta.overlay.frameRateCap"

    var id: Int { rawValue }

    func localizedTitle(_ language: AppLanguage) -> String {
        switch self {
        case .fps30: return "30 FPS"
        case .fps60: return "60 FPS"
        case .fps120: return "120 FPS"
        case .unlimited: return language == .chinese ? "无限制" : "Uncapped"
        }
    }

    func effectiveSummary(_ language: AppLanguage, mode: OverlayPerformanceMode) -> String {
        let effective: Int? = {
            if self != .unlimited {
                return mode == .eco ? min(rawValue, 60) : rawValue
            }
            return mode == .eco ? 60 : nil
        }()
        if let effective {
            return language == .chinese
                ? "当前生效：锁定 \(effective) FPS（DXVK_FRAME_RATE=\(effective) · MVK 同步限帧）"
                : "Active: Capped at \(effective) FPS (DXVK_FRAME_RATE=\(effective))"
        }
        return language == .chinese
            ? "当前生效：不限帧率上限（按显示器原生刷新率运行）"
            : "Active: Uncapped (Native Display Refresh Rate)"
    }
}

nonisolated struct OverlayGameContext: Equatable, Sendable {
    var appID: UUID
    var canonicalName: String
    var displayName: String
    var platform: AppPlatform
    var bottleName: String?
    var steamAppID: String?
    var installPath: String
    var tags: [String]
    var isRunning: Bool
}

/// 非 MainActor 的只读快照，供 AppLauncher 在后台构造 Wine/游戏环境变量时安全读取。
nonisolated enum OverlayEnvironmentProvider {
    private enum Keys {
        static let performanceMode = "Vesta.overlay.performanceMode"
        static let metalHUD = "Vesta.overlay.metalHUD"
        static let metalFXMode = "Vesta.overlay.metalFXMode"
        static let frameRateCap = "Vesta.overlay.frameRateCap"
    }

    static let frameRateEnvKeys: [String] = [
        "DXVK_FRAME_RATE",
        "VKD3D_FRAME_RATE",
        "DXMT_FRAME_RATE",
        "D3DM_FPS_LIMIT",
        "VESTA_FPS_CAP",
        "MTL_VSYNC_ENABLED"
    ]

    static func effectiveFrameRateCap() -> Int? {
        let defaults = UserDefaults.standard
        let mode = defaults.string(forKey: Keys.performanceMode)
            .flatMap(OverlayPerformanceMode.init(rawValue:)) ?? .balanced
        let storedCap = defaults.object(forKey: Keys.frameRateCap) as? Int
        let cap = storedCap.flatMap(OverlayFrameRateCap.init(rawValue:)) ?? .unlimited
        if cap != .unlimited {
            return mode == .eco ? min(cap.rawValue, 60) : cap.rawValue
        }
        return mode == .eco ? 60 : nil
    }

    static func applyRuntimeOverrides(to environment: inout [String: String]) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Keys.metalHUD) {
            environment["MTL_HUD_ENABLED"] = "1"
        }

        let mode = defaults.string(forKey: Keys.performanceMode)
            .flatMap(OverlayPerformanceMode.init(rawValue:)) ?? .balanced

        switch mode {
        case .eco:
            environment["MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS"] = "1"
            environment["MVK_CONFIG_PREFER_INTEGRATED_GPU"] = "1"
        case .balanced:
            break
        case .turbo:
            environment["MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS"] = "0"
            environment["DXVK_ASYNC"] = "1"
            environment["MTL_FAST_MATH"] = "1"
            environment["MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE"] = "1"
        }

        if let effectiveCap = effectiveFrameRateCap() {
            environment["DXVK_FRAME_RATE"] = "\(effectiveCap)"
            environment["VKD3D_FRAME_RATE"] = "\(effectiveCap)"
            environment["DXMT_FRAME_RATE"] = "\(effectiveCap)"
            environment["D3DM_FPS_LIMIT"] = "\(effectiveCap)"
            environment["VESTA_FPS_CAP"] = "\(effectiveCap)"
            environment["MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS"] = "1"
            environment["MTL_VSYNC_ENABLED"] = "1"
        } else {
            for key in frameRateEnvKeys {
                environment.removeValue(forKey: key)
            }
            if mode != .turbo {
                environment.removeValue(forKey: "MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS")
            }
        }

        let fxMode = defaults.string(forKey: Keys.metalFXMode)
            .flatMap(OverlayMetalFXMode.init(rawValue:)) ?? .native
        if fxMode != .native, MetalFXSupport.available {
            environment["D3DM_ENABLE_METALFX"] = "1"
            environment["D3DM_METALFX_MODE"] = fxMode.rawValue
        }
    }

    static func macAppLaunchEnvironment() -> [String: String] {
        let defaults = UserDefaults.standard
        var env: [String: String] = [:]
        if defaults.bool(forKey: Keys.metalHUD) {
            env["MTL_HUD_ENABLED"] = "1"
        }
        if let effectiveCap = effectiveFrameRateCap() {
            env["VESTA_FPS_CAP"] = "\(effectiveCap)"
            env["DXVK_FRAME_RATE"] = "\(effectiveCap)"
            env["MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS"] = "1"
            env["MTL_VSYNC_ENABLED"] = "1"
        }
        return env
    }
}

@MainActor
final class OverlaySettingsStore: ObservableObject {
    static let shared = OverlaySettingsStore()

    private enum Keys {
        static let hotkeyEnabled = "Vesta.overlay.hotkeyEnabled"
        static let hotkeyPreset = "Vesta.overlay.hotkeyPreset"
        static let miniHUDDisplayMode = MiniHUDDisplayMode.storageKey
        static let performanceMode = "Vesta.overlay.performanceMode"
        static let metalHUD = "Vesta.overlay.metalHUD"
        static let metalFXMode = "Vesta.overlay.metalFXMode"
        static let frameRateCap = "Vesta.overlay.frameRateCap"
        static let immersionMode = "Vesta.overlay.immersionMode"
    }

    @Published var isGlobalHotkeyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isGlobalHotkeyEnabled, forKey: Keys.hotkeyEnabled)
        }
    }

    @Published var hotkeyPreset: OverlayHotkeyPreset {
        didSet {
            UserDefaults.standard.set(hotkeyPreset.rawValue, forKey: Keys.hotkeyPreset)
        }
    }

    @Published var miniHUDDisplayMode: MiniHUDDisplayMode {
        didSet {
            UserDefaults.standard.set(miniHUDDisplayMode.rawValue, forKey: Keys.miniHUDDisplayMode)
        }
    }

    func setMiniHUDDisplayMode(_ mode: MiniHUDDisplayMode) {
        if miniHUDDisplayMode != mode {
            miniHUDDisplayMode = mode
        } else {
            UserDefaults.standard.set(mode.rawValue, forKey: Keys.miniHUDDisplayMode)
        }
        OverlayWindowManager.shared.applyMiniHUDDisplayMode(mode)
    }

    func setFrameRateCap(_ cap: OverlayFrameRateCap) {
        if frameRateCap != cap {
            frameRateCap = cap
        } else {
            UserDefaults.standard.set(cap.rawValue, forKey: Keys.frameRateCap)
        }
        SystemTelemetryService.shared.applyFrameRateCap(cap)
        NotificationCenter.default.post(
            name: .vestaOverlayFrameRateCapDidChange,
            object: nil,
            userInfo: ["fps": cap.rawValue]
        )
    }

    @Published var performanceMode: OverlayPerformanceMode {
        didSet {
            UserDefaults.standard.set(performanceMode.rawValue, forKey: Keys.performanceMode)
            syncPowerAssertion()
        }
    }

    @Published var isMetalHUDEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isMetalHUDEnabled, forKey: Keys.metalHUD)
        }
    }

    @Published var metalFXMode: OverlayMetalFXMode {
        didSet {
            UserDefaults.standard.set(metalFXMode.rawValue, forKey: Keys.metalFXMode)
        }
    }

    @Published var frameRateCap: OverlayFrameRateCap {
        didSet {
            UserDefaults.standard.set(frameRateCap.rawValue, forKey: Keys.frameRateCap)
        }
    }

    @Published var isImmersionModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isImmersionModeEnabled, forKey: Keys.immersionMode)
            syncImmersionOptions()
        }
    }

    /// 当前运行或选中的游戏上下文，用于在 Overlay 顶栏展示游戏名称与云端参数。
    @Published var activeGame: OverlayGameContext? {
        didSet {
            syncPowerAssertion()
        }
    }

    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion = false

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.hotkeyEnabled) == nil {
            defaults.set(true, forKey: Keys.hotkeyEnabled)
        }
        isGlobalHotkeyEnabled = defaults.bool(forKey: Keys.hotkeyEnabled)
        hotkeyPreset = defaults.string(forKey: Keys.hotkeyPreset)
            .flatMap(OverlayHotkeyPreset.init(rawValue:)) ?? .optionTab
        let resolvedMode = defaults.string(forKey: Keys.miniHUDDisplayMode)
            .flatMap(MiniHUDDisplayMode.init(rawValue:)) ?? .auto
        if defaults.object(forKey: Keys.miniHUDDisplayMode) == nil {
            defaults.set(resolvedMode.rawValue, forKey: Keys.miniHUDDisplayMode)
        }
        miniHUDDisplayMode = resolvedMode
        performanceMode = defaults.string(forKey: Keys.performanceMode)
            .flatMap(OverlayPerformanceMode.init(rawValue:)) ?? .balanced
        isMetalHUDEnabled = defaults.bool(forKey: Keys.metalHUD)
        metalFXMode = defaults.string(forKey: Keys.metalFXMode)
            .flatMap(OverlayMetalFXMode.init(rawValue:)) ?? .native
        let rawCap = defaults.object(forKey: Keys.frameRateCap) as? Int ?? OverlayFrameRateCap.unlimited.rawValue
        frameRateCap = OverlayFrameRateCap(rawValue: rawCap) ?? .unlimited
        isImmersionModeEnabled = defaults.bool(forKey: Keys.immersionMode)
        syncPowerAssertion()
    }

    func syncActiveGame(from programs: [WindowsApp], selectedID: UUID?, language: AppLanguage) {
        let target = programs.first(where: \.isRunning)
            ?? programs.first(where: { $0.id == selectedID })
        guard let app = target else {
            activeGame = nil
            return
        }
        activeGame = OverlayGameContext(
            appID: app.id,
            canonicalName: app.name,
            displayName: app.localizedName(language),
            platform: app.platform,
            bottleName: app.bottle,
            steamAppID: app.steamAppID,
            installPath: app.installPath,
            tags: app.displayTags,
            isRunning: app.isRunning
        )
    }

    func releaseAssertions() {
        if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
        if isImmersionModeEnabled {
            NSApp.presentationOptions = []
        }
    }

    private func syncPowerAssertion() {
        let needsAssertion = (performanceMode == .turbo) || (activeGame?.isRunning == true && performanceMode != .eco)
        if needsAssertion, !hasSleepAssertion {
            var assertionID: IOPMAssertionID = 0
            let reason = "Vesta Game Overlay Turbo / Active Gaming" as CFString
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &assertionID
            )
            if status == kIOReturnSuccess {
                sleepAssertionID = assertionID
                hasSleepAssertion = true
            }
        } else if !needsAssertion, hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
    }

    private func syncImmersionOptions() {
        if isImmersionModeEnabled {
            NSApp.presentationOptions = [.autoHideDock]
        } else {
            NSApp.presentationOptions = []
        }
    }
}
