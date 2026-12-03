//
//  EngineManagerHubView.swift
//
//  偏好设置 -> 引擎管理 商业级主界面：
//  1. 顶部当前生效默认引擎总览（Wine / DX11 DXMT-DXVK / DX12 D3DMetal）+ 一键扫描与手动导入
//  2. 本机已探测引擎列表（CrossOver 免下载复用、Apple GPTK、Vesta 托管、Whisky、手动导入）
//  3. 开源底层组件一键安装中心（实时进度条 + MB/s 速率 + 取消 + 卸载 + D3DMetal 本机挂载）
//  4. 单游戏独立引擎覆盖配置
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EngineManagerHubView: View {
    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var installer = EngineInstallerService.shared

    let onEnginesChanged: () -> Void

    @State private var detectedEngines: [DetectedEngine] = []
    @State private var activeDefaults: ActiveEngineDefaults = EngineSelectionStore.currentDefaults()
    @State private var isScanning = false
    @State private var statusBanner: String = ""
    @State private var selectedGameID: WindowsApp.ID = WindowsApp.samples.first(where: { $0.kind == .game })?.id ?? UUID()

    private var isZH: Bool { language.currentLanguage == .chinese }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                activeSummaryCard
                detectedEnginesSection
                oneClickInstallSection
                perGameOverrideCard

                if !statusBanner.isEmpty || !installer.lastActionMessage.isEmpty {
                    let msg = !statusBanner.isEmpty ? statusBanner : installer.lastActionMessage
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            await performScan()
            installer.refreshRemoteCatalogInfo()
        }
    }

    // MARK: - 1. 顶部当前生效引擎总览卡片

    private var activeSummaryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(isZH ? "当前默认运行引擎配置" : "Active Default Engine Stack")
                        .font(.headline)
                    Text(isZH ? "启动 Windows 游戏时将自动注入以下底层运行时与图形转换层。" : "These runtimes and graphics layers are automatically applied when launching games.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    Task { await performScan() }
                } label: {
                    HStack(spacing: 5) {
                        if isScanning {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(isZH ? "重新扫描本机引擎" : "Rescan Local Engines")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isScanning)

                Button {
                    manualImportEngine()
                } label: {
                    Label(isZH ? "手动导入…" : "Import…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            HStack(spacing: 12) {
                summaryTile(
                    icon: "cpu.fill",
                    title: isZH ? "Wine 核心运行时" : "Wine Runtime",
                    value: displayNameForActive(category: .wine, path: activeDefaults.winePath),
                    isReady: !activeDefaults.winePath.isEmpty && FileManager.default.fileExists(atPath: activeDefaults.winePath),
                    tint: .blue
                )

                summaryTile(
                    icon: "sparkles",
                    title: isZH ? "DX11 转换层" : "DX11 Backend",
                    value: activeDefaults.dx11Backend == "dxvk"
                        ? displayNameForActive(category: .dxvk, path: activeDefaults.dxvkPath)
                        : displayNameForActive(category: .dxmt, path: activeDefaults.dxmtPath),
                    isReady: activeDefaults.dx11Backend == "dxvk"
                        ? (!activeDefaults.dxvkPath.isEmpty && FileManager.default.fileExists(atPath: activeDefaults.dxvkPath))
                        : (!activeDefaults.dxmtPath.isEmpty && FileManager.default.fileExists(atPath: activeDefaults.dxmtPath)),
                    tint: .purple
                )

                summaryTile(
                    icon: "bolt.shield.fill",
                    title: isZH ? "DX12 核心 (D3DMetal)" : "DX12 Core (D3DMetal)",
                    value: displayNameForActive(category: .d3dmetal, path: activeDefaults.d3dMetalPath),
                    isReady: !activeDefaults.d3dMetalPath.isEmpty && FileManager.default.fileExists(atPath: activeDefaults.d3dMetalPath),
                    tint: .orange
                )
            }

            HStack(spacing: 10) {
                Text(isZH ? "默认 DX11 优先后端：" : "Preferred DX11 Backend:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { activeDefaults.dx11Backend },
                    set: { newVal in
                        EngineSelectionStore.setDX11Backend(newVal)
                        activeDefaults = EngineSelectionStore.currentDefaults()
                        statusBanner = isZH
                            ? "已切换默认 DX11 图形后端为 \(newVal.uppercased())"
                            : "Switched default DX11 backend to \(newVal.uppercased())"
                    }
                )) {
                    Text("DXMT (Metal 原生推荐)").tag("dxmt")
                    Text("DXVK (Vulkan 兼容)").tag("dxvk")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func summaryTile(icon: String, title: String, value: String, isReady: Bool, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Circle()
                    .fill(isReady ? Color.green : Color.orange.opacity(0.75))
                    .frame(width: 7, height: 7)
            }
            Text(value)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 2. 本机已探测引擎列表

    private var detectedEnginesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(isZH ? "本机已探测可用引擎（\(detectedEngines.count)）" : "Detected Local Engines (\(detectedEngines.count))")
                    .font(.headline)
                Spacer()
                Text(isZH ? "自动识别 CrossOver / GPTK / Whisky / Vesta 内置组件" : "Auto-detects CrossOver, GPTK, Whisky & Vesta components")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if detectedEngines.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(isZH ? "未在本机发现已安装的底层引擎，请在下方一键安装推荐开源引擎，或点击右上角手动导入。" : "No local engines detected. Install recommended open-source engines below or import manually.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                ForEach(detectedEngines) { engine in
                    detectedEngineRow(engine)
                }
            }
        }
    }

    private func detectedEngineRow(_ engine: DetectedEngine) -> some View {
        let isDefault = isCurrentDefault(engine)
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: iconName(for: engine.category))
                .font(.title3)
                .foregroundStyle(tintColor(for: engine.category))
                .frame(width: 34, height: 34)
                .background(tintColor(for: engine.category).opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(engine.name)
                        .font(.callout.weight(.semibold))

                    Text(engine.version)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())

                    Text(engine.origin.localizedBadge(language.currentLanguage))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(engine.origin == .crossover ? Color.green : Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (engine.origin == .crossover ? Color.green : Color.accentColor).opacity(0.12),
                            in: Capsule()
                        )
                }

                HStack(spacing: 6) {
                    Text(engine.executableOrLibPath)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if engine.hasD3DMetal {
                        miniTag("D3DMetal")
                    }
                    if engine.hasDXMT {
                        miniTag("DXMT")
                    }
                    if engine.hasDXVK {
                        miniTag("DXVK")
                    }
                }
            }

            Spacer(minLength: 8)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: engine.rootPath)])
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help(isZH ? "在访达中显示" : "Reveal in Finder")

            if isDefault {
                Label(isZH ? "当前默认" : "Default", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.green.opacity(0.12), in: Capsule())
            } else {
                Button(isZH ? "设为默认引擎" : "Set Default") {
                    EngineSelectionStore.setDefault(engine: engine)
                    activeDefaults = EngineSelectionStore.currentDefaults()
                    statusBanner = isZH
                        ? "已将「\(engine.name)」设为默认 \(engine.category.localizedTitle(.chinese))"
                        : "Set \(engine.name) as default \(engine.category.localizedTitle(.english))"
                    onEnginesChanged()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isDefault ? Color.green.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func miniTag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    // MARK: - 3. 开源底层组件一键安装中心

    private var oneClickInstallSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(isZH ? "开源底层组件一键安装中心" : "One-Click Open-Source Engine Installer")
                    .font(.headline)
                Spacer()
                Text(isZH ? "自动解压 · 清除隔离属性 · 写入版本清单" : "Auto-extract · Clear quarantine · Versioned")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(EngineCatalogItem.catalog) { item in
                catalogItemCard(item)
            }
        }
    }

    private func catalogItemCard(_ item: EngineCatalogItem) -> some View {
        let prog = installer.progress(for: item.id)
        let remote = installer.remoteInfoByID[item.id]
        let managedDir = EngineSelectionStore.enginesRoot.appendingPathComponent(item.folderName, isDirectory: true)
        let isManagedInstalled = FileManager.default.fileExists(atPath: managedDir.path)
        let matchingDetected = detectedEngines.first(where: { $0.category == item.category })

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: iconName(for: item.category))
                    .font(.title3)
                    .foregroundStyle(tintColor(for: item.category))
                    .frame(width: 34, height: 34)
                    .background(tintColor(for: item.category).opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(item.localizedTitle(language.currentLanguage))
                            .font(.callout.weight(.semibold))

                        if let remote {
                            Text(remote.tagName)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                .foregroundStyle(Color.accentColor)

                            Text(ByteCountFormatter.string(fromByteCount: remote.assetSizeBytes, countStyle: .file))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(item.estimatedSizeText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if matchingDetected != nil {
                            Label(isZH ? "已就绪" : "Ready", systemImage: "checkmark.seal.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                    }

                    Text(item.localizedSubtitle(language.currentLanguage))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                actionButtons(for: item, progress: prog, isManagedInstalled: isManagedInstalled, matchingDetected: matchingDetected)
            }

            if prog.phase.isBusy {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: prog.fraction, total: 1.0)
                        .progressViewStyle(.linear)

                    HStack {
                        Text(phaseDescription(prog))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if prog.phase == .downloading {
                            let speedMB = prog.bytesPerSecond / (1024 * 1024)
                            let doneStr = ByteCountFormatter.string(fromByteCount: prog.downloadedBytes, countStyle: .file)
                            let totalStr = prog.totalBytes > 0
                                ? ByteCountFormatter.string(fromByteCount: prog.totalBytes, countStyle: .file)
                                : "--"
                            Text(String(format: "%.0f%%  ·  %@ / %@  ·  %.1f MB/s", prog.fraction * 100, doneStr, totalStr, speedMB))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else if case .failed(let message) = prog.phase {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func actionButtons(
        for item: EngineCatalogItem,
        progress: EngineInstallProgress,
        isManagedInstalled: Bool,
        matchingDetected: DetectedEngine?
    ) -> some View {
        if progress.phase.isBusy {
            Button(isZH ? "取消" : "Cancel", role: .destructive) {
                installer.cancelInstall(id: item.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if item.requiresLocalOrManualImport {
            HStack(spacing: 8) {
                if let localSource = detectedEngines.first(where: { $0.category == .d3dmetal && $0.origin != .vestaManaged }) {
                    Button(isZH ? "复用本机 D3DMetal" : "Reuse Local") {
                        installer.mountLocalD3DMetal(from: URL(fileURLWithPath: localSource.rootPath)) { result in
                            if case .success = result {
                                Task { await performScan() }
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                Button(isZH ? "导入 .dmg / 目录" : "Import .dmg / Folder") {
                    importD3DMetalManually()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if isManagedInstalled {
                    Button(role: .destructive) {
                        installer.uninstall(folderName: item.folderName) {
                            Task { await performScan() }
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(isZH ? "卸载 Vesta 托管副本" : "Uninstall Vesta Copy")
                }
            }
        } else {
            HStack(spacing: 8) {
                Button(isManagedInstalled ? (isZH ? "更新 / 重装" : "Reinstall") : (isZH ? "一键安装" : "Install")) {
                    installer.startInstall(item: item) {
                        Task { await performScan() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if isManagedInstalled {
                    Button(isZH ? "卸载" : "Uninstall", role: .destructive) {
                        installer.uninstall(folderName: item.folderName) {
                            Task { await performScan() }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if let detected = matchingDetected, !isCurrentDefault(detected) {
                    Button(isZH ? "设为默认" : "Use") {
                        EngineSelectionStore.setDefault(engine: detected)
                        activeDefaults = EngineSelectionStore.currentDefaults()
                        onEnginesChanged()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 4. 单游戏独立引擎覆盖

    private var perGameOverrideCard: some View {
        let wineEngines = detectedEngines.filter { $0.category == .wine }
        return VStack(alignment: .leading, spacing: 10) {
            Text(isZH ? "单游戏独立 Wine 引擎指定" : "Per-Game Wine Engine Override")
                .font(.headline)
            Text(isZH ? "默认情况下所有游戏都会跟随上方全局默认 Wine 引擎；你也可以为特定游戏指定独立版本。" : "Games use the global default Wine runtime unless overridden below.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Picker(language.text(.engineForGame), selection: $selectedGameID) {
                    ForEach(WindowsApp.samples.filter { $0.kind == .game }) { app in
                        Text(app.localizedName(language.currentLanguage)).tag(app.id)
                    }
                }
                .frame(maxWidth: 260)

                Picker(language.text(.engineUse), selection: Binding(
                    get: { EngineDesk.path(for: selectedGameID) ?? "" },
                    set: { EngineDesk.setOverride($0.isEmpty ? nil : $0, for: selectedGameID) }
                )) {
                    Text(language.text(.engineFollow)).tag("")
                    ForEach(wineEngines) { engine in
                        Text("\(engine.name) (\(engine.version))").tag(engine.executableOrLibPath)
                    }
                }
                .frame(maxWidth: 300)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    // MARK: - Helpers & Actions

    private func performScan() async {
        isScanning = true
        let scanned = await Task.detached(priority: .utility) {
            LocalEngineScannerService.scanAll()
        }.value
        detectedEngines = scanned
        activeDefaults = EngineSelectionStore.currentDefaults()
        isScanning = false
        onEnginesChanged()
    }

    private func manualImportEngine() {
        let panel = NSOpenPanel()
        panel.title = isZH ? "选择引擎目录、wine 可执行文件或 D3DMetal.dmg" : "Select Engine Directory, wine Binary, or D3DMetal.dmg"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let lower = url.lastPathComponent.lowercased()
        if lower.hasSuffix(".dmg") || lower.contains("d3dmetal") {
            installer.mountLocalD3DMetal(from: url) { result in
                switch result {
                case .success(let ver):
                    statusBanner = isZH ? "已导入 Apple D3DMetal (\(ver))" : "Imported Apple D3DMetal (\(ver))"
                    Task { await performScan() }
                case .failure(let err):
                    statusBanner = err.localizedDescription
                }
            }
            return
        }

        EngineSelectionStore.addManualImportPath(url.path)
        if FileManager.default.isExecutableFile(atPath: url.path) && !url.hasDirectoryPath {
            WineLocator.remember(url.path)
        }
        statusBanner = isZH ? "已添加手动引擎路径：\(url.lastPathComponent)" : "Added manual engine path: \(url.lastPathComponent)"
        Task { await performScan() }
    }

    private func importD3DMetalManually() {
        let panel = NSOpenPanel()
        panel.title = isZH ? "选择 Apple Game Porting Toolkit .dmg 或 D3DMetal.framework 目录" : "Select Apple GPTK .dmg or D3DMetal.framework"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.diskImage, .folder, .framework]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        installer.mountLocalD3DMetal(from: url) { result in
            switch result {
            case .success(let ver):
                statusBanner = isZH ? "Apple D3DMetal (\(ver)) 导入成功" : "Apple D3DMetal (\(ver)) imported"
                Task { await performScan() }
            case .failure(let err):
                statusBanner = err.localizedDescription
            }
        }
    }

    private func isCurrentDefault(_ engine: DetectedEngine) -> Bool {
        switch engine.category {
        case .wine:
            return activeDefaults.winePath == engine.executableOrLibPath
        case .dxmt:
            return activeDefaults.dxmtPath == engine.rootPath
        case .dxvk:
            return activeDefaults.dxvkPath == engine.rootPath
        case .d3dmetal:
            return activeDefaults.d3dMetalPath == engine.rootPath
        }
    }

    private func displayNameForActive(category: EngineCategory, path: String) -> String {
        guard !path.isEmpty else {
            return isZH ? "未配置" : "Not Configured"
        }
        if let matched = detectedEngines.first(where: {
            $0.category == category && ($0.executableOrLibPath == path || $0.rootPath == path)
        }) {
            return "\(matched.name) (\(matched.version))"
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func iconName(for category: EngineCategory) -> String {
        switch category {
        case .wine: return "cpu.fill"
        case .dxmt: return "sparkles"
        case .dxvk: return "cube.transparent.fill"
        case .d3dmetal: return "bolt.shield.fill"
        }
    }

    private func tintColor(for category: EngineCategory) -> Color {
        switch category {
        case .wine: return .blue
        case .dxmt: return .purple
        case .dxvk: return .teal
        case .d3dmetal: return .orange
        }
    }

    private func phaseDescription(_ progress: EngineInstallProgress) -> String {
        switch progress.phase {
        case .fetchingRelease:
            return isZH ? "正在查询 GitHub 最新发行版…" : "Checking latest GitHub release…"
        case .downloading:
            return isZH ? "正在下载引擎安装包…" : "Downloading engine package…"
        case .extracting:
            return isZH ? "正在解压并清理隔离属性…" : "Extracting and removing quarantine…"
        case .configuring:
            return isZH ? "正在配置可执行权限与版本清单…" : "Configuring permissions and manifest…"
        default:
            return ""
        }
    }
}
