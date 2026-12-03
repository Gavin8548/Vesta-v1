//
//  SaveTimeMachineCard.swift
//
//  游戏详情页中的「存档时光机（Save Time Machine）」原生液态玻璃卡片。
//

import AppKit
import SwiftUI

struct SaveTimeMachineCard: View {
    let program: WindowsApp

    @EnvironmentObject private var language: LanguageManager
    @AppStorage(SaveSnapshotManager.autoBeforeLaunchKey) private var autoBackupBeforeLaunch = true

    @State private var boundPath: String?
    @State private var stats: SaveDirectoryStats?
    @State private var candidates: [SaveCandidate] = []
    @State private var snapshots: [SaveSnapshotRecord] = []

    @State private var isScanning = false
    @State private var isBusy = false
    @State private var statusBanner: String?
    @State private var isErrorBanner = false

    @State private var snapshotToRestore: SaveSnapshotRecord?
    @State private var editingNoteRecord: SaveSnapshotRecord?
    @State private var draftNote = ""

    private var isChinese: Bool {
        language.currentLanguage == .chinese
    }

    private var gameKey: String {
        GameStorageKey.key(for: program)
    }

    private var gameTitle: String {
        program.localizedName(language.currentLanguage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            boundDirectorySection
            if !candidates.isEmpty {
                candidateSuggestionsRow
            }
            if let statusBanner {
                feedbackBanner(statusBanner, isError: isErrorBanner)
            }
            timelineSection
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaGlass(cornerRadius: 18)
        .task(id: program.id) {
            await loadInitialState()
        }
        .alert(
            isChinese ? "确认恢复此历史存档？" : "Restore This Snapshot?",
            isPresented: Binding(
                get: { snapshotToRestore != nil },
                set: { if !$0 { snapshotToRestore = nil } }
            )
        ) {
            Button(isChinese ? "取消" : "Cancel", role: .cancel) {
                snapshotToRestore = nil
            }
            Button(isChinese ? "自动保护并恢复" : "Auto-Guard & Restore", role: .destructive) {
                if let target = snapshotToRestore {
                    snapshotToRestore = nil
                    restore(target)
                }
            }
        } message: {
            Text(isChinese
                 ? "覆盖前将强制对当前最新存档自动创建一份「恢复前备份」快照，防止误操作丢失最新进度。"
                 : "A safety [Pre-Restore] snapshot of your current save will be created automatically before restoring.")
        }
        .sheet(item: $editingNoteRecord) { record in
            editNoteSheet(record)
        }
    }

    // MARK: - Subviews

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.blue, .indigo],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 34, height: 34)
                Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(isChinese ? "游戏存档时光机" : "Save Time Machine")
                    .font(.headline)
                Text(isChinese ? "无损快照备份 · 防误覆盖安全回滚" : "Lossless ditto snapshots · Safe atomic rollback")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Toggle(isChinese ? "启动前自动保护" : "Auto-Guard on Launch", isOn: $autoBackupBeforeLaunch)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private var boundDirectorySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let boundPath {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: stats?.exists == true ? "folder.fill.badge.gearshape" : "exclamationmark.triangle.fill")
                            .foregroundStyle(stats?.exists == true ? .blue : .orange)
                        Text(boundPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }

                    if let stats, stats.exists {
                        HStack(spacing: 14) {
                            Label(BackupManager.sizeText(stats.byteCount), systemImage: "internaldrive")
                                .monospacedDigit()
                            Label(isChinese ? "\(stats.fileCount) 个文件" : "\(stats.fileCount) files", systemImage: "doc.on.doc")
                                .monospacedDigit()
                            if let mod = stats.lastModified {
                                Label(relativeDateText(mod), systemImage: "clock")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text(isChinese ? "该存档路径当前不存在，请先运行一次游戏生成存档或重新指定路径。" : "Folder not found yet. Launch the game once or choose another folder.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                Text(isScanning
                     ? (isChinese ? "正在扫描容器与本机高概率存档目录…" : "Scanning container and local save directories…")
                     : (isChinese ? "尚未锁定此游戏的存档文件夹，可自动扫描或手动指定。" : "No save folder bound yet. Scan automatically or choose manually."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button {
                    createManualSnapshot()
                } label: {
                    HStack(spacing: 6) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "camera.aperture")
                        }
                        Text(isChinese ? "立即创建快照" : "Create Snapshot")
                            .font(.callout.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || boundPath == nil || stats?.exists != true)

                Button {
                    rescanCandidates()
                } label: {
                    Label(isChinese ? "智能扫描" : "Auto Scan", systemImage: "magnifyingglass")
                }
                .disabled(isScanning || isBusy)

                Button {
                    chooseSaveFolderManually()
                } label: {
                    Label(isChinese ? "手动指定…" : "Choose…", systemImage: "folder.badge.plus")
                }
                .disabled(isBusy)

                if let boundPath, stats?.exists == true {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: boundPath)])
                    } label: {
                        Label(isChinese ? "访达中打开" : "Reveal", systemImage: "arrow.up.forward.square")
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var candidateSuggestionsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(isChinese ? "智能匹配候选目录（点击切换绑定）" : "Top Detected Save Candidates")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(candidates.prefix(3)) { candidate in
                        let isSelected = boundPath == candidate.path
                        Button {
                            bindSavePath(candidate.path)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "folder")
                                    .foregroundStyle(isSelected ? .white : .blue)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(candidate.folderName)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(candidate.sourceCategory) · \(BackupManager.sizeText(candidate.byteCount))")
                                        .font(.caption2)
                                        .monospacedDigit()
                                        .opacity(0.8)
                                }
                            }
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.blue : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var timelineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isChinese ? "历史快照时间线" : "Snapshot Timeline")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(isChinese ? "共 \(snapshots.count) 份" : "\(snapshots.count) snapshots")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if snapshots.isEmpty {
                Text(isChinese ? "暂无历史快照。点击「立即创建快照」或在启动游戏时自动生成保护点。" : "No snapshots yet. Create one manually or enable Auto-Guard on launch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(snapshots) { record in
                        snapshotRow(record)
                    }
                }
            }
        }
    }

    private func snapshotRow(_ record: SaveSnapshotRecord) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(record.kind.localizedBadge(language.currentLanguage))
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badgeColor(record.kind).opacity(0.16), in: Capsule())
                        .foregroundStyle(badgeColor(record.kind))

                    Text(relativeDateText(record.createdAt))
                        .font(.caption.weight(.semibold))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(exactDateText(record.createdAt))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Text(BackupManager.sizeText(record.compressedBytes))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text(isChinese ? "\(record.fileCount) 个文件" : "\(record.fileCount) files")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    Button {
                        draftNote = record.note
                        editingNoteRecord = record
                    } label: {
                        Label(
                            record.note.isEmpty ? (isChinese ? "添加备注" : "Add Note") : record.note,
                            systemImage: "pencil"
                        )
                        .font(.caption2)
                        .foregroundStyle(record.note.isEmpty ? Color.secondary : Color.primary)
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 6)

            Button(isChinese ? "恢复" : "Restore") {
                snapshotToRestore = record
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(isBusy)

            Button {
                exportSnapshot(record)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .controlSize(.small)
            .help(isChinese ? "导出到桌面" : "Export to Desktop")
            .disabled(isBusy)

            Button(role: .destructive) {
                deleteSnapshot(record)
            } label: {
                Image(systemName: "trash")
            }
            .controlSize(.small)
            .help(isChinese ? "删除此快照" : "Delete Snapshot")
            .disabled(isBusy)
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.7)
        )
    }

    private func editNoteSheet(_ record: SaveSnapshotRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isChinese ? "编辑快照备注" : "Edit Snapshot Note")
                .font(.headline)
            TextField(isChinese ? "例如：通关第二章 Boss 前" : "e.g., Before Chapter 2 Boss", text: $draftNote)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(isChinese ? "取消" : "Cancel") {
                    editingNoteRecord = nil
                }
                Button(isChinese ? "保存" : "Save") {
                    let key = gameKey
                    let note = draftNote
                    editingNoteRecord = nil
                    Task.detached(priority: .utility) {
                        SaveSnapshotManager.updateNote(snapshotID: record.id, gameKey: key, note: note)
                        let updated = SaveSnapshotManager.loadSnapshots(gameKey: key)
                        await MainActor.run {
                            snapshots = updated
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func feedbackBanner(_ text: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .red : .green)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(isError ? .red : .primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isError ? Color.red : Color.green).opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - Actions

    private func loadInitialState() async {
        let key = gameKey
        let saved = await Task.detached(priority: .utility) {
            GameSavePathStore.savedPath(for: key)
        }.value
        let loadedSnapshots = await Task.detached(priority: .utility) {
            SaveSnapshotManager.loadSnapshots(gameKey: key)
        }.value

        snapshots = loadedSnapshots
        if let saved {
            boundPath = saved
            stats = await Task.detached(priority: .utility) {
                GameSaveScannerService.inspectDirectory(at: saved)
            }.value
        } else {
            boundPath = nil
            stats = nil
            rescanCandidates()
        }
    }

    private func rescanCandidates() {
        guard !isScanning else { return }
        isScanning = true
        let name = program.name
        let publisher = program.publisher
        let steamID = program.steamAppID
        let platform = program.platform
        let bottle = program.bottle
        let installPath = program.exePath
        let key = gameKey

        Task {
            let found = await Task.detached(priority: .utility) {
                GameSaveScannerService.scanCandidates(
                    gameName: name,
                    publisher: publisher,
                    steamAppID: steamID,
                    platform: platform,
                    bottleName: bottle,
                    installPath: installPath
                )
            }.value
            candidates = found
            if boundPath == nil, let top = found.first {
                GameSavePathStore.savePath(top.path, for: key)
                boundPath = top.path
                stats = SaveDirectoryStats(
                    path: top.path,
                    exists: true,
                    byteCount: top.byteCount,
                    fileCount: top.fileCount,
                    lastModified: top.lastModified
                )
            }
            isScanning = false
        }
    }

    private func bindSavePath(_ path: String) {
        let key = gameKey
        boundPath = path
        GameSavePathStore.savePath(path, for: key)
        Task {
            stats = await Task.detached(priority: .utility) {
                GameSaveScannerService.inspectDirectory(at: path)
            }.value
        }
    }

    private func chooseSaveFolderManually() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = isChinese ? "绑定存档文件夹" : "Bind Save Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        bindSavePath(url.path)
        setStatus(isChinese ? "已绑定存档目录：\(url.lastPathComponent)" : "Bound save folder: \(url.lastPathComponent)", isError: false)
    }

    private func createManualSnapshot() {
        guard !isBusy, let path = boundPath else { return }
        isBusy = true
        let key = gameKey
        let title = gameTitle
        Task {
            do {
                let created = try await Task.detached(priority: .userInitiated) {
                    try SaveSnapshotManager.createSnapshot(
                        gameKey: key,
                        gameTitle: title,
                        sourcePath: path,
                        kind: .manual
                    )
                }.value
                snapshots = await Task.detached(priority: .utility) {
                    SaveSnapshotManager.loadSnapshots(gameKey: key)
                }.value
                setStatus(
                    isChinese ? "已创建手动快照（\(BackupManager.sizeText(created.compressedBytes))）" : "Manual snapshot created (\(BackupManager.sizeText(created.compressedBytes)))",
                    isError: false
                )
            } catch {
                setStatus(error.localizedDescription, isError: true)
            }
            isBusy = false
        }
    }

    private func restore(_ record: SaveSnapshotRecord) {
        guard !isBusy else { return }
        isBusy = true
        let key = gameKey
        let title = gameTitle
        let overridePath = boundPath
        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try SaveSnapshotManager.restoreSnapshot(
                        record,
                        gameKey: key,
                        gameTitle: title,
                        targetPathOverride: overridePath
                    )
                }.value
                let refreshedSnapshots = await Task.detached(priority: .utility) {
                    SaveSnapshotManager.loadSnapshots(gameKey: key)
                }.value
                snapshots = refreshedSnapshots
                if let currentPath = overridePath ?? boundPath {
                    stats = await Task.detached(priority: .utility) {
                        GameSaveScannerService.inspectDirectory(at: currentPath)
                    }.value
                }
                setStatus(
                    isChinese ? "存档已安全恢复（已自动生成恢复前保护备份）" : "Save restored safely (Pre-Restore backup created)",
                    isError: false
                )
            } catch {
                setStatus(error.localizedDescription, isError: true)
            }
            isBusy = false
        }
    }

    private func exportSnapshot(_ record: SaveSnapshotRecord) {
        let key = gameKey
        let title = gameTitle
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try SaveSnapshotManager.exportToDesktop(record, gameKey: key, gameTitle: title)
                }.value
                setStatus(isChinese ? "已导出到桌面：\(url.lastPathComponent)" : "Exported to Desktop: \(url.lastPathComponent)", isError: false)
            } catch {
                setStatus(error.localizedDescription, isError: true)
            }
        }
    }

    private func deleteSnapshot(_ record: SaveSnapshotRecord) {
        let key = gameKey
        Task {
            await Task.detached(priority: .utility) {
                SaveSnapshotManager.deleteSnapshot(record, gameKey: key)
            }.value
            snapshots = await Task.detached(priority: .utility) {
                SaveSnapshotManager.loadSnapshots(gameKey: key)
            }.value
        }
    }

    private func setStatus(_ message: String, isError: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            statusBanner = message
            isErrorBanner = isError
        }
    }

    private func badgeColor(_ kind: SaveSnapshotKind) -> Color {
        switch kind {
        case .manual: return .blue
        case .auto: return .green
        case .preRestore: return .orange
        }
    }

    private func relativeDateText(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.locale = isChinese ? Locale(identifier: "zh_CN") : Locale(identifier: "en_US")
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func exactDateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
