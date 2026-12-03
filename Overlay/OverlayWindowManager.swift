//
//  OverlayWindowManager.swift
//
//  双形态窗口状态管理与全局快捷键引擎：
//  - 形态 A：右侧 Command Center Drawer（宽度 360pt，上下 24pt 安全边距，弹簧滑入/滑出）
//  - 形态 B：可自由拖拽并记忆位置的 Mini FPS Pill
//  - 全局快捷键：本地 + 全局 NSEvent / CGEventTap 监听，无辅助功能权限时静默兜底
//

import AppKit
import ApplicationServices
import Combine
import SwiftUI

@MainActor
final class OverlayWindowManager: ObservableObject {
    static let shared = OverlayWindowManager()

    @Published private(set) var isDrawerVisible = false
    @Published private(set) var isDrawerContentPresented = false
    @Published private(set) var isMiniPillVisible = false
    @Published private(set) var isAccessibilityTrusted = false

    private var drawerPanel: VestaOverlayPanel?
    private var pillPanel: VestaOverlayPanel?
    private var dismissWorkItem: DispatchWorkItem?

    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var outsideGlobalClickMonitor: Any?
    private var outsideLocalClickMonitor: Any?

    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var lastHotkeyTimestamp: TimeInterval = 0
    private var hiddenForCurrentGameSession = false

    private var cancellables: Set<AnyCancellable> = []
    private let settings = OverlaySettingsStore.shared
    private let telemetry = SystemTelemetryService.shared
    private let gameDetection = GameDetectionService.shared

    private let drawerCardWidth: CGFloat = 360
    private let drawerRightPadding: CGFloat = 16
    private let drawerVerticalMargin: CGFloat = 24
    private let pillSize = NSSize(width: 176, height: 36)
    private let miniHUDLeftMargin: CGFloat = 20
    private let miniHUDTopMargin: CGFloat = 16

    private init() {
        refreshAccessibilityStatus()
        bindSettings()
        installHotkeysIfNeeded()
        applyMiniHUDDisplayMode(settings.miniHUDDisplayMode)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshAccessibilityStatus()
                self.installHotkeysIfNeeded()
            }
        }
    }

    func refreshAccessibilityStatus() {
        let trusted = AXIsProcessTrusted()
        if isAccessibilityTrusted != trusted {
            isAccessibilityTrusted = trusted
        }
    }

    func openAccessibilitySettings() {
        refreshAccessibilityStatus()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func toggleDrawer() {
        if isDrawerVisible {
            hideDrawer()
        } else {
            showDrawer()
        }
    }

    func showDrawer() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        let screen = targetScreen()
        let panelWidth = drawerCardWidth + drawerRightPadding
        let panelHeight = max(460, screen.frame.height - drawerVerticalMargin * 2)
        let panelFrame = NSRect(
            x: screen.frame.maxX - panelWidth,
            y: screen.frame.minY + drawerVerticalMargin,
            width: panelWidth,
            height: panelHeight
        )

        let panel = ensureDrawerPanel(frame: panelFrame)
        panel.setFrame(panelFrame, display: true)
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()

        isDrawerVisible = true
        syncTelemetryState()
        installOutsideClickMonitors()

        isDrawerContentPresented = false
        DispatchQueue.main.async { [weak self] in
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                self?.isDrawerContentPresented = true
            }
        }
    }

    func hideDrawer() {
        guard isDrawerVisible else { return }
        removeOutsideClickMonitors()
        isDrawerVisible = false

        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            isDrawerContentPresented = false
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isDrawerVisible else { return }
            self.drawerPanel?.orderOut(nil)
            self.syncTelemetryState()
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: work)
    }

    func setMiniPillEnabled(_ enabled: Bool) {
        let targetMode: MiniHUDDisplayMode = enabled ? .alwaysOn : .off
        settings.setMiniHUDDisplayMode(targetMode)
    }

    func showMiniPill() {
        hiddenForCurrentGameSession = false
        let screen = targetScreen()
        let origin = resolvedPillOrigin(on: screen)
        let frame = NSRect(origin: origin, size: pillSize)
        let panel = ensurePillPanel(frame: frame)
        // 允许接收右键菜单而不抢占焦点（nonactivatingPanel + canBecomeKey = false）
        panel.ignoresMouseEvents = false
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        isMiniPillVisible = true
        syncTelemetryState()
    }

    func hideMiniPill() {
        pillPanel?.orderOut(nil)
        isMiniPillVisible = false
        syncTelemetryState()
    }

    /// 退至后台或隐藏时释放不可见的悬浮窗 HostingView 离屏缓存，待下次展示时按需重建。
    func releaseUnusedPanelsIfHidden() {
        if !isDrawerVisible, let panel = drawerPanel {
            panel.orderOut(nil)
            panel.contentView = nil
            drawerPanel = nil
        }
        if !isMiniPillVisible, let panel = pillPanel {
            panel.orderOut(nil)
            panel.contentView = nil
            pillPanel = nil
        }
    }

    /// 仅本次隐藏：立刻隐藏小悬浮框并释放遥测定时器，不把模式永久改为「关闭」。
    func hideMiniPillForCurrentSession() {
        hiddenForCurrentGameSession = true
        hideMiniPill()
    }

    func applyMiniHUDDisplayMode(_ mode: MiniHUDDisplayMode) {
        hiddenForCurrentGameSession = false
        switch mode {
        case .auto:
            gameDetection.setMonitoring(true)
            if gameDetection.isPlayingGame {
                showMiniPill()
            } else {
                hideMiniPill()
            }
        case .alwaysOn:
            // 始终显示模式无需 1.5s 进程轮询，降低后台内存与 CPU 开销
            gameDetection.setMonitoring(false)
            showMiniPill()
        case .off:
            gameDetection.setMonitoring(false)
            hideMiniPill()
        }
    }

    func shutdown() {
        removeHotkeys()
        removeOutsideClickMonitors()
        gameDetection.stop()
        telemetry.stop()
        settings.releaseAssertions()
        drawerPanel?.orderOut(nil)
        pillPanel?.orderOut(nil)
    }

    // MARK: - Private Setup & Binding

    private func bindSettings() {
        settings.$isGlobalHotkeyEnabled
            .dropFirst()
            .sink { [weak self] _ in
                self?.installHotkeysIfNeeded()
            }
            .store(in: &cancellables)

        settings.$hotkeyPreset
            .dropFirst()
            .sink { [weak self] _ in
                self?.installHotkeysIfNeeded()
            }
            .store(in: &cancellables)

        settings.$miniHUDDisplayMode
            .dropFirst()
            .sink { [weak self] mode in
                self?.applyMiniHUDDisplayMode(mode)
            }
            .store(in: &cancellables)

        gameDetection.$isPlayingGame
            .dropFirst()
            .sink { [weak self] playing in
                guard let self, self.settings.miniHUDDisplayMode == .auto else { return }
                if playing {
                    if !self.hiddenForCurrentGameSession {
                        self.showMiniPill()
                    }
                } else {
                    self.hiddenForCurrentGameSession = false
                    self.hideMiniPill()
                }
            }
            .store(in: &cancellables)
    }

    private func syncTelemetryState() {
        if isDrawerVisible {
            telemetry.setSamplingMode(.full)
        } else if isMiniPillVisible {
            telemetry.setSamplingMode(.minimal)
        } else {
            telemetry.setSamplingMode(.stopped)
        }
    }

    private func ensureDrawerPanel(frame: NSRect) -> VestaOverlayPanel {
        if let existing = drawerPanel {
            return existing
        }
        let panel = VestaOverlayPanel(contentRect: frame)
        panel.hasShadow = false
        let rootView = OverlayDrawerHostView()
            .environmentObject(LanguageManager.shared)
            .environmentObject(self)
            .environmentObject(settings)
            .environmentObject(telemetry)
        let hosting = OverlayHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        drawerPanel = panel
        return panel
    }

    private func ensurePillPanel(frame: NSRect) -> VestaOverlayPanel {
        if let existing = pillPanel {
            return existing
        }
        let panel = VestaOverlayPanel(contentRect: frame)
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        let rootView = OverlayMiniPillView()
            .environmentObject(telemetry)
        let hosting = MiniHUDHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.onHideForNow = { [weak self] in
            self?.hideMiniPillForCurrentSession()
        }
        hosting.onTurnOffHUD = { [weak self] in
            self?.settings.setMiniHUDDisplayMode(.off)
        }
        hosting.onOpenSettings = {
            NotificationCenter.default.post(name: .vestaOpenOverlaySettings, object: nil)
        }
        panel.contentView = hosting
        pillPanel = panel
        return panel
    }

    private func targetScreen() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        if let hovered = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return hovered
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    private func resolvedPillOrigin(on screen: NSScreen) -> CGPoint {
        let topLeftOrigin = CGPoint(
            x: screen.frame.minX + miniHUDLeftMargin,
            y: screen.frame.maxY - pillSize.height - miniHUDTopMargin
        )
        return clampedOrigin(topLeftOrigin, size: pillSize, on: screen)
    }

    private func clampedOrigin(_ origin: CGPoint, size: NSSize, on screen: NSScreen) -> CGPoint {
        let margin: CGFloat = 12
        let minX = screen.frame.minX + margin
        let maxX = max(minX, screen.frame.maxX - size.width - margin)
        let minY = screen.frame.minY + margin
        let maxY = max(minY, screen.frame.maxY - size.height - margin)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    // MARK: - Hotkeys (Local + Global + Optional CGEventTap)

    private func installHotkeysIfNeeded() {
        removeHotkeys()
        guard settings.isGlobalHotkeyEnabled else { return }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.handleKeyEvent(event) {
                return nil
            }
            return event
        }

        if isAccessibilityTrusted, installCGEventTap() {
            return
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                _ = self?.handleKeyEvent(event)
            }
        }
    }

    private func removeHotkeys() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let source = eventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            eventTapRunLoopSource = nil
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
        }
    }

    private func installCGEventTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard type == .keyDown, let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let manager = Unmanaged<OverlayWindowManager>.fromOpaque(refcon).takeUnretainedValue()
                let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                let flags = OverlayWindowManager.modifierFlags(from: event.flags)
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if isRepeat {
                    return Unmanaged.passUnretained(event)
                }
                let matched = MainActor.assumeIsolated {
                    manager.matchesConfiguredShortcut(keyCode: keyCode, modifiers: flags)
                }
                if matched {
                    DispatchQueue.main.async {
                        manager.triggerHotkeyToggle()
                    }
                    return nil
                }
                if keyCode == 53 {
                    let drawerOpen = MainActor.assumeIsolated { manager.isDrawerVisible }
                    if drawerOpen {
                        DispatchQueue.main.async {
                            manager.hideDrawer()
                        }
                        return nil
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapRunLoopSource = source
        return true
    }

    nonisolated private static func modifierFlags(from cgFlags: CGEventFlags) -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if cgFlags.contains(.maskCommand) { result.insert(.command) }
        if cgFlags.contains(.maskAlternate) { result.insert(.option) }
        if cgFlags.contains(.maskControl) { result.insert(.control) }
        if cgFlags.contains(.maskShift) { result.insert(.shift) }
        return result
    }

    private func matchesConfiguredShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        settings.hotkeyPreset.matches(keyCode: keyCode, modifiers: modifiers)
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        if event.isARepeat { return false }
        if event.keyCode == 53, isDrawerVisible {
            hideDrawer()
            return true
        }
        if matchesConfiguredShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            triggerHotkeyToggle()
            return true
        }
        return false
    }

    private func triggerHotkeyToggle() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHotkeyTimestamp > 0.18 else { return }
        lastHotkeyTimestamp = now
        toggleDrawer()
    }

    // MARK: - Outside Click Dismissal

    private func installOutsideClickMonitors() {
        removeOutsideClickMonitors()
        outsideGlobalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.dismissIfClickOutsidePanels()
            }
        }
        outsideLocalClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            let location = NSEvent.mouseLocation
            if self.isPointOutsideOverlay(location) {
                self.hideDrawer()
            }
            return event
        }
    }

    private func removeOutsideClickMonitors() {
        if let outsideGlobalClickMonitor {
            NSEvent.removeMonitor(outsideGlobalClickMonitor)
            self.outsideGlobalClickMonitor = nil
        }
        if let outsideLocalClickMonitor {
            NSEvent.removeMonitor(outsideLocalClickMonitor)
            self.outsideLocalClickMonitor = nil
        }
    }

    private func dismissIfClickOutsidePanels() {
        guard isDrawerVisible else { return }
        if isPointOutsideOverlay(NSEvent.mouseLocation) {
            hideDrawer()
        }
    }

    private func isPointOutsideOverlay(_ screenPoint: CGPoint) -> Bool {
        if let drawerFrame = drawerPanel?.frame, drawerFrame.contains(screenPoint) {
            return false
        }
        if isMiniPillVisible, let pillFrame = pillPanel?.frame, pillFrame.contains(screenPoint) {
            return false
        }
        return true
    }
}
