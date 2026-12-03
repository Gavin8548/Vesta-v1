//
//  OverlayViews.swift
//
//  macOS Sequoia / Tahoe 原生液态玻璃（Liquid Glass）视觉实现：
//  - OverlayDrawerHostView / OverlayDrawerView（右侧滑入式控制台抽屉）
//  - OverlayMiniPillView（可自由拖拽定位的迷你性能胶囊条）
//  - OverlayFPSSparkline（30 秒帧率折线图）
//

import AppKit
import SwiftUI

struct OverlayDrawerHostView: View {
    @EnvironmentObject private var windowManager: OverlayWindowManager

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            OverlayDrawerView()
                .frame(width: 360)
                .padding(.trailing, 16)
                .offset(x: windowManager.isDrawerContentPresented ? 0 : 400)
                .opacity(windowManager.isDrawerContentPresented ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }
}

struct OverlayDrawerView: View {
    @EnvironmentObject private var language: LanguageManager
    @EnvironmentObject private var windowManager: OverlayWindowManager
    @EnvironmentObject private var settings: OverlaySettingsStore
    @EnvironmentObject private var telemetry: SystemTelemetryService

    @ObservedObject private var license = LicenseManager.shared
    @ObservedObject private var membership = MembershipCenter.shared

    @Namespace private var profileNamespace
    @State private var isPurgingMemory = false
    @State private var purgeFeedback: String?
    @State private var actionFeedback: String?
    @State private var showsCloudParams = false
    @State private var pulseThermalDot = false

    private var isChinese: Bool {
        language.currentLanguage == .chinese
    }

    var body: some View {
        VStack(spacing: 0) {
            topStatusBar
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

            Divider()
                .overlay(Color.white.opacity(0.12))

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    telemetryCard
                    performanceProfileCard
                    graphicsMatrixCard
                    memoryAndQuickActionsCard
                    if showsCloudParams {
                        cloudParamsDetailCard
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(14)
            }

            Divider()
                .overlay(Color.white.opacity(0.10))

            bottomShortcutFooter
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(liquidGlassBackground)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(liquidGlassStroke)
        .shadow(color: Color.black.opacity(0.42), radius: 24, x: -6, y: 10)
        .environment(\.colorScheme, .dark)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulseThermalDot = true
            }
        }
    }

    private var liquidGlassBackground: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.76),
                            Color(red: 0.05, green: 0.06, blue: 0.09).opacity(0.86)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
    }

    private var liquidGlassStroke: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.32),
                        Color.white.opacity(0.08),
                        Color.white.opacity(0.18)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1
            )
    }

    // MARK: - Top Status Bar

    private var topStatusBar: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.orange, .red],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 32, height: 32)
                    .shadow(color: .orange.opacity(0.4), radius: 6, y: 2)
                Image(systemName: "flame.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    proBadge
                }
                Text(headerSubtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                let nextMode: MiniHUDDisplayMode = windowManager.isMiniPillVisible ? .off : .alwaysOn
                settings.miniHUDDisplayMode = nextMode
            } label: {
                Image(systemName: windowManager.isMiniPillVisible ? "pip.fill" : "pip")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(windowManager.isMiniPillVisible ? Color.orange : Color.white.opacity(0.75))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.09), in: Circle())
            }
            .buttonStyle(.plain)
            .help(isChinese ? "切换左上角迷你性能浮窗" : "Toggle Top-Left Mini Performance HUD")

            Button {
                windowManager.hideDrawer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.09), in: Circle())
            }
            .buttonStyle(.plain)
            .help(isChinese ? "收起控制台 (ESC)" : "Close Overlay (ESC)")
        }
    }

    private var headerTitle: String {
        if let game = settings.activeGame {
            return game.displayName
        }
        return "\(shortChipName) · Ready"
    }

    private var headerSubtitle: String {
        if let game = settings.activeGame {
            let status = game.isRunning
                ? (isChinese ? "运行中" : "Running")
                : (isChinese ? "已选中" : "Selected")
            let platform = game.platform == .macOS ? "macOS Native" : (game.bottleName ?? "Wine")
            return "\(status) · \(platform)"
        }
        return "Vesta Game Overlay · \(shortChipName)"
    }

    private var shortChipName: String {
        telemetry.snapshot.chipName
            .replacingOccurrences(of: "Apple ", with: "Apple ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var proBadge: some View {
        let isVip = membership.hasRemoteStatus && membership.isLifetimeVip
        let label = isVip ? "VIP" : (license.hasProAccess ? "PRO" : "FREE")
        let tint: Color = (isVip || license.hasProAccess) ? .orange : .secondary
        return Text(label)
            .font(.system(size: 9, weight: .heavy, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .foregroundStyle(tint)
            .background(tint.opacity(0.18), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.45), lineWidth: 0.6))
    }

    // MARK: - Module 1: Hardware Telemetry

    private var telemetryCard: some View {
        let snap = telemetry.snapshot
        return overlayCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("\(Int(snap.currentFPS.rounded()))")
                                .font(.system(size: 32, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(fpsColor(snap.currentFPS))
                            Text("FPS")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        Text(String(format: "%.1f ms · %@ %.0f", snap.averageFrameTimeMS, isChinese ? "均值" : "AVG", snap.avgFPS))
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.6))
                    }

                    Spacer()

                    thermalBadge(snap.thermalLevel)
                }

                OverlayFPSSparkline(samples: snap.fpsHistory, tint: fpsColor(snap.currentFPS))
                    .frame(height: 48)

                memoryGaugeRow(snap)

                HStack(spacing: 10) {
                    loadMeter(
                        title: "CPU",
                        value: snap.cpuUsagePercent,
                        tint: .cyan,
                        suffix: ""
                    )
                    loadMeter(
                        title: "GPU",
                        value: snap.gpuUsagePercent,
                        tint: .purple,
                        suffix: snap.gpuIsEstimated ? " ~" : ""
                    )
                }
            }
        }
    }

    private func thermalBadge(_ level: OverlayThermalLevel) -> some View {
        let color = thermalColor(level)
        return HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .scaleEffect(pulseThermalDot ? 1.18 : 0.85)
                .opacity(pulseThermalDot ? 1.0 : 0.65)
                .shadow(color: color.opacity(0.8), radius: 4)
            Text("\(level.localizedLabel(language.currentLanguage)) · \(Int(telemetry.snapshot.cpuTemperatureCelsius.rounded()))°C")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(color.opacity(0.16), in: Capsule())
        .overlay(Capsule().stroke(color.opacity(0.38), lineWidth: 0.7))
    }

    private func memoryGaugeRow(_ snap: SystemTelemetrySnapshot) -> some View {
        let ratio = min(max(snap.memoryPressurePercent / 100.0, 0), 1)
        let color = pressureColor(snap.memoryPressurePercent)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(isChinese ? "统一内存" : "Unified Memory", systemImage: "memorychip")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                Spacer()
                Text(String(format: "%.1f / %.0f GB (%.0f%%)", snap.usedMemoryGB, snap.totalMemoryGB, snap.memoryPressurePercent))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [color.opacity(0.85), color],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(6, geo.size.width * ratio))
                        .animation(.easeOut(duration: 0.35), value: ratio)
                }
            }
            .frame(height: 6)
        }
    }

    private func loadMeter(title: String, value: Double, tint: Color, suffix: String) -> some View {
        let ratio = min(max(value / 100.0, 0), 1)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer()
                Text(String(format: "%.0f%%%@", value, suffix))
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(tint.gradient)
                        .frame(width: max(4, geo.size.width * ratio))
                        .animation(.easeOut(duration: 0.35), value: ratio)
                }
            }
            .frame(height: 5)
        }
        .padding(9)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    // MARK: - Module 2: Performance Profiles

    private var performanceProfileCard: some View {
        overlayCard {
            VStack(alignment: .leading, spacing: 10) {
                cardHeader(
                    title: isChinese ? "性能模式" : "Performance Profile",
                    symbol: "dial.high.fill",
                    tint: modeColor(settings.performanceMode)
                )

                HStack(spacing: 4) {
                    ForEach(OverlayPerformanceMode.allCases) { mode in
                        let selected = settings.performanceMode == mode
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                settings.performanceMode = mode
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: mode.symbolName)
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(mode.localizedTitle(language.currentLanguage))
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(selected ? .white : .white.opacity(0.68))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background {
                                if selected {
                                    Capsule()
                                        .fill(modeColor(mode).opacity(0.85))
                                        .matchedGeometryEffect(id: "perfModePill", in: profileNamespace)
                                        .shadow(color: modeColor(mode).opacity(0.4), radius: 6, y: 2)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.07), in: Capsule())

                Text(settings.performanceMode.localizedSubtitle(language.currentLanguage))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Module 3: Apple Graphics & Immersion

    private var graphicsMatrixCard: some View {
        overlayCard {
            VStack(alignment: .leading, spacing: 12) {
                cardHeader(
                    title: isChinese ? "Apple 图形增强与控制" : "Apple Graphics & Immersion",
                    symbol: "sparkles.tv.fill",
                    tint: .blue
                )

                toggleTile(
                    icon: "gauge.with.needle",
                    tint: .orange,
                    title: isChinese ? "Apple 原生 Metal HUD" : "Apple Native Metal HUD",
                    subtitle: isChinese
                        ? "在游戏右上角显示苹果官方 FPS、帧时间、GPU 与显存监控条（重启游戏生效 · MTL_HUD_ENABLED=1）"
                        : "Shows Apple's official FPS, frame time, GPU & VRAM bar (restart game · MTL_HUD_ENABLED=1)",
                    isOn: $settings.isMetalHUDEnabled
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text(isChinese ? "MetalFX 画质超分" : "MetalFX Upscaling")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                    HStack(spacing: 4) {
                        ForEach(OverlayMetalFXMode.allCases) { mode in
                            let selected = settings.metalFXMode == mode
                            Button {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                    settings.metalFXMode = mode
                                }
                            } label: {
                                Text(mode.localizedTitle(language.currentLanguage))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(selected ? .white : .white.opacity(0.68))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule()
                                            .fill(selected ? Color.blue.opacity(0.85) : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.07), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(isChinese ? "帧率上限锁定" : "Frame Rate Cap")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.82))
                        Spacer()
                        Text(settings.frameRateCap.localizedTitle(language.currentLanguage))
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.cyan)
                    }
                    HStack(spacing: 4) {
                        ForEach(OverlayFrameRateCap.allCases) { cap in
                            let selected = settings.frameRateCap == cap
                            Button {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                    settings.setFrameRateCap(cap)
                                }
                            } label: {
                                Text(cap.localizedTitle(language.currentLanguage))
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(selected ? .white : .white.opacity(0.68))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule()
                                            .fill(selected ? Color.cyan.opacity(0.82) : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.07), in: Capsule())

                    Text(settings.frameRateCap.effectiveSummary(language.currentLanguage, mode: settings.performanceMode))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.58))
                        .fixedSize(horizontal: false, vertical: true)
                }

                toggleTile(
                    icon: "moon.stars.fill",
                    tint: .indigo,
                    title: isChinese ? "防误触与沉浸模式" : "Immersion & Anti-Distraction",
                    subtitle: isChinese ? "自动隐藏程序坞并抑制系统干扰" : "Auto-hide Dock and keep focus uninterrupted",
                    isOn: $settings.isImmersionModeEnabled
                )
            }
        }
    }

    private func toggleTile(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .padding(9)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Module 4: Memory Purge & Quick Actions

    private var memoryAndQuickActionsCard: some View {
        overlayCard {
            VStack(alignment: .leading, spacing: 10) {
                cardHeader(
                    title: isChinese ? "统一内存与游戏急救" : "Memory & Quick Rescue",
                    symbol: "bolt.heart.fill",
                    tint: .mint
                )

                Button(action: runMemoryPurge) {
                    HStack(spacing: 8) {
                        if isPurgingMemory {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 13, weight: .bold))
                        }
                        Text(isPurgingMemory
                             ? (isChinese ? "正在释放统一内存…" : "Optimizing Memory…")
                             : (isChinese ? "一键释放统一内存" : "Clean & Optimize RAM"))
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        LinearGradient(
                            colors: [Color.teal, Color.blue],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .shadow(color: .teal.opacity(0.32), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .disabled(isPurgingMemory)

                if let purgeFeedback {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(purgeFeedback)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                HStack(spacing: 8) {
                    quickActionButton(
                        icon: "camera.viewfinder",
                        title: isChinese ? "高清截图" : "Screenshot",
                        tint: .cyan,
                        action: captureScreenshot
                    )
                    quickActionButton(
                        icon: "slider.horizontal.3",
                        title: isChinese ? "云端参数" : "Cloud Params",
                        tint: .indigo,
                        action: {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                showsCloudParams.toggle()
                            }
                        }
                    )
                    quickActionButton(
                        icon: "power",
                        title: isChinese ? "强杀游戏" : "Force Quit",
                        tint: .red,
                        action: forceQuitGame
                    )
                }

                if let actionFeedback {
                    Text(actionFeedback)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    private func quickActionButton(
        icon: String,
        title: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    private var cloudParamsDetailCard: some View {
        let summary = OverlayMemoryPurger.cloudParameters(for: settings.activeGame, language: language.currentLanguage)
        return overlayCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    cardHeader(
                        title: summary.gameTitle,
                        symbol: "cloud.fill",
                        tint: .indigo
                    )
                    Spacer()
                    Text(summary.tierLabel)
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.24), in: Capsule())
                        .foregroundStyle(.indigo.opacity(0.95))
                }

                HStack(spacing: 8) {
                    paramChip(label: isChinese ? "渲染器" : "Engine", value: summary.recommendedEngine)
                    paramChip(label: isChinese ? "同步" : "Sync", value: summary.recommendedSync)
                }

                Text(summary.metalFXAdvice)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)

                Text(summary.notes)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func paramChip(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var bottomShortcutFooter: some View {
        HStack {
            Label(
                isChinese ? "热键 \(settings.hotkeyPreset.displayLabel)" : "Hotkey \(settings.hotkeyPreset.displayLabel)",
                systemImage: "command"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.55))
            Spacer()
            Text(isChinese ? "ESC 或点击空白收起" : "ESC or click outside")
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    // MARK: - Actions

    private func runMemoryPurge() {
        guard !isPurgingMemory else { return }
        isPurgingMemory = true
        purgeFeedback = nil
        Task {
            let report = await OverlayMemoryPurger.purgeMemory()
            telemetry.refreshOnce()
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                purgeFeedback = report.formattedMessage(language.currentLanguage)
                isPurgingMemory = false
            }
        }
    }

    private func captureScreenshot() {
        Task {
            let url = await OverlayMemoryPurger.captureScreenshotToDesktop()
            withAnimation(.easeInOut(duration: 0.2)) {
                if let url {
                    actionFeedback = isChinese
                        ? "已保存截图至桌面：\(url.lastPathComponent)"
                        : "Saved to Desktop: \(url.lastPathComponent)"
                } else {
                    actionFeedback = isChinese ? "截图未完成，请检查屏幕录制权限" : "Screenshot failed"
                }
            }
        }
    }

    private func forceQuitGame() {
        let terminated = OverlayMemoryPurger.forceTerminateActiveGame(context: settings.activeGame)
        withAnimation(.easeInOut(duration: 0.2)) {
            if terminated {
                actionFeedback = isChinese ? "已强制终止游戏进程" : "Game process terminated"
            } else {
                actionFeedback = isChinese ? "当前未检测到正在运行的游戏进程" : "No active game process detected"
            }
        }
    }

    // MARK: - Shared Card & Color Helpers

    private func overlayCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8)
            )
    }

    private func cardHeader(title: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
    }

    private func fpsColor(_ fps: Double) -> Color {
        if fps >= 55 { return Color(red: 0.24, green: 0.90, blue: 0.56) }
        if fps >= 30 { return .orange }
        return .red
    }

    private func pressureColor(_ percent: Double) -> Color {
        if percent >= 85 { return .red }
        if percent >= 68 { return .orange }
        return Color(red: 0.24, green: 0.90, blue: 0.56)
    }

    private func thermalColor(_ level: OverlayThermalLevel) -> Color {
        switch level {
        case .nominal: return Color(red: 0.24, green: 0.90, blue: 0.56)
        case .fair: return .yellow
        case .serious: return .orange
        case .critical: return .red
        }
    }

    private func modeColor(_ mode: OverlayPerformanceMode) -> Color {
        switch mode {
        case .eco: return .teal
        case .balanced: return .blue
        case .turbo: return .orange
        }
    }
}

// MARK: - 30s FPS Sparkline Chart

struct OverlayFPSSparkline: View {
    let samples: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let points = normalizedPoints(in: geo.size)
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.035))

                if points.count >= 2 {
                    areaPath(points: points, height: geo.size.height)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.32), tint.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    linePath(points: points)
                        .stroke(
                            tint,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                        )
                        .shadow(color: tint.opacity(0.5), radius: 4, y: 1)
                }
            }
        }
    }

    private func normalizedPoints(in size: CGSize) -> [CGPoint] {
        let series = samples.count >= 2 ? samples : [60, 60]
        let minVal = max(0, (series.min() ?? 0) - 8)
        let maxVal = max(minVal + 15, (series.max() ?? 120) + 6)
        let span = maxVal - minVal
        let padY: CGFloat = 6

        return series.enumerated().map { idx, val in
            let x = size.width * CGFloat(idx) / CGFloat(max(series.count - 1, 1))
            let normalized = CGFloat((val - minVal) / span)
            let y = (size.height - padY) - normalized * (size.height - padY * 2)
            return CGPoint(x: x, y: y)
        }
    }

    private func linePath(points: [CGPoint]) -> Path {
        Path { path in
            guard let first = points.first else { return }
            path.move(to: first)
            for point in points.dropFirst() {
                path.addLine(to: point)
            }
        }
    }

    private func areaPath(points: [CGPoint], height: CGFloat) -> Path {
        Path { path in
            guard let first = points.first, let last = points.last else { return }
            path.move(to: CGPoint(x: first.x, y: height))
            for point in points {
                path.addLine(to: point)
            }
            path.addLine(to: CGPoint(x: last.x, y: height))
            path.closeSubpath()
        }
    }
}

// MARK: - Top-Left Mini Performance HUD (FPS + CPU Temp, Non-Activating + Right-Click Menu)

struct OverlayMiniPillView: View {
    @EnvironmentObject private var telemetry: SystemTelemetryService

    var body: some View {
        MiniHUDContentView(fps: telemetry.miniFPS, cpuTemp: telemetry.miniCPUTemp)
            .equatable()
    }
}

private struct MiniHUDContentView: View, Equatable {
    let fps: Int
    let cpuTemp: Int

    var body: some View {
        let fpsTint = fps >= 55 ? Color(red: 0.24, green: 0.90, blue: 0.56) : (fps >= 30 ? .orange : .red)
        let tempColor = cpuTempColor(cpuTemp)

        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(fps)")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(fpsTint)
                Text("FPS")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.62))
            }

            Divider()
                .frame(height: 14)
                .overlay(Color.white.opacity(0.18))

            HStack(spacing: 5) {
                Circle()
                    .fill(tempColor)
                    .frame(width: 6.5, height: 6.5)
                    .shadow(color: tempColor.opacity(0.75), radius: 3)
                Text("CPU")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.62))
                Text("\(cpuTemp)°C")
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tempColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 176, height: 36)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(red: 0.06, green: 0.07, blue: 0.11).opacity(0.78))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.30), .white.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .environment(\.colorScheme, .dark)
    }

    private func cpuTempColor(_ celsius: Int) -> Color {
        if celsius >= 85 { return .red }
        if celsius >= 70 { return .orange }
        return Color(red: 0.24, green: 0.90, blue: 0.56)
    }
}
