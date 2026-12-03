//
//  ExternalStorageCard.swift
//
//  游戏详情页「外置硬盘无损搬家」卡片与实用工具页「外置存储总览」卡片。
//

import SwiftUI

struct ExternalStorageMigrationCard: View {
    let program: WindowsApp

    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var volumeMonitor = ExternalVolumeMonitor.shared
    @ObservedObject private var controller = StorageMigrationController.shared

    @State private var gameAudit: DirectoryAudit?
    @State private var resolvedPath: String?
    @State private var isAuditing = false
    @State private var selectedVolumeID: String = ""

    private var isChinese: Bool {
        language.currentLanguage == .chinese
    }

    private var gameKey: String {
        GameStorageKey.key(for: program)
    }

    private var migrationRecord: GameMigrationRecord? {
        controller.records[gameKey]
    }

    private var activeProgress: MigrationProgress? {
        controller.activeMigrations[gameKey]
    }

    private var isExternalConnected: Bool {
        guard let record = migrationRecord else { return true }
        return ExternalVolumeMonitor.isVolumeMounted(mountPath: record.volumeMountPath)
            && FileManager.default.fileExists(atPath: record.externalPath)
    }

    private var selectedVolume: ExternalVolumeInfo? {
        volumeMonitor.volumes.first(where: { $0.id == selectedVolumeID }) ?? volumeMonitor.volumes.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            locationSummaryRow

            if let progress = activeProgress {
                progressView(progress)
            } else if let record = migrationRecord {
                migratedActionSection(record)
            } else {
                localToExternalSection
            }

            if let feedback = controller.lastFeedback, feedback.gameKey == gameKey {
                feedbackRow(feedback.message, isError: feedback.isError)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaGlass(cornerRadius: 18)
        .task(id: program.id) {
            volumeMonitor.refreshVolumes()
            await auditCurrentGame()
        }
        .onChange(of: volumeMonitor.volumes) { _, list in
            if selectedVolumeID.isEmpty, let first = list.first {
                selectedVolumeID = first.id
            }
        }
    }

    // MARK: - Subviews

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.teal, .cyan],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 34, height: 34)
                Image(systemName: "externaldrive.fill.badge.plus")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(isChinese ? "外置硬盘无损搬家" : "External SSD Migration")
                    .font(.headline)
                Text(isChinese ? "五步安全事务 · POSIX 软链接无缝接管" : "5-step atomic transfer · Seamless POSIX symlink")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            locationBadge
        }
    }

    @ViewBuilder
    private var locationBadge: some View {
        if let record = migrationRecord {
            if isExternalConnected {
                Label(
                    isChinese ? "外置硬盘：\(record.volumeName)" : "External: \(record.volumeName)",
                    systemImage: "externaldrive.connected.to.line.below.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.teal)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.teal.opacity(0.14), in: Capsule())
            } else {
                Label(
                    isChinese ? "请连接外置硬盘（\(record.volumeName)）以启动" : "Connect \(record.volumeName) to launch",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption.weight(.bold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.16), in: Capsule())
            }
        } else {
            Label(
                isChinese ? "本机内置 SSD" : "Internal SSD",
                systemImage: "internaldrive.fill"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
    }

    private var locationSummaryRow: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(isChinese ? "当前占用空间" : "Game Footprint")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if isAuditing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(isChinese ? "统计中…" : "Calculating…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let record = migrationRecord {
                    Text("\(BackupManager.sizeText(record.totalBytes)) · \(record.fileCount) \(isChinese ? "个文件" : "files")")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                } else if let audit = gameAudit, audit.fileCount > 0 {
                    Text("\(BackupManager.sizeText(audit.totalBytes)) · \(audit.fileCount) \(isChinese ? "个文件" : "files")")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                } else {
                    Text(isChinese ? "未检测到本地安装目录" : "Not installed locally")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                volumeMonitor.refreshVolumes()
                Task { await auditCurrentGame() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help(isChinese ? "刷新硬盘与体积统计" : "Refresh Volumes & Size")
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var localToExternalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if volumeMonitor.volumes.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.questionmark")
                        .foregroundStyle(.secondary)
                    Text(isChinese ? "未检测到外置硬盘（SSD）。插入外置固态硬盘后将自动识别显示。" : "No external SSD detected. Plug in an external drive to migrate.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(volumeMonitor.volumes) { vol in
                        volumeOptionRow(vol)
                    }
                }

                if let target = selectedVolume {
                    if target.isExFAT {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.orange)
                            Text(isChinese
                                 ? "提示：该磁盘为 \(target.fileSystemFormat) 格式，部分依赖 Unix 符号链接的游戏可能表现受限（仍允许继续搬家）。"
                                 : "Note: \(target.fileSystemFormat) volume may have limited symlink support, though migration is still allowed.")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }

                    Button {
                        controller.migrateToExternal(program: program, volume: target)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.right.doc.on.clipboard")
                            Text(isChinese ? "无损搬家至「\(target.name)」" : "Migrate to \(target.name)")
                                .font(.callout.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .disabled(resolvedPath == nil || !target.isWritable)
                }
            }
        }
    }

    private func volumeOptionRow(_ vol: ExternalVolumeInfo) -> some View {
        let isSelected = selectedVolume?.id == vol.id
        return Button {
            selectedVolumeID = vol.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "externaldrive.fill")
                    .foregroundStyle(isSelected ? .teal : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(vol.name)
                            .font(.subheadline.weight(.semibold))
                        Text(vol.fileSystemFormat)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    Text(isChinese
                         ? "可用 \(BackupManager.sizeText(vol.availableBytes)) / 共 \(BackupManager.sizeText(vol.totalBytes))"
                         : "\(BackupManager.sizeText(vol.availableBytes)) free of \(BackupManager.sizeText(vol.totalBytes))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(10)
            .background(
                isSelected ? Color.teal.opacity(0.12) : Color.primary.opacity(0.035),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? Color.teal.opacity(0.5) : Color.primary.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func migratedActionSection(_ record: GameMigrationRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(record.externalPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)

            Button {
                controller.migrateBackToLocal(record: record)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                    Text(isChinese ? "一键迁回本机硬盘" : "Migrate Back to Internal SSD")
                        .font(.callout.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(!isExternalConnected)
        }
    }

    private func progressView(_ progress: MigrationProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(progress.phaseTitle)
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(String(format: "%.0f%%", progress.fraction * 100))
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.teal)
            }

            ProgressView(value: progress.fraction)
                .tint(.teal)

            HStack {
                Text("\(BackupManager.sizeText(progress.copiedBytes)) / \(BackupManager.sizeText(progress.totalBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let eta = progress.etaSeconds {
                    Text("· " + etaText(eta))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if progress.isCancellable {
                    Button(isChinese ? "取消迁移" : "Cancel", role: .destructive) {
                        controller.cancelMigration(for: gameKey)
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Color.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func feedbackRow(_ text: String, isError: Bool) -> some View {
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

    private func etaText(_ seconds: TimeInterval) -> String {
        let secs = Int(seconds.rounded())
        if secs < 60 {
            return isChinese ? "剩余约 \(secs) 秒" : "~\(secs)s left"
        }
        return isChinese ? "剩余约 \(secs / 60) 分 \(secs % 60) 秒" : "~\(secs / 60)m \(secs % 60)s left"
    }

    private func auditCurrentGame() async {
        guard !isAuditing else { return }
        isAuditing = true
        let installPath = program.exePath
        let platform = program.platform
        let bottle = program.bottle

        let result = await Task.detached(priority: .utility) { () -> (String?, DirectoryAudit?) in
            guard let dir = StorageMigrationWorker.resolveGameDirectory(
                installPath: installPath,
                platform: platform,
                bottleName: bottle
            ) else {
                return (nil, nil)
            }
            return (dir.path, StorageMigrationWorker.auditDirectory(at: dir))
        }.value

        resolvedPath = result.0
        gameAudit = result.1
        isAuditing = false
    }
}

/// 「实用工具」页面的外置硬盘（SSD）与已搬家游戏总览卡片。
struct ExternalStorageUtilityCard: View {
    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var volumeMonitor = ExternalVolumeMonitor.shared
    @ObservedObject private var controller = StorageMigrationController.shared

    private var isChinese: Bool {
        language.currentLanguage == .chinese
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [.teal, .blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 40, height: 40)
                    Image(systemName: "externaldrive.fill.badge.checkmark")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isChinese ? "外置硬盘（SSD）游戏库管理" : "External SSD Storage")
                        .font(.headline)
                    Text(isChinese ? "实时监测外接固态硬盘空间与已搬迁游戏状态" : "Monitor connected external SSDs and migrated games")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    volumeMonitor.refreshVolumes()
                    controller.reloadRecords()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            if volumeMonitor.volumes.isEmpty {
                Text(isChinese ? "当前未检测到已连接的外置硬盘（SSD）。插入外置固态硬盘后可直接在游戏详情页一键无损搬家。" : "No external SSD connected. Connect a drive to migrate games from their detail page.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(volumeMonitor.volumes) { vol in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(vol.name, systemImage: "externaldrive.fill")
                                    .font(.subheadline.weight(.semibold))
                                Text(vol.fileSystemFormat)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                Spacer()
                                Text(isChinese
                                     ? "可用 \(BackupManager.sizeText(vol.availableBytes)) / \(BackupManager.sizeText(vol.totalBytes))"
                                     : "\(BackupManager.sizeText(vol.availableBytes)) / \(BackupManager.sizeText(vol.totalBytes)) free")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: vol.usedRatio)
                                .tint(vol.usedRatio > 0.88 ? .orange : .teal)
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }

            if !controller.records.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(isChinese ? "已搬迁至外置盘的游戏（\(controller.records.count)）" : "Migrated Games (\(controller.records.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(controller.records.values).sorted(by: { $0.migratedAt > $1.migratedAt })) { rec in
                        let online = ExternalVolumeMonitor.isVolumeMounted(mountPath: rec.volumeMountPath)
                        HStack {
                            Text(rec.gameTitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            Text(online ? rec.volumeName : (isChinese ? "未连接：\(rec.volumeName)" : "Offline: \(rec.volumeName)"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(online ? .teal : .orange)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((online ? Color.teal : Color.orange).opacity(0.14), in: Capsule())
                        }
                    }
                }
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
            volumeMonitor.refreshVolumes()
            controller.reloadRecords()
        }
    }
}
