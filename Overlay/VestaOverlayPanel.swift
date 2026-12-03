//
//  VestaOverlayPanel.swift
//
//  不抢占全屏游戏焦点的非激活透明浮窗基类，以及支持右键关闭菜单的 Mini HUD 容器视图。
//

import AppKit
import SwiftUI

final class VestaOverlayPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        configureOverlayBehavior()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func configureOverlayBehavior() {
        level = .screenSaver
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        isMovableByWindowBackground = false
        animationBehavior = .none
    }
}

/// 允许在非激活浮窗内直接响应首次点击，无需先激活 Vesta 主窗口。
class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// 左上角迷你性能悬浮框专用宿主视图：响应右键弹出原生关闭菜单，不抢占游戏焦点。
final class MiniHUDHostingView<Content: View>: OverlayHostingView<Content> {
    var onHideForNow: (() -> Void)?
    var onTurnOffHUD: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        let menu = buildContextMenu()
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        buildContextMenu()
    }

    private func buildContextMenu() -> NSMenu {
        let isChinese = L10n.savedLanguage() == .chinese
        let menu = NSMenu(title: "Vesta Mini HUD")

        let header = NSMenuItem(
            title: isChinese ? "Vesta 性能悬浮框" : "Vesta Mini HUD",
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: isChinese ? "仅本次隐藏" : "Hide for Now",
            action: #selector(handleHideForNow),
            keyEquivalent: ""
        )
        hideItem.target = self
        menu.addItem(hideItem)

        let closeItem = NSMenuItem(
            title: isChinese ? "关闭悬浮框" : "Turn Off HUD",
            action: #selector(handleTurnOffHUD),
            keyEquivalent: ""
        )
        closeItem.target = self
        menu.addItem(closeItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: isChinese ? "悬浮窗设置…" : "Overlay Settings…",
            action: #selector(handleOpenSettings),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        return menu
    }

    @objc private func handleHideForNow() {
        onHideForNow?()
    }

    @objc private func handleTurnOffHUD() {
        onTurnOffHUD?()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings?()
    }
}
