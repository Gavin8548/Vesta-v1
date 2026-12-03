//
//  SaveSnapshotManager.swift
//
//  原子级无损游戏存档快照打包（ditto）、安全回滚（恢复前自动保护快照）、
//  历史时间线清单管理与启动前自动滚动备份。
//

import Foundation

nonisolated enum SaveSnapshotKind: String, Codable, Sendable {
    case manual
    case auto
    case preRestore

    func localizedBadge(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .manual: return "手动快照"
            case .auto: return "自动保护"
            case .preRestore: return "恢复前备份"
            }
        default:
            switch self {
            case .manual: return "Manual"
            case .auto: return "Auto Guard"
            case .preRestore: return "Pre-Restore"
            }
        }
    }

    var fileSuffix: String {
        switch self {
        case .manual: return "manual"
        case .auto: return "auto"
        case .preRestore: return "prerestore"
        }
    }
}

nonisolated struct SaveSnapshotRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let fileName: String
    let kind: SaveSnapshotKind
    let createdAt: Date
    let originalPath: String
    let fileCount: Int
    let originalBytes: Int64
    let compressedBytes: Int64
    var note: String
}

nonisolated struct SaveBackupManifest: Codable, Sendable {
    var gameKey: String
    var gameTitle: String
    var snapshots: [SaveSnapshotRecord]
}

nonisolated enum SaveSnapshotError: LocalizedError, Sendable {
    case sourceMissing
    case insufficientSpace(requiredBytes: Int64, availableBytes: Int64)
    case permissionDenied(String)
    case preRestoreBackupFailed(String)
    case archiveFailed(String)
    case snapshotFileMissing
    case extractEmpty
    case atomicSwapFailed(String)

    var errorDescription: String? {
        let isChinese = L10n.savedLanguage() == .chinese
        switch self {
        case .sourceMissing:
            return isChinese ? "存档目录不存在或已被移除。" : "Save folder does not exist."
        case .insufficientSpace(let req, let avail):
            return isChinese
                ? "目标磁盘空间不足：至少需要 \(BackupManager.sizeText(req))（存档体积 1.2 倍），当前可用 \(BackupManager.sizeText(avail))，已中止操作且原存档未受影响。"
                : "Insufficient disk space: requires \(BackupManager.sizeText(req)) (1.2x save size), available \(BackupManager.sizeText(avail)). Aborted safely."
        case .permissionDenied(let path):
            return isChinese ? "目录没有写入权限（\(path)），已中止操作并保留原存档。" : "No write permission for \(path). Original save preserved."
        case .preRestoreBackupFailed(let detail):
            return isChinese ? "恢复前自动保护快照失败，为防止数据丢失已中止恢复：\(detail)" : "Pre-restore safety backup failed; restore aborted to protect your save: \(detail)"
        case .archiveFailed(let detail):
            return isChinese ? "打包快照失败：\(detail)" : "Snapshot archive failed: \(detail)"
        case .snapshotFileMissing:
            return isChinese ? "快照压缩文件已丢失。" : "Snapshot archive file is missing."
        case .extractEmpty:
            return isChinese ? "快照解压后未找到有效存档内容，已中止覆盖。" : "Extracted archive was empty; restore aborted."
        case .atomicSwapFailed(let detail):
            return isChinese ? "恢复覆盖失败（已自动回退保护原存档）：\(detail)" : "Atomic restore failed (original save preserved): \(detail)"
        }
    }
}

nonisolated enum SaveSnapshotManager {
    private static let lock = NSLock()
    static let autoBeforeLaunchKey = "Vesta.saveTimeMachine.autoBeforeLaunch"
    static let maxAutoSnapshots = 5
    static let minAutoIntervalSeconds: TimeInterval = 300 // 5 分钟

    static var isAutoBackupBeforeLaunchEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoBeforeLaunchKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoBeforeLaunchKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoBeforeLaunchKey)
        }
    }

    static func backupDirectory(for gameKey: String, rootOverride: URL? = nil) -> URL {
        let base = rootOverride ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vesta/SaveBackups", isDirectory: true)
        let dir = base.appendingPathComponent(GameStorageKey.sanitized(gameKey), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func archiveURL(for record: SaveSnapshotRecord, gameKey: String, rootOverride: URL? = nil) -> URL {
        backupDirectory(for: gameKey, rootOverride: rootOverride).appendingPathComponent(record.fileName)
    }

    static func loadSnapshots(gameKey: String, rootOverride: URL? = nil) -> [SaveSnapshotRecord] {
        lock.lock()
        defer { lock.unlock() }
        let manifest = loadManifestLocked(gameKey: gameKey, rootOverride: rootOverride)
        let dir = backupDirectory(for: gameKey, rootOverride: rootOverride)
        return manifest.snapshots
            .filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.fileName).path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    static func createSnapshot(
        gameKey: String,
        gameTitle: String,
        sourcePath: String,
        kind: SaveSnapshotKind,
        note: String = "",
        backupRootOverride: URL? = nil
    ) throws -> SaveSnapshotRecord {
        let expanded = (sourcePath as NSString).expandingTildeInPath
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            throw SaveSnapshotError.sourceMissing
        }

        let stats = GameSaveScannerService.inspectDirectory(at: expanded)
        let folder = backupDirectory(for: gameKey, rootOverride: backupRootOverride)
        guard fm.isWritableFile(atPath: folder.path) else {
            throw SaveSnapshotError.permissionDenied(folder.path)
        }

        // 前置空间校验：备份卷可用空间至少需为存档体积的 1.2 倍
        let requiredBytes = max(Int64(ceil(Double(stats.byteCount) * 1.2)), 64 * 1024)
        let availableBytes = StorageMigrationWorker.availableSpaceBytes(at: folder.path)
        guard availableBytes >= requiredBytes else {
            throw SaveSnapshotError.insufficientSpace(requiredBytes: requiredBytes, availableBytes: availableBytes)
        }

        let stamp = timestampString(Date())
        let fileName = "\(stamp)_\(kind.fileSuffix).zip"
        let destination = folder.appendingPathComponent(fileName)
        let tempArchive = folder.appendingPathComponent(".tmp-\(UUID().uuidString)-\(fileName)")
        defer { try? fm.removeItem(at: tempArchive) }

        try runDitto(arguments: ["-c", "-k", "--keepParent", expanded, tempArchive.path])
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempArchive, to: destination)

        let compressedSize = Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let record = SaveSnapshotRecord(
            id: UUID(),
            fileName: fileName,
            kind: kind,
            createdAt: Date(),
            originalPath: expanded,
            fileCount: stats.fileCount,
            originalBytes: stats.byteCount,
            compressedBytes: compressedSize,
            note: note
        )

        lock.lock()
        var manifest = loadManifestLocked(gameKey: gameKey, fallbackTitle: gameTitle, rootOverride: backupRootOverride)
        manifest.gameTitle = gameTitle
        manifest.snapshots.insert(record, at: 0)
        if kind == .auto {
            pruneAutoSnapshotsLocked(&manifest, in: folder)
        }
        saveManifestLocked(manifest, gameKey: gameKey, rootOverride: backupRootOverride)
        lock.unlock()

        return record
    }

    /// 启动游戏前静默自动保护：仅当开关开启、存在已绑定存档路径且距上次备份超过 5 分钟时触发。
    static func createPreLaunchAutoBackupIfNeeded(gameKey: String, gameTitle: String) {
        guard isAutoBackupBeforeLaunchEnabled else { return }
        guard let boundPath = GameSavePathStore.savedPath(for: gameKey) else { return }
        let existing = loadSnapshots(gameKey: gameKey)
        if let newest = existing.first, Date().timeIntervalSince(newest.createdAt) < minAutoIntervalSeconds {
            return
        }
        let defaultNote = L10n.savedLanguage() == .chinese ? "启动游戏前自动保护" : "Auto-backup before launch"
        do {
            let created = try createSnapshot(
                gameKey: gameKey,
                gameTitle: gameTitle,
                sourcePath: boundPath,
                kind: .auto,
                note: defaultNote
            )
            print("[SaveTimeMachine] Pre-launch auto snapshot created: \(created.fileName)")
        } catch {
            print("[SaveTimeMachine] Pre-launch auto snapshot skipped: \(error.localizedDescription)")
        }
    }

    /// 原子安全回滚：先强制备份当前进度为 [恢复前自动保护]（必须成功），再在目标同级父目录（同卷）解压验证后原子替换。
    @discardableResult
    static func restoreSnapshot(
        _ record: SaveSnapshotRecord,
        gameKey: String,
        gameTitle: String,
        targetPathOverride: String? = nil,
        backupRootOverride: URL? = nil
    ) throws -> SaveSnapshotRecord? {
        let zipURL = archiveURL(for: record, gameKey: gameKey, rootOverride: backupRootOverride)
        guard FileManager.default.fileExists(atPath: zipURL.path) else {
            throw SaveSnapshotError.snapshotFileMissing
        }

        let targetPath = ((targetPathOverride ?? record.originalPath) as NSString).expandingTildeInPath
        let targetURL = URL(fileURLWithPath: targetPath, isDirectory: true)
        let manager = FileManager.default

        let parentDir = targetURL.deletingLastPathComponent()
        try manager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        guard manager.isWritableFile(atPath: parentDir.path) else {
            throw SaveSnapshotError.permissionDenied(parentDir.path)
        }

        // 目标卷空间校验
        let neededForRestore = max(Int64(ceil(Double(record.originalBytes) * 1.2)), record.compressedBytes * 2)
        let parentAvail = StorageMigrationWorker.availableSpaceBytes(at: parentDir.path)
        if neededForRestore > 0 && parentAvail < neededForRestore {
            throw SaveSnapshotError.insufficientSpace(requiredBytes: neededForRestore, availableBytes: parentAvail)
        }

        // 1. 恢复前强制自动保护快照：必须成功，否则立即中止恢复
        var safetyRecord: SaveSnapshotRecord?
        var isDir: ObjCBool = false
        if manager.fileExists(atPath: targetPath, isDirectory: &isDir), isDir.boolValue {
            let guardNote = L10n.savedLanguage() == .chinese ? "恢复前自动保护" : "Auto-guard before restore"
            do {
                safetyRecord = try createSnapshot(
                    gameKey: gameKey,
                    gameTitle: gameTitle,
                    sourcePath: targetPath,
                    kind: .preRestore,
                    note: guardNote,
                    backupRootOverride: backupRootOverride
                )
            } catch {
                throw SaveSnapshotError.preRestoreBackupFailed(error.localizedDescription)
            }
        }

        // 2. 在目标路径同级父目录（同一卷）创建 staging 目录解压验证，确保后续替换走同卷原子操作
        let staging = parentDir.appendingPathComponent(".vesta-save-restore-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }

        try runDitto(arguments: ["-x", "-k", zipURL.path, staging.path])

        let extractedChildren = (try? manager.contentsOfDirectory(
            at: staging,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        guard let extractedRoot = extractedChildren.first(where: {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }) else {
            throw SaveSnapshotError.extractEmpty
        }

        // 3. 同卷原子替换目标目录（replaceItemAt 失败时原存档完好无损）
        let hadExisting = manager.fileExists(atPath: targetURL.path)
        do {
            if hadExisting {
                _ = try manager.replaceItemAt(targetURL, withItemAt: extractedRoot, backupItemName: nil, options: [])
            } else {
                try manager.moveItem(at: extractedRoot, to: targetURL)
            }
        } catch {
            throw SaveSnapshotError.atomicSwapFailed(error.localizedDescription)
        }

        return safetyRecord
    }

    static func updateNote(snapshotID: UUID, gameKey: String, note: String) {
        lock.lock()
        defer { lock.unlock() }
        var manifest = loadManifestLocked(gameKey: gameKey)
        if let idx = manifest.snapshots.firstIndex(where: { $0.id == snapshotID }) {
            manifest.snapshots[idx].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
            saveManifestLocked(manifest, gameKey: gameKey)
        }
    }

    static func deleteSnapshot(_ record: SaveSnapshotRecord, gameKey: String) {
        let zipURL = archiveURL(for: record, gameKey: gameKey)
        try? FileManager.default.removeItem(at: zipURL)
        lock.lock()
        defer { lock.unlock() }
        var manifest = loadManifestLocked(gameKey: gameKey)
        manifest.snapshots.removeAll { $0.id == record.id }
        saveManifestLocked(manifest, gameKey: gameKey)
    }

    static func exportToDesktop(_ record: SaveSnapshotRecord, gameKey: String, gameTitle: String) throws -> URL {
        let source = archiveURL(for: record, gameKey: gameKey)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw SaveSnapshotError.snapshotFileMissing
        }
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let safeTitle = GameStorageKey.sanitized(gameTitle)
        let destination = desktop.appendingPathComponent("VestaSave-\(safeTitle)-\(record.fileName)")
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    // MARK: - Private Helpers

    private static func manifestURL(for gameKey: String, rootOverride: URL? = nil) -> URL {
        backupDirectory(for: gameKey, rootOverride: rootOverride).appendingPathComponent("manifest.json")
    }

    private static func loadManifestLocked(gameKey: String, fallbackTitle: String = "", rootOverride: URL? = nil) -> SaveBackupManifest {
        let url = manifestURL(for: gameKey, rootOverride: rootOverride)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(SaveBackupManifest.self, from: data) {
            return decoded
        }
        return SaveBackupManifest(gameKey: gameKey, gameTitle: fallbackTitle, snapshots: [])
    }

    private static func saveManifestLocked(_ manifest: SaveBackupManifest, gameKey: String, rootOverride: URL? = nil) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: manifestURL(for: gameKey, rootOverride: rootOverride), options: .atomic)
        }
    }

    private static func pruneAutoSnapshotsLocked(_ manifest: inout SaveBackupManifest, in folder: URL) {
        let autos = manifest.snapshots
            .filter { $0.kind == .auto }
            .sorted { $0.createdAt > $1.createdAt }
        guard autos.count > maxAutoSnapshots else { return }
        let toRemove = autos.dropFirst(maxAutoSnapshots)
        let idsToRemove = Set(toRemove.map(\.id))
        for item in toRemove {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(item.fileName))
        }
        manifest.snapshots.removeAll { idsToRemove.contains($0.id) }
    }

    private static func timestampString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }

    private static func runDitto(arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        let errorPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errorPipe
        do {
            try process.run()
        } catch {
            throw SaveSnapshotError.archiveFailed(error.localizedDescription)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw SaveSnapshotError.archiveFailed(errText.isEmpty ? "Exit \(process.terminationStatus)" : errText)
        }
    }
}
