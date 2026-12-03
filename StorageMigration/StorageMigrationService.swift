//
//  StorageMigrationService.swift
//
//  外置硬盘（SSD）五步安全事务无损搬家与 POSIX 软链接无缝接管（数据安全加固版）：
//  1. 前置空间（+2GB 安全缓冲）与写权限校验
//  2. 基于 lstat + (device, inode) 去重 + 最大深度限制的安全目录遍历与流式复制（不跟随目录软链，防死循环）
//  3. 文件数 / 软链数 / 字节数三重完整性校验
//  4. 事务日志落盘（copying / verified / linked / cleaning）+ 启动自动恢复（仅按日志精准清理）
//  5. 迁回本机原子切换失败必重建软链，绝不删除唯一数据副本；外置盘断连/无权限即刻中止
//

import Combine
import Darwin
import Foundation

nonisolated struct GameMigrationRecord: Codable, Hashable, Sendable, Identifiable {
    var id: String { gameKey }
    let gameKey: String
    let gameTitle: String
    let originalPath: String
    let externalPath: String
    let volumeName: String
    let volumeMountPath: String
    let migratedAt: Date
    let totalBytes: Int64
    let fileCount: Int
}

nonisolated struct MigrationProgress: Equatable, Sendable {
    var phaseTitle: String
    var fraction: Double
    var copiedBytes: Int64
    var totalBytes: Int64
    var copiedFiles: Int
    var totalFiles: Int
    var etaSeconds: TimeInterval?
    var isCancellable: Bool
}

nonisolated struct DirectoryAudit: Equatable, Sendable {
    let fileCount: Int
    let symlinkCount: Int
    let totalBytes: Int64

    init(fileCount: Int, symlinkCount: Int = 0, totalBytes: Int64) {
        self.fileCount = fileCount
        self.symlinkCount = symlinkCount
        self.totalBytes = totalBytes
    }
}

nonisolated enum MigrationPhase: String, Codable, Sendable {
    case copying
    case verified
    case linked
    case cleaning
}

nonisolated struct MigrationJournal: Codable, Equatable, Sendable {
    let journalID: UUID
    let gameKey: String
    let gameTitle: String
    var phase: MigrationPhase
    let sourcePath: String
    let externalPath: String
    let holdPath: String
    let volumeMountPath: String
    let createdAt: Date
    var updatedAt: Date
}

nonisolated struct MigrationRecoveryOutcome: Equatable, Sendable {
    let gameKey: String
    let phase: MigrationPhase
    let action: String
    let preservedHold: Bool
}

nonisolated enum StorageMigrationError: LocalizedError, Sendable {
    case gameDirectoryNotFound
    case alreadyMigrated
    case volumeNotMounted(String)
    case destinationNotWritable
    case insufficientSpace(requiredBytes: Int64, availableBytes: Int64)
    case cancelled
    case verificationMismatch(srcFiles: Int, dstFiles: Int, srcSymlinks: Int, dstSymlinks: Int, srcBytes: Int64, dstBytes: Int64)
    case atomicSwapFailed(String)
    case rollbackFailed(externalPath: String, stagingPath: String, detail: String)

    var errorDescription: String? {
        let isChinese = L10n.savedLanguage() == .chinese
        switch self {
        case .gameDirectoryNotFound:
            return isChinese ? "未找到该游戏的本机安装目录，请先确认游戏已安装。" : "Local game directory was not found."
        case .alreadyMigrated:
            return isChinese ? "该游戏已迁移至外置硬盘。" : "This game is already migrated to an external drive."
        case .volumeNotMounted(let name):
            return isChinese ? "外置硬盘「\(name)」未连接或已断开，已中止操作，原文件完好无损。" : "External drive \"\(name)\" is disconnected. Operation aborted safely."
        case .destinationNotWritable:
            return isChinese ? "目标硬盘没有写入权限，已中止操作，原文件未受影响。" : "Target drive is not writable. Original files are untouched."
        case .insufficientSpace(let req, let avail):
            return isChinese
                ? "目标硬盘空间不足：需要 \(BackupManager.sizeText(req))（含 2 GB 缓冲），当前可用 \(BackupManager.sizeText(avail))。"
                : "Insufficient space: requires \(BackupManager.sizeText(req)) (incl. 2 GB buffer), available \(BackupManager.sizeText(avail))."
        case .cancelled:
            return isChinese ? "已取消迁移，半成品已自动清理，原游戏文件完好无损。" : "Migration cancelled. Partial files cleaned; original game is untouched."
        case .verificationMismatch(let sf, let df, let sl, let dl, let sb, let db):
            return isChinese
                ? "完整性校验未通过（文件 \(sf)/\(df)，软链 \(sl)/\(dl)，体积 \(sb)/\(db)），已中止迁移并保留原文件。"
                : "Integrity check failed (files \(sf)/\(df), symlinks \(sl)/\(dl), bytes \(sb)/\(db)). Aborted safely."
        case .atomicSwapFailed(let detail):
            return isChinese ? "切换软链接失败（已自动回滚并保留原数据）：\(detail)" : "Atomic swap failed (rolled back safely): \(detail)"
        case .rollbackFailed(let extPath, let stgPath, let detail):
            return isChinese
                ? "迁回与自动重建软链均失败（\(detail)），您的数据未被删除！请手动检查：外置副本位于 \(extPath)，本机暂存位于 \(stgPath)。"
                : "Return & symlink rollback failed (\(detail)). Your data was NOT deleted! External copy: \(extPath); local staging: \(stgPath)."
        }
    }
}

nonisolated final class MigrationCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - Transaction Journal Store & Startup Crash Recovery

nonisolated enum MigrationJournalStore {
    private static let lock = NSLock()

    static var defaultDirectory: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vesta/MigrationJournals", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func journalURL(for gameKey: String, in directory: URL? = nil) -> URL {
        let dir = directory ?? defaultDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(GameStorageKey.sanitized(gameKey)).vesta-migrate-journal.json")
    }

    static func save(_ journal: MigrationJournal, in directory: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let url = journalURL(for: journal.gameKey, in: directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(journal) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(for gameKey: String, in directory: URL? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let url = journalURL(for: gameKey, in: directory)
        try? FileManager.default.removeItem(at: url)
    }

    /// 启动时后台低优先级扫描事务日志并安全恢复：
    /// 仅清理日志中明确记录的 Vesta 事务路径，绝不凭文件名前缀盲删。
    @discardableResult
    static func recoverPendingJournals(in directory: URL? = nil) -> [MigrationRecoveryOutcome] {
        let dir = directory ?? defaultDirectory
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var outcomes: [MigrationRecoveryOutcome] = []

        for file in files where file.lastPathComponent.hasSuffix(".vesta-migrate-journal.json") {
            guard let data = try? Data(contentsOf: file),
                  let journal = try? decoder.decode(MigrationJournal.self, from: data) else {
                continue
            }
            let outcome = recoverSingle(journal: journal, journalFile: file)
            outcomes.append(outcome)
            print("[StorageMigration] Startup recovery (\(journal.gameKey), phase=\(journal.phase.rawValue)): \(outcome.action)")
        }
        return outcomes
    }

    private static func recoverSingle(journal: MigrationJournal, journalFile: URL) -> MigrationRecoveryOutcome {
        let fm = FileManager.default
        let srcIsSymlink = (try? fm.destinationOfSymbolicLink(atPath: journal.sourcePath)) != nil
        let srcExistsAsRealDir: Bool = {
            if srcIsSymlink { return false }
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: journal.sourcePath, isDirectory: &isDir) && isDir.boolValue
        }()

        switch journal.phase {
        case .copying, .verified:
            // 原目录完好且尚未建软链：清理不完整/未接管的外置副本，保留原目录
            if srcExistsAsRealDir {
                if !journal.externalPath.isEmpty, fm.fileExists(atPath: journal.externalPath) {
                    try? fm.removeItem(atPath: journal.externalPath)
                }
                try? fm.removeItem(at: journalFile)
                return MigrationRecoveryOutcome(
                    gameKey: journal.gameKey,
                    phase: journal.phase,
                    action: "cleaned_incomplete_external_preserved_source",
                    preservedHold: false
                )
            }
            // 原目录不存在时绝不删外置副本，保留日志人工确认
            return MigrationRecoveryOutcome(
                gameKey: journal.gameKey,
                phase: journal.phase,
                action: "source_missing_preserved_external",
                preservedHold: true
            )

        case .linked, .cleaning:
            // 仅当原路径软链确实指向外置路径且外置路径可读时，才允许清理 hold 目录
            let linkTarget = try? fm.destinationOfSymbolicLink(atPath: journal.sourcePath)
            let externalReadable = !journal.externalPath.isEmpty
                && fm.fileExists(atPath: journal.externalPath)
                && fm.isReadableFile(atPath: journal.externalPath)

            if linkTarget == journal.externalPath && externalReadable {
                if !journal.holdPath.isEmpty, fm.fileExists(atPath: journal.holdPath) {
                    try? fm.removeItem(atPath: journal.holdPath)
                }
                try? fm.removeItem(at: journalFile)
                return MigrationRecoveryOutcome(
                    gameKey: journal.gameKey,
                    phase: journal.phase,
                    action: "verified_link_cleaned_hold",
                    preservedHold: false
                )
            }

            // 软链无效或外置盘未挂载/不可读：保留 hold 备份目录，绝不删除
            return MigrationRecoveryOutcome(
                gameKey: journal.gameKey,
                phase: journal.phase,
                action: "link_unverified_preserved_hold",
                preservedHold: true
            )
        }
    }
}

// MARK: - Migration Registry

nonisolated enum MigrationRegistry {
    private static let lock = NSLock()

    private static var registryURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vesta", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("storage_migrations.json")
    }

    static func allRecords() -> [GameMigrationRecord] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().sorted { $0.migratedAt > $1.migratedAt }
    }

    static func record(for gameKey: String) -> GameMigrationRecord? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().first { $0.gameKey == gameKey }
    }

    static func save(_ record: GameMigrationRecord) {
        lock.lock()
        defer { lock.unlock() }
        var list = loadLocked()
        list.removeAll { $0.gameKey == record.gameKey }
        list.append(record)
        persistLocked(list)
    }

    static func remove(for gameKey: String) {
        lock.lock()
        defer { lock.unlock() }
        var list = loadLocked()
        list.removeAll { $0.gameKey == gameKey }
        persistLocked(list)
    }

    /// 如果游戏已迁移到外置硬盘且该硬盘当前未连接（或原路径软链指向断连的 /Volumes/<Name>），返回硬盘名称；否则返回 nil。
    @MainActor
    static func disconnectedVolumeName(for program: WindowsApp) -> String? {
        let key = GameStorageKey.key(for: program)
        if let record = record(for: key) {
            if !ExternalVolumeMonitor.isVolumeMounted(mountPath: record.volumeMountPath)
                || !FileManager.default.fileExists(atPath: record.externalPath) {
                return record.volumeName
            }
            return nil
        }
        // 兜底检测：即使注册表未命中，若游戏目录本身是悬空软链且指向 /Volumes/<Name>/...，提前拦截提示
        if let resolved = StorageMigrationWorker.resolveGameDirectory(
            installPath: program.exePath,
            platform: program.platform,
            bottleName: program.bottle
        ) {
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: resolved.path),
               !FileManager.default.fileExists(atPath: dest),
               dest.hasPrefix("/Volumes/") {
                let comps = dest.split(separator: "/")
                if comps.count >= 2 {
                    return String(comps[1])
                }
            }
        }
        return nil
    }

    static func disconnectedVolumeName(gameKey: String) -> String? {
        guard let record = record(for: gameKey) else { return nil }
        if !ExternalVolumeMonitor.isVolumeMounted(mountPath: record.volumeMountPath)
            || !FileManager.default.fileExists(atPath: record.externalPath) {
            return record.volumeName
        }
        return nil
    }

    private static func loadLocked() -> [GameMigrationRecord] {
        guard let data = try? Data(contentsOf: registryURL),
              let decoded = try? JSONDecoder().decode([GameMigrationRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func persistLocked(_ records: [GameMigrationRecord]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(records) {
            try? data.write(to: registryURL, options: .atomic)
        }
    }
}

// MARK: - Safe File System Worker (Inode Cycle Guard + Atomic Rollback)

private nonisolated struct DirectoryInodeKey: Hashable, Sendable {
    let dev: dev_t
    let ino: ino_t
}

nonisolated enum StorageMigrationWorker {
    static let safetyBufferBytes: Int64 = 2 * 1_073_741_824 // 2.0 GB 安全缓冲
    static let maxRecursionDepth = 64

    /// 解析游戏的本机实际目录（macOS 返回 `.app` 路径，Windows 返回容器内的游戏目录）。
    static func resolveGameDirectory(installPath: String, platform: AppPlatform, bottleName: String?) -> URL? {
        let trimmed = installPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if platform == .macOS || !AppLauncher.looksLikeWindowsPath(trimmed) {
            if let resolved = AppLauncher.resolvedMacAppPath(trimmed) {
                return URL(fileURLWithPath: resolved)
            }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let fm = FileManager.default
            if (try? fm.destinationOfSymbolicLink(atPath: expanded)) != nil {
                return URL(fileURLWithPath: expanded)
            }
            guard fm.fileExists(atPath: expanded) else { return nil }
            let url = URL(fileURLWithPath: expanded)
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: expanded, isDirectory: &isDir)
            return isDir.boolValue ? url : url.deletingLastPathComponent()
        }

        // Windows 路径映射到本地容器 drive_c
        var rel = trimmed.replacingOccurrences(of: "\\", with: "/")
        if let colon = rel.firstIndex(of: ":") {
            rel = String(rel[rel.index(after: colon)...])
        }
        while rel.hasPrefix("/") { rel.removeFirst() }

        var driveRoots = [WinePrefixStore.resolve().appendingPathComponent("drive_c", isDirectory: true)]
        if let bottleName, !bottleName.isEmpty {
            driveRoots.append(contentsOf: AppLauncher.driveRoots(named: bottleName))
        }

        for drive in driveRoots {
            let candidate = drive.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: candidate.path)
                || (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil {
                return candidate.deletingLastPathComponent()
            }
        }
        return nil
    }

    private static func lstatInfo(at path: String) -> stat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st
    }

    /// 安全统计目录：使用 lstat 不跟随软链，按 (device, inode) 去重并限制最大递归深度，软链单独计数。
    static func auditDirectory(at url: URL) -> DirectoryAudit {
        guard let rootStat = lstatInfo(at: url.path) else {
            return DirectoryAudit(fileCount: 0, symlinkCount: 0, totalBytes: 0)
        }
        let rootMode = rootStat.st_mode & S_IFMT
        if rootMode == S_IFLNK {
            return DirectoryAudit(fileCount: 0, symlinkCount: 1, totalBytes: 0)
        }
        if rootMode != S_IFDIR {
            return DirectoryAudit(fileCount: 1, symlinkCount: 0, totalBytes: Int64(rootStat.st_size))
        }

        let fm = FileManager.default
        var visited = Set<DirectoryInodeKey>([DirectoryInodeKey(dev: rootStat.st_dev, ino: rootStat.st_ino)])
        var stack: [(url: URL, depth: Int)] = [(url, 0)]
        var files = 0
        var symlinks = 0
        var bytes: Int64 = 0

        while let current = stack.popLast() {
            guard current.depth <= maxRecursionDepth else {
                print("[StorageMigration] Skipping directory exceeding max depth \(maxRecursionDepth): \(current.url.path)")
                continue
            }
            guard let children = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: nil,
                options: []
            ) else { continue }

            for child in children {
                guard let st = lstatInfo(at: child.path) else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK {
                    symlinks += 1
                } else if mode == S_IFDIR {
                    let inode = DirectoryInodeKey(dev: st.st_dev, ino: st.st_ino)
                    if visited.insert(inode).inserted {
                        stack.append((child, current.depth + 1))
                    } else {
                        print("[StorageMigration] Cycle detected (dev=\(st.st_dev), ino=\(st.st_ino)), skipping: \(child.path)")
                    }
                } else if mode == S_IFREG {
                    files += 1
                    bytes += Int64(st.st_size)
                }
            }
        }
        return DirectoryAudit(fileCount: files, symlinkCount: symlinks, totalBytes: bytes)
    }

    static func availableSpaceBytes(at path: String) -> Int64 {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let standard = values.volumeAvailableCapacity, standard > 0 {
                return Int64(standard)
            }
        }
        var statBuf = statfs()
        if statfs(path, &statBuf) == 0 {
            return Int64(statBuf.f_bavail) * Int64(statBuf.f_bsize)
        }
        return 0
    }

    /// 安全流式复制：不跟随目录软链，(device, inode) 防循环，外置盘断连/权限不足即刻中止。
    static func streamCopyDirectory(
        from source: URL,
        to destination: URL,
        totalAudit: DirectoryAudit,
        token: MigrationCancellationToken,
        requiredMountPath: String? = nil,
        volumeDisplayName: String = "",
        onProgress: @escaping @Sendable (MigrationProgress) -> Void
    ) throws {
        let manager = FileManager.default
        guard let rootStat = lstatInfo(at: source.path), (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw StorageMigrationError.gameDirectoryNotFound
        }

        if manager.fileExists(atPath: destination.path) {
            try manager.removeItem(at: destination)
        }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)

        var visited = Set<DirectoryInodeKey>([DirectoryInodeKey(dev: rootStat.st_dev, ino: rootStat.st_ino)])
        var stack: [(src: URL, dst: URL, depth: Int)] = [(source, destination, 0)]

        let startTime = Date()
        var copiedBytes: Int64 = 0
        var copiedFiles = 0
        var lastEmit = Date.distantPast

        while let current = stack.popLast() {
            if token.isCancelled {
                try? manager.removeItem(at: destination)
                throw StorageMigrationError.cancelled
            }
            if let mountPath = requiredMountPath, !ExternalVolumeMonitor.isVolumeMounted(mountPath: mountPath) {
                throw StorageMigrationError.volumeNotMounted(volumeDisplayName.isEmpty ? mountPath : volumeDisplayName)
            }
            guard current.depth <= maxRecursionDepth else {
                print("[StorageMigration] Max depth reached during copy, skipping: \(current.src.path)")
                continue
            }

            let children: [URL]
            do {
                children = try manager.contentsOfDirectory(at: current.src, includingPropertiesForKeys: nil, options: [])
            } catch {
                if let mountPath = requiredMountPath, !ExternalVolumeMonitor.isVolumeMounted(mountPath: mountPath) {
                    throw StorageMigrationError.volumeNotMounted(volumeDisplayName.isEmpty ? mountPath : volumeDisplayName)
                }
                throw StorageMigrationError.destinationNotWritable
            }

            for item in children {
                if token.isCancelled {
                    try? manager.removeItem(at: destination)
                    throw StorageMigrationError.cancelled
                }
                if let mountPath = requiredMountPath, !ExternalVolumeMonitor.isVolumeMounted(mountPath: mountPath) {
                    throw StorageMigrationError.volumeNotMounted(volumeDisplayName.isEmpty ? mountPath : volumeDisplayName)
                }
                guard let st = lstatInfo(at: item.path) else { continue }
                let mode = st.st_mode & S_IFMT
                let targetItem = current.dst.appendingPathComponent(item.lastPathComponent)

                do {
                    if mode == S_IFLNK {
                        let linkDest = try manager.destinationOfSymbolicLink(atPath: item.path)
                        try manager.createSymbolicLink(atPath: targetItem.path, withDestinationPath: linkDest)
                    } else if mode == S_IFDIR {
                        let inode = DirectoryInodeKey(dev: st.st_dev, ino: st.st_ino)
                        if visited.insert(inode).inserted {
                            try manager.createDirectory(at: targetItem, withIntermediateDirectories: true)
                            stack.append((item, targetItem, current.depth + 1))
                        } else {
                            print("[StorageMigration] Skipping cyclic directory during copy: \(item.path)")
                        }
                    } else if mode == S_IFREG {
                        try manager.copyItem(at: item, to: targetItem)
                        copiedFiles += 1
                        copiedBytes += Int64(st.st_size)
                    }
                } catch {
                    if let mountPath = requiredMountPath, !ExternalVolumeMonitor.isVolumeMounted(mountPath: mountPath) {
                        throw StorageMigrationError.volumeNotMounted(volumeDisplayName.isEmpty ? mountPath : volumeDisplayName)
                    }
                    let nsErr = error as NSError
                    if nsErr.domain == NSCocoaErrorDomain && (nsErr.code == NSFileWriteNoPermissionError || nsErr.code == NSFileWriteVolumeReadOnlyError) {
                        throw StorageMigrationError.destinationNotWritable
                    }
                    throw error
                }

                let now = Date()
                if now.timeIntervalSince(lastEmit) >= 0.05 || copiedFiles == 1 {
                    lastEmit = now
                    let elapsed = max(0.05, now.timeIntervalSince(startTime))
                    let fraction = totalAudit.totalBytes > 0
                        ? min(Double(copiedBytes) / Double(totalAudit.totalBytes), 0.99)
                        : (totalAudit.fileCount > 0 ? min(Double(copiedFiles) / Double(totalAudit.fileCount), 0.99) : 0.5)
                    let bytesPerSec = Double(copiedBytes) / elapsed
                    let remaining = max(0, totalAudit.totalBytes - copiedBytes)
                    let eta: TimeInterval? = bytesPerSec > 1024 ? Double(remaining) / bytesPerSec : nil

                    let isChinese = L10n.savedLanguage() == .chinese
                    onProgress(MigrationProgress(
                        phaseTitle: isChinese ? "正在流式搬迁游戏文件…" : "Streaming game files…",
                        fraction: fraction,
                        copiedBytes: copiedBytes,
                        totalBytes: totalAudit.totalBytes,
                        copiedFiles: copiedFiles,
                        totalFiles: totalAudit.fileCount,
                        etaSeconds: eta,
                        isCancellable: true
                    ))
                }
            }
        }
    }

    /// 迁回本机原子替换事务：
    /// 1. 先二次确认 staging 与外置源完全一致；
    /// 2. 删软链后 moveItem(staging → original)；
    /// 3. moveItem 失败时必须重建指向 externalURL 的软链，绝不删除唯一副本；
    /// 4. 新位置校验通过后才允许清理外置副本（清理失败仅记日志）。
    static func executeReturnSwap(
        stagingURL: URL,
        originalURL: URL,
        externalURL: URL,
        expectedAudit: DirectoryAudit
    ) throws {
        let manager = FileManager.default
        let preAudit = auditDirectory(at: stagingURL)
        guard preAudit == expectedAudit else {
            try? manager.removeItem(at: stagingURL)
            throw StorageMigrationError.verificationMismatch(
                srcFiles: expectedAudit.fileCount,
                dstFiles: preAudit.fileCount,
                srcSymlinks: expectedAudit.symlinkCount,
                dstSymlinks: preAudit.symlinkCount,
                srcBytes: expectedAudit.totalBytes,
                dstBytes: preAudit.totalBytes
            )
        }

        let hadSymlinkOrEntry = manager.fileExists(atPath: originalURL.path)
            || (try? manager.destinationOfSymbolicLink(atPath: originalURL.path)) != nil

        var removedOriginal = false
        do {
            if hadSymlinkOrEntry {
                try manager.removeItem(at: originalURL)
                removedOriginal = true
            }
            try manager.moveItem(at: stagingURL, to: originalURL)
        } catch let moveError {
            // 失败回滚：必须恢复指向外置盘的软链接，绝不删除 externalURL
            if removedOriginal && !manager.fileExists(atPath: originalURL.path)
                && (try? manager.destinationOfSymbolicLink(atPath: originalURL.path)) == nil {
                do {
                    try manager.createSymbolicLink(atPath: originalURL.path, withDestinationPath: externalURL.path)
                    // 软链重建成功且外置副本完整：此时才清理多余的 staging
                    try? manager.removeItem(at: stagingURL)
                    throw StorageMigrationError.atomicSwapFailed(moveError.localizedDescription)
                } catch let rollbackError where !(rollbackError is StorageMigrationError) {
                    // 回滚本身也失败：同时保留外置副本与 staging，记录日志并给出完整恢复路径
                    print("[StorageMigration] CRITICAL rollback failed: \(rollbackError.localizedDescription) | external=\(externalURL.path) | staging=\(stagingURL.path)")
                    throw StorageMigrationError.rollbackFailed(
                        externalPath: externalURL.path,
                        stagingPath: stagingURL.path,
                        detail: "\(moveError.localizedDescription) / \(rollbackError.localizedDescription)"
                    )
                }
            }
            throw StorageMigrationError.atomicSwapFailed(moveError.localizedDescription)
        }

        // 仅当新位置二次校验通过后，才允许删除外置副本；删除失败只记日志，不影响成功状态
        let postAudit = auditDirectory(at: originalURL)
        guard postAudit == expectedAudit else {
            print("[StorageMigration] Post-return verification mismatch; keeping external copy at \(externalURL.path)")
            return
        }
        do {
            try manager.removeItem(at: externalURL)
        } catch {
            print("[StorageMigration] Return succeeded, but cleanup of external copy failed (ignored): \(error.localizedDescription)")
        }
    }

    /// 完整的外置搬家事务（供 StorageMigrationController 与自动化集成测试共用同一生产路径）。
    static func performMigrateToExternal(
        gameKey: String,
        gameTitle: String,
        sourceURL: URL,
        volumeName: String,
        volumeMountPath: String,
        token: MigrationCancellationToken,
        safetyBuffer: Int64 = StorageMigrationWorker.safetyBufferBytes,
        journalDirectory: URL? = nil,
        onProgress: @escaping @Sendable (MigrationProgress) -> Void
    ) throws -> GameMigrationRecord {
        guard MigrationRegistry.record(for: gameKey) == nil else {
            throw StorageMigrationError.alreadyMigrated
        }
        guard ExternalVolumeMonitor.isVolumeMounted(mountPath: volumeMountPath) else {
            throw StorageMigrationError.volumeNotMounted(volumeName)
        }
        guard FileManager.default.isWritableFile(atPath: volumeMountPath) else {
            throw StorageMigrationError.destinationNotWritable
        }

        // 先尝试按事务日志清理上次中断的同游戏残留（例如上次掉盘后重新挂载）
        _ = MigrationJournalStore.recoverPendingJournals(in: journalDirectory)

        // Step 1: 统计源目录体积并校验安全缓冲
        let srcAudit = auditDirectory(at: sourceURL)
        let required = srcAudit.totalBytes + safetyBuffer
        let available = availableSpaceBytes(at: volumeMountPath)
        guard available >= required else {
            throw StorageMigrationError.insufficientSpace(requiredBytes: required, availableBytes: available)
        }

        let vestaGamesRoot = URL(fileURLWithPath: volumeMountPath, isDirectory: true)
            .appendingPathComponent("VestaGames", isDirectory: true)
        try FileManager.default.createDirectory(at: vestaGamesRoot, withIntermediateDirectories: true)
        let destinationURL = vestaGamesRoot.appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)
        let holdURL = sourceURL.deletingLastPathComponent()
            .appendingPathComponent(".vesta-migrate-hold-\(UUID().uuidString)")

        // 事务日志 Phase 1: copying（落盘后再开始复制）
        var journal = MigrationJournal(
            journalID: UUID(),
            gameKey: gameKey,
            gameTitle: gameTitle,
            phase: .copying,
            sourcePath: sourceURL.path,
            externalPath: destinationURL.path,
            holdPath: holdURL.path,
            volumeMountPath: volumeMountPath,
            createdAt: Date(),
            updatedAt: Date()
        )
        MigrationJournalStore.save(journal, in: journalDirectory)

        // Step 2: 后台流式复制到 <ExternalVolume>/VestaGames/<FolderName>
        do {
            try streamCopyDirectory(
                from: sourceURL,
                to: destinationURL,
                totalAudit: srcAudit,
                token: token,
                requiredMountPath: volumeMountPath,
                volumeDisplayName: volumeName,
                onProgress: onProgress
            )
        } catch {
            if ExternalVolumeMonitor.isVolumeMounted(mountPath: volumeMountPath) {
                try? FileManager.default.removeItem(at: destinationURL)
                MigrationJournalStore.remove(for: gameKey, in: journalDirectory)
            }
            throw error
        }

        // Step 3: 三重完整性校验（文件数 + 软链数 + 字节数）
        let isChinese = L10n.savedLanguage() == .chinese
        onProgress(MigrationProgress(
            phaseTitle: isChinese ? "正在执行三重完整性校验…" : "Verifying files, symlinks & bytes…",
            fraction: 0.99,
            copiedBytes: srcAudit.totalBytes,
            totalBytes: srcAudit.totalBytes,
            copiedFiles: srcAudit.fileCount,
            totalFiles: srcAudit.fileCount,
            etaSeconds: nil,
            isCancellable: false
        ))

        let dstAudit = auditDirectory(at: destinationURL)
        guard dstAudit == srcAudit else {
            try? FileManager.default.removeItem(at: destinationURL)
            MigrationJournalStore.remove(for: gameKey, in: journalDirectory)
            throw StorageMigrationError.verificationMismatch(
                srcFiles: srcAudit.fileCount,
                dstFiles: dstAudit.fileCount,
                srcSymlinks: srcAudit.symlinkCount,
                dstSymlinks: dstAudit.symlinkCount,
                srcBytes: srcAudit.totalBytes,
                dstBytes: dstAudit.totalBytes
            )
        }

        // 事务日志 Phase 2: verified
        journal.phase = .verified
        journal.updatedAt = Date()
        MigrationJournalStore.save(journal, in: journalDirectory)

        // Step 4: 原子替换并建立 POSIX 软链接
        let manager = FileManager.default
        do {
            try manager.moveItem(at: sourceURL, to: holdURL)
            try manager.createSymbolicLink(atPath: sourceURL.path, withDestinationPath: destinationURL.path)
            let resolvedLink = try manager.destinationOfSymbolicLink(atPath: sourceURL.path)
            guard resolvedLink == destinationURL.path else {
                throw StorageMigrationError.atomicSwapFailed("Symlink verification mismatch")
            }
            // 事务日志 Phase 3: linked（先落盘再清理 hold）
            journal.phase = .linked
            journal.updatedAt = Date()
            MigrationJournalStore.save(journal, in: journalDirectory)

            journal.phase = .cleaning
            journal.updatedAt = Date()
            MigrationJournalStore.save(journal, in: journalDirectory)

            try? manager.removeItem(at: holdURL)
            MigrationJournalStore.remove(for: gameKey, in: journalDirectory)
        } catch {
            try? manager.removeItem(at: sourceURL)
            if manager.fileExists(atPath: holdURL.path) {
                try? manager.moveItem(at: holdURL, to: sourceURL)
            }
            try? manager.removeItem(at: destinationURL)
            MigrationJournalStore.remove(for: gameKey, in: journalDirectory)
            throw StorageMigrationError.atomicSwapFailed(error.localizedDescription)
        }

        let migrationRecord = GameMigrationRecord(
            gameKey: gameKey,
            gameTitle: gameTitle,
            originalPath: sourceURL.path,
            externalPath: destinationURL.path,
            volumeName: volumeName,
            volumeMountPath: volumeMountPath,
            migratedAt: Date(),
            totalBytes: srcAudit.totalBytes,
            fileCount: srcAudit.fileCount
        )
        MigrationRegistry.save(migrationRecord)
        return migrationRecord
    }

    /// 完整的迁回本机事务（供 StorageMigrationController 与自动化集成测试共用同一生产路径）。
    static func performMigrateBackToLocal(
        record: GameMigrationRecord,
        token: MigrationCancellationToken,
        safetyBuffer: Int64 = StorageMigrationWorker.safetyBufferBytes,
        onProgress: @escaping @Sendable (MigrationProgress) -> Void
    ) throws {
        guard ExternalVolumeMonitor.isVolumeMounted(mountPath: record.volumeMountPath) else {
            throw StorageMigrationError.volumeNotMounted(record.volumeName)
        }
        let externalURL = URL(fileURLWithPath: record.externalPath)
        guard FileManager.default.fileExists(atPath: externalURL.path) else {
            throw StorageMigrationError.gameDirectoryNotFound
        }

        let srcAudit = auditDirectory(at: externalURL)
        let originalURL = URL(fileURLWithPath: record.originalPath)
        let parentDir = originalURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            throw StorageMigrationError.destinationNotWritable
        }
        let required = srcAudit.totalBytes + safetyBuffer
        let available = availableSpaceBytes(at: parentDir.path)
        guard available >= required else {
            throw StorageMigrationError.insufficientSpace(requiredBytes: required, availableBytes: available)
        }

        let stagingURL = parentDir.appendingPathComponent(".vesta-return-\(UUID().uuidString)")
        do {
            try streamCopyDirectory(
                from: externalURL,
                to: stagingURL,
                totalAudit: srcAudit,
                token: token,
                requiredMountPath: record.volumeMountPath,
                volumeDisplayName: record.volumeName,
                onProgress: onProgress
            )
        } catch {
            // 复制阶段中断（如外置盘被强制弹出）：清理不完整的本机半成品，保留原软链与外置盘数据
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }

        try executeReturnSwap(
            stagingURL: stagingURL,
            originalURL: originalURL,
            externalURL: externalURL,
            expectedAudit: srcAudit
        )

        MigrationRegistry.remove(for: record.gameKey)
    }
}

// MARK: - MainActor Controller

@MainActor
final class StorageMigrationController: ObservableObject {
    static let shared = StorageMigrationController()

    @Published private(set) var activeMigrations: [String: MigrationProgress] = [:]
    @Published private(set) var records: [String: GameMigrationRecord] = [:]
    @Published var lastFeedback: (gameKey: String, message: String, isError: Bool)?

    private var cancelTokens: [String: MigrationCancellationToken] = [:]

    private init() {
        reloadRecords()
    }

    func reloadRecords() {
        let all = MigrationRegistry.allRecords()
        records = Dictionary(uniqueKeysWithValues: all.map { ($0.gameKey, $0) })
    }

    func cancelMigration(for gameKey: String) {
        cancelTokens[gameKey]?.cancel()
    }

    func migrateToExternal(program: WindowsApp, volume: ExternalVolumeInfo) {
        let gameKey = GameStorageKey.key(for: program)
        guard activeMigrations[gameKey] == nil else { return }

        let token = MigrationCancellationToken()
        cancelTokens[gameKey] = token
        let isChinese = L10n.savedLanguage() == .chinese
        let gameTitle = program.localizedName(L10n.savedLanguage())
        let installPath = program.exePath
        let platform = program.platform
        let bottle = program.bottle

        activeMigrations[gameKey] = MigrationProgress(
            phaseTitle: isChinese ? "正在校验空间与统计文件…" : "Checking space & auditing files…",
            fraction: 0.02,
            copiedBytes: 0,
            totalBytes: 0,
            copiedFiles: 0,
            totalFiles: 0,
            etaSeconds: nil,
            isCancellable: true
        )

        Task {
            do {
                let record = try await Task.detached(priority: .userInitiated) { () throws -> GameMigrationRecord in
                    guard let sourceURL = StorageMigrationWorker.resolveGameDirectory(
                        installPath: installPath,
                        platform: platform,
                        bottleName: bottle
                    ) else {
                        throw StorageMigrationError.gameDirectoryNotFound
                    }
                    return try StorageMigrationWorker.performMigrateToExternal(
                        gameKey: gameKey,
                        gameTitle: gameTitle,
                        sourceURL: sourceURL,
                        volumeName: volume.name,
                        volumeMountPath: volume.mountPath,
                        token: token
                    ) { progress in
                        Task { @MainActor in
                            StorageMigrationController.shared.activeMigrations[gameKey] = progress
                        }
                    }
                }.value

                records[gameKey] = record
                activeMigrations[gameKey] = nil
                cancelTokens[gameKey] = nil
                ExternalVolumeMonitor.shared.refreshVolumes()
                lastFeedback = (
                    gameKey,
                    isChinese
                        ? "已无损搬家至「\(record.volumeName)」（释放本机 \(BackupManager.sizeText(record.totalBytes))）"
                        : "Migrated safely to \(record.volumeName) (freed \(BackupManager.sizeText(record.totalBytes)))",
                    false
                )
            } catch {
                activeMigrations[gameKey] = nil
                cancelTokens[gameKey] = nil
                lastFeedback = (gameKey, error.localizedDescription, true)
            }
        }
    }

    func migrateBackToLocal(record: GameMigrationRecord) {
        let gameKey = record.gameKey
        guard activeMigrations[gameKey] == nil else { return }

        let token = MigrationCancellationToken()
        cancelTokens[gameKey] = token
        let isChinese = L10n.savedLanguage() == .chinese

        activeMigrations[gameKey] = MigrationProgress(
            phaseTitle: isChinese ? "正在校验本机 SSD 空间…" : "Checking local SSD space…",
            fraction: 0.02,
            copiedBytes: 0,
            totalBytes: record.totalBytes,
            copiedFiles: 0,
            totalFiles: record.fileCount,
            etaSeconds: nil,
            isCancellable: true
        )

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try StorageMigrationWorker.performMigrateBackToLocal(
                        record: record,
                        token: token
                    ) { progress in
                        Task { @MainActor in
                            StorageMigrationController.shared.activeMigrations[gameKey] = progress
                        }
                    }
                }.value

                records[gameKey] = nil
                activeMigrations[gameKey] = nil
                cancelTokens[gameKey] = nil
                ExternalVolumeMonitor.shared.refreshVolumes()
                lastFeedback = (
                    gameKey,
                    isChinese ? "已完整迁回本机内置 SSD。" : "Migrated back to internal SSD safely.",
                    false
                )
            } catch {
                activeMigrations[gameKey] = nil
                cancelTokens[gameKey] = nil
                lastFeedback = (gameKey, error.localizedDescription, true)
            }
        }
    }
}
