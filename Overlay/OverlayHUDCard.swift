//
//  OverlayHUDCard.swift
//
//  偏好设置独立「游戏内悬浮窗」Tab（OverlaySettingsPane）与实用工具控制卡片（OverlayControlCard）：
//  - 左上角极简性能悬浮框（自动识别 / 始终显示 / 关闭）即时联动与实时状态标签
//  - 帧率上限切换（30 / 60 / 120 / 无限制）与环境变量实时生效反馈
//  - 全局快捷键、辅助功能权限引导与右侧控制台预览
//

import SwiftUI

struct OverlaySettingsPane: View {
    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var settings = OverlaySettingsStore.shared
    @ObservedObject private var detection = GameDetectionService.shared
    @ObservedObject private var windowManager = OverlayWindowManager.shared
    @AppStorage(MiniHUDDisplayMode.storageKey) private var storedModeRaw = MiniHUDDisplayMode.auto.rawValue
    @AppStorage(OverlayFrameRateCap.storageKey) private var storedFPSCapRaw = OverlayFrameRateCap.unlimited.rawValue

    private var isChinese: Bool {
        language.currentLanguage == .chinese
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(isChinese ? "左上角极简性能悬浮框（FPS + CPU 温度）" : "Top-Left Mini Performance HUD")
                            .font(.headline)
                        Spacer()
                        liveStatusBadge
                    }

                    MiniHUDModeSegmentBar(
                        selection: settings.miniHUDDisplayMode,
                        language: language.currentLanguage
                    ) { mode in
                        storedModeRaw = mode.rawValue
                        settings.setMiniHUDDisplayMode(mode)
                    }

                    Text(settings.miniHUDDisplayMode.localizedDescription(language.currentLanguage))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(isChinese
                         ? "提示：在左上角小悬浮框上右键可快速选择「仅本次隐藏」或「关闭悬浮框」，不会抢占游戏焦点。"
                         : "Tip: Right-click the top-left Mini HUD to hide for now or turn it off without stealing game focus.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } header: {
                Text(isChinese ? "迷你性能悬浮框" : "Mini Performance HUD")
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(isChinese ? "游戏帧率上限锁定" : "Game Frame Rate Cap")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(settings.frameRateCap.localizedTitle(language.currentLanguage))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                    }

                    FrameRateCapSegmentBar(
                        selection: settings.frameRateCap,
                        language: language.currentLanguage
                    ) { cap in
                        storedFPSCapRaw = cap.rawValue
                        settings.setFrameRateCap(cap)
                    }

                    Text(settings.frameRateCap.effectiveSummary(language.currentLanguage, mode: settings.performanceMode))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)

                Toggle(isOn: $settings.isMetalHUDEnabled) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(isChinese ? "Apple 原生 Metal 性能 HUD" : "Apple Native Metal HUD")
                                .font(.subheadline.weight(.semibold))
                            Text("MTL_HUD_ENABLED=1")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        Text(isChinese
                             ? "开启后，游戏画面右上角会显示苹果官方自带的硬件性能监控条（包含实时帧率 FPS、帧生成时间、GPU 负载与显存占用）。适合排查游戏掉帧原因，开启后需重新启动游戏生效。"
                             : "Displays Apple's official performance HUD in the top-right corner of games (live FPS, frame time, GPU load, and VRAM). Ideal for diagnosing frame drops; restart the game to take effect.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text(isChinese ? "帧率与图形控制" : "Frame Rate & Graphics")
            }

            Section {
                OverlayControlCard(compact: true, showsModeSection: false)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            } header: {
                Text(isChinese ? "右侧悬浮控制台与快捷键" : "Command Center Drawer & Hotkeys")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            windowManager.refreshAccessibilityStatus()
            storedModeRaw = settings.miniHUDDisplayMode.rawValue
            storedFPSCapRaw = settings.frameRateCap.rawValue
        }
        .onChange(of: settings.miniHUDDisplayMode) { _, mode in
            if storedModeRaw != mode.rawValue {
                storedModeRaw = mode.rawValue
            }
        }
        .onChange(of: settings.frameRateCap) { _, cap in
            if storedFPSCapRaw != cap.rawValue {
                storedFPSCapRaw = cap.rawValue
            }
        }
    }

    private var liveStatusBadge: some View {
        let mode = settings.miniHUDDisplayMode
        let dotColor: Color
        let label: String
        if mode == .off {
            dotColor = .secondary
            label = isChinese ? "当前状态：已关闭" : "Status: Off"
        } else if detection.isPlayingGame {
            dotColor = .green
            let suffix = detection.detectedGameName.isEmpty ? "" : "（\(detection.detectedGameName)）"
            label = isChinese ? "当前状态：检测到游戏中\(suffix)" : "Status: In Game"
        } else if windowManager.isMiniPillVisible && mode == .alwaysOn {
            dotColor = .orange
            label = isChinese ? "当前状态：桌面待机（始终显示）" : "Status: Desktop (Always On)"
        } else {
            dotColor = .secondary
            label = isChinese ? "当前状态：桌面待机" : "Status: Desktop Standby"
        }

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(dotColor == .secondary ? Color.secondary : dotColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(dotColor.opacity(0.12), in: Capsule())
    }
}

struct MiniHUDModeSegmentBar: View {
    let selection: MiniHUDDisplayMode
    let language: AppLanguage
    let onSelect: (MiniHUDDisplayMode) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(MiniHUDDisplayMode.allCases) { mode in
                let isSelected = selection == mode
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        onSelect(mode)
                    }
                } label: {
                    Text(mode.localizedTitle(language))
                        .font(.caption.weight(isSelected ? .bold : .medium))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.accentColor : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

struct FrameRateCapSegmentBar: View {
    let selection: OverlayFrameRateCap
    let language: AppLanguage
    let onSelect: (OverlayFrameRateCap) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(OverlayFrameRateCap.allCases) { cap in
                let isSelected = selection == cap
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        onSelect(cap)
                    }
                } label: {
                    Text(cap.localizedTitle(language))
                        .font(.caption.weight(isSelected ? .bold : .medium).monospacedDigit())
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.blue : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

struct OverlayControlCard: View {
    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var settings = OverlaySettingsStore.shared
    @ObservedObject private var windowManager = OverlayWindowManager.shared
    @ObservedObject private var telemetry = SystemTelemetryService.shared
    @ObservedObject private var detection = GameDetectionService.shared

    var compact: Bool = false
    var showsModeSection: Bool = true

    private var isChinese: Bool {
        language.currentLanguage == .chinese
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow

            if !compact {
                livePreviewMetricsStrip
            }

            VStack(alignment: .leading, spacing: 10) {
                if showsModeSection {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(isChinese ? "左上角极简性能悬浮框（FPS + CPU 温度）" : "Top-Left Mini Performance HUD")
                                    .font(.subheadline.weight(.semibold))
                                Text(settings.miniHUDDisplayMode.localizedDescription(language.currentLanguage))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            detectionPill
                        }

                        MiniHUDModeSegmentBar(
                            selection: settings.miniHUDDisplayMode,
                            language: language.currentLanguage
                        ) { mode in
                            settings.setMiniHUDDisplayMode(mode)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(isChinese ? "帧率上限" : "FPS Cap")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(settings.frameRateCap.localizedTitle(language.currentLanguage))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.blue)
                        }
                        FrameRateCapSegmentBar(
                            selection: settings.frameRateCap,
                            language: language.currentLanguage
                        ) { cap in
                            settings.setFrameRateCap(cap)
                        }
                    }
                }

                Toggle(isOn: $settings.isGlobalHotkeyEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isChinese ? "全局快捷键呼出右侧控制台" : "Global Overlay Hotkey")
                            .font(.subheadline.weight(.semibold))
                        Text(isChinese ? "在游戏中随时呼出完整性能控制台，不抢占游戏焦点" : "Toggle Command Center over full-screen games without stealing focus")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if settings.isGlobalHotkeyEnabled {
                    HStack {
                        Text(isChinese ? "快捷键组合" : "Shortcut Combo")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: $settings.hotkeyPreset) {
                            ForEach(OverlayHotkeyPreset.allCases) { preset in
                                Text(preset.displayLabel).tag(preset)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 320)
                    }
                }
            }

            accessibilityStatusBanner

            HStack(spacing: 10) {
                Button {
                    windowManager.toggleDrawer()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: windowManager.isDrawerVisible ? "sidebar.right" : "sparkles.rectangle.stack.fill")
                        Text(windowManager.isDrawerVisible
                             ? (isChinese ? "收起控制台预览" : "Hide Overlay Preview")
                             : (isChinese ? "立即呼出预览 (Preview Overlay)" : "Preview Overlay"))
                            .font(.subheadline.bold())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .onAppear {
            windowManager.refreshAccessibilityStatus()
        }
    }

    private var detectionPill: some View {
        let mode = settings.miniHUDDisplayMode
        let color: Color
        let text: String
        if mode == .off {
            color = .secondary
            text = isChinese ? "已关闭" : "Off"
        } else if detection.isPlayingGame {
            color = .green
            text = isChinese ? "检测到游戏中" : "In Game"
        } else {
            color = .secondary
            text = isChinese ? "桌面待机" : "Desktop Standby"
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
            Text(text)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color == .secondary ? Color.secondary : color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(color.opacity(0.12), in: Capsule())
    }

    private var headerRow: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.orange, .red],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 40, height: 40)
                Image(systemName: "rectangle.inset.topright.filled")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(isChinese ? "游戏内悬浮窗 (Game Overlay)" : "Vesta Game Overlay")
                        .font(.headline)
                    Text("HUD")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
                Text(isChinese ? "Liquid Glass 性能控制台 · 全屏穿透不切出桌面" : "Liquid Glass HUD · Non-activating full-screen overlay")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(windowManager.isMiniPillVisible ? (isChinese ? "HUD 显示中" : "HUD Visible") : (isChinese ? "待命中" : "Standby"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(windowManager.isMiniPillVisible ? Color.green : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background((windowManager.isMiniPillVisible ? Color.green : Color.secondary).opacity(0.14), in: Capsule())
        }
    }

    private var livePreviewMetricsStrip: some View {
        let snap = telemetry.snapshot
        return HStack(spacing: 12) {
            metricTag(title: "FPS", value: "\(Int(snap.currentFPS.rounded()))")
            metricTag(title: "TEMP", value: String(format: "%.0f°C", snap.cpuTemperatureCelsius))
            metricTag(title: "CPU", value: String(format: "%.0f%%", snap.cpuUsagePercent))
            metricTag(title: "GPU", value: String(format: "%.0f%%", snap.gpuUsagePercent))
            metricTag(title: "RAM", value: String(format: "%.1f / %.0f GB", snap.usedMemoryGB, snap.totalMemoryGB))
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func metricTag(title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
        }
    }

    @ViewBuilder
    private var accessibilityStatusBanner: some View {
        if windowManager.isAccessibilityTrusted {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                Text(isChinese
                     ? "已授予辅助功能权限，全屏游戏全局热键（\(settings.hotkeyPreset.displayLabel)）已就绪。"
                     : "Accessibility granted. Global hotkey (\(settings.hotkeyPreset.displayLabel)) is ready over full-screen games.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(10)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "hand.raised.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isChinese ? "全局热键增强（可选）" : "Global Hotkey Permission (Optional)")
                        .font(.caption.weight(.semibold))
                    Text(isChinese
                         ? "未授予「辅助功能」权限时，应用内可正常使用热键预览；授权后可在任意全屏游戏中全局呼出。"
                         : "In-app hotkeys work now; grant Accessibility permission to trigger globally inside full-screen games.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Button(isChinese ? "前往授权" : "Grant Access") {
                    windowManager.openAccessibilitySettings()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
            .padding(10)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
