//
//  GameSaveScannerService.swift
//
//  智能游戏存档路径扫描、模糊打分匹配与本地持久化绑定。
//

import Foundation

nonisolated struct SaveCandidate: Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    let folderName: String
    let score: Int
    let sourceCategory: String
    let byteCount: Int64
    let fileCount: Int
    let lastModified: Date?
}

nonisolated struct SaveDirectoryStats: Equatable, Sendable {
    let path: String
    let exists: Bool
    let byteCount: Int64
    let fileCount: Int
    let lastModified: Date?
}

nonisolated enum GameStorageKey {
    /// 生成稳定且跨重启一致的游戏唯一键（优先 Steam AppID，其次规范化游戏名）。
    static func key(for program: WindowsApp) -> String {
        let steam = program.steamAppID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !steam.isEmpty {
            return "steam_\(steam)"
        }
        return sanitized(program.name)
    }

    static func key(name: String, steamAppID: String? = nil) -> String {
        let steam = steamAppID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !steam.isEmpty {
            return "steam_\(steam)"
        }
        return sanitized(name)
    }

    static func sanitized(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if collapsed.isEmpty {
            return "game_\(abs(raw.hashValue))"
        }
        return String(collapsed.prefix(64))
    }
}

nonisolated enum GameSavePathStore {
    private static let lock = NSLock()
    private static let defaultsKey = "Vesta.saveTimeMachine.bindings"

    private static var indexFileURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vesta/SaveBackups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("save_bindings.json")
    }

    static func savedPath(for gameKey: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let map = loadAllLocked()
        guard let path = map[gameKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return nil
        }
        return path
    }

    static func savePath(_ path: String, for gameKey: String) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadAllLocked()
        map[gameKey] = path
        persistLocked(map)
    }

    static func clearPath(for gameKey: String) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadAllLocked()
        map.removeValue(forKey: gameKey)
        persistLocked(map)
    }

    private static func loadAllLocked() -> [String: String] {
        if let data = try? Data(contentsOf: indexFileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            return decoded
        }
        return (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
    }

    private static func persistLocked(_ map: [String: String]) {
        UserDefaults.standard.set(map, forKey: defaultsKey)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: indexFileURL, options: .atomic)
        }
    }
}

nonisolated enum GameSaveScannerService {
    private static let saveSubfolderNames: Set<String> = [
        "save", "saves", "savedata", "savegames", "saved", "userdata", "profile", "profiles"
    ]

    private static let saveFileExtensions: Set<String> = [
        "sav", "save", "sl2", "dat", "bin", "slot", "ess", "fos", "json", "xml", "cfg", "bak", "vdf"
    ]

    private static let ignoredFolderNames: Set<String> = [
        "microsoft", "windows", "temp", "cache", "crashdumps", "packages", "intel", "nvidia",
        "amd", "dxvk", "vkd3d-proton", "d3dscache", "apple", "steam", "common", "shadercache"
    ]

    static func inspectDirectory(at path: String) -> SaveDirectoryStats {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            return SaveDirectoryStats(path: expanded, exists: false, byteCount: 0, fileCount: 0, lastModified: nil)
        }
        let metrics = measureFolder(URL(fileURLWithPath: expanded, isDirectory: true), maxFiles: 25_000)
        return SaveDirectoryStats(
            path: expanded,
            exists: true,
            byteCount: metrics.bytes,
            fileCount: metrics.files,
            lastModified: metrics.latestDate
        )
    }

    /// 自动探测多层级容器与本机存档路径，并按游戏名称/发行商关键词评分排序返回候选列表。
    static func scanCandidates(
        gameName: String,
        publisher: String,
        steamAppID: String?,
        platform: AppPlatform,
        bottleName: String?,
        installPath: String
    ) -> [SaveCandidate] {
        let keywords = buildKeywords(gameName: gameName, publisher: publisher, steamAppID: steamAppID)
        var candidates: [SaveCandidate] = []
        var seenPaths = Set<String>()

        func consider(url: URL, category: String, baseBonus: Int = 0) {
            let stdPath = url.standardizedFileURL.path
            guard seenPaths.insert(stdPath).inserted else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: stdPath, isDirectory: &isDir), isDir.boolValue else { return }
            let name = url.lastPathComponent
            let lower = name.lowercased()
            if ignoredFolderNames.contains(lower) || lower.hasPrefix(".") { return }

            let matchScore = scoreFolderName(name, against: keywords) + baseBonus
            guard matchScore > 0 else { return }

            let metrics = measureFolder(url, maxFiles: 4000)
            guard metrics.files > 0 || baseBonus >= 45 else { return }

            var finalScore = matchScore
            if metrics.hasSaveLikeFiles { finalScore += 22 }
            if let modified = metrics.latestDate, Date().timeIntervalSince(modified) < 30 * 24 * 3600 {
                finalScore += 10
            }

            candidates.append(SaveCandidate(
                path: stdPath,
                folderName: name,
                score: finalScore,
                sourceCategory: category,
                byteCount: metrics.bytes,
                fileCount: metrics.files,
                lastModified: metrics.latestDate
            ))
        }

        // 1. 扫描容器 drive_c 下的高概率用户存档目录
        for driveC in resolveDriveCRoots(bottleName: bottleName) {
            let usersDir = driveC.appendingPathComponent("users", isDirectory: true)
            let userFolders = immediateSubdirectories(of: usersDir)
            for userDir in userFolders {
                let searchRoots: [(String, String, Int)] = [
                    ("Documents/My Games", "My Games", 20),
                    ("Documents", "Documents", 10),
                    ("Saved Games", "Saved Games", 24),
                    ("AppData/Local", "AppData/Local", 12),
                    ("AppData/LocalLow", "AppData/LocalLow", 16),
                    ("AppData/Roaming", "AppData/Roaming", 12)
                ]
                for (relPath, label, bonus) in searchRoots {
                    let parent = userDir.appendingPathComponent(relPath, isDirectory: true)
                    for child in immediateSubdirectories(of: parent) {
                        consider(url: child, category: label, baseBonus: bonus)
                        // AppData/LocalLow/<Publisher>/<Game> 二级目录探测
                        if relPath == "AppData/LocalLow" || relPath == "AppData/Local" || relPath == "Documents/My Games" {
                            let childScore = scoreFolderName(child.lastPathComponent, against: keywords)
                            if childScore >= 15 {
                                for grandChild in immediateSubdirectories(of: child) {
                                    consider(url: grandChild, category: label, baseBonus: bonus + 8)
                                }
                            }
                        }
                    }
                }
            }
        }

        // 2. 扫描游戏本体安装目录下的 Save / Saves / SaveData / userdata / Profile
        if let gameFolder = resolveGameInstallFolder(installPath: installPath, bottleName: bottleName, platform: platform) {
            for child in immediateSubdirectories(of: gameFolder) {
                let lower = child.lastPathComponent.lowercased()
                if saveSubfolderNames.contains(lower) || lower.contains("save") {
                    consider(url: child, category: "Game Folder", baseBonus: 55)
                }
            }
        }

        // 3. macOS 原生游戏：额外扫描 ~/Library/Application Support 与 ~/Documents
        if platform == .macOS {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let macRoots: [(URL, String, Int)] = [
                (home.appendingPathComponent("Library/Application Support", isDirectory: true), "macOS AppSupport", 18),
                (home.appendingPathComponent("Documents", isDirectory: true), "macOS Documents", 14)
            ]
            for (root, label, bonus) in macRoots {
                for child in immediateSubdirectories(of: root) {
                    consider(url: child, category: label, baseBonus: bonus)
                }
            }
        }

        return candidates
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return (lhs.lastModified ?? .distantPast) > (rhs.lastModified ?? .distantPast)
            }
            .prefix(8)
            .map { $0 }
    }

    // MARK: - Helpers

    private static func resolveDriveCRoots(bottleName: String?) -> [URL] {
        var roots: [URL] = []
        var seen = Set<String>()

        func appendDrive(_ driveC: URL) {
            let std = driveC.standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue else { return }
            if seen.insert(std).inserted {
                roots.append(URL(fileURLWithPath: std, isDirectory: true))
            }
        }

        // Vesta 默认容器
        let defaultPrefix = WinePrefixStore.resolve()
        appendDrive(defaultPrefix.appendingPathComponent("drive_c", isDirectory: true))

        // 指定名称的瓶子
        if let bottleName, !bottleName.isEmpty {
            for drive in AppLauncher.driveRoots(named: bottleName) {
                appendDrive(drive)
            }
        }
        return roots
    }

    private static func resolveGameInstallFolder(installPath: String, bottleName: String?, platform: AppPlatform) -> URL? {
        let trimmed = installPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if platform == .macOS || !AppLauncher.looksLikeWindowsPath(trimmed) {
            let expanded = (trimmed as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
            return isDir.boolValue ? url : url.deletingLastPathComponent()
        }
        // Windows 路径映射到 drive_c
        var rel = trimmed.replacingOccurrences(of: "\\", with: "/")
        if let colon = rel.firstIndex(of: ":") {
            rel = String(rel[rel.index(after: colon)...])
        }
        while rel.hasPrefix("/") { rel.removeFirst() }
        for drive in resolveDriveCRoots(bottleName: bottleName) {
            let full = drive.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: full.path) {
                return full.deletingLastPathComponent()
            }
        }
        return nil
    }

    private static func immediateSubdirectories(of url: URL) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    private struct KeywordSet {
        let fullNormalized: [String]
        let tokens: [String]
        let publisherTokens: [String]
        let steamID: String
    }

    private static func buildKeywords(gameName: String, publisher: String, steamAppID: String?) -> KeywordSet {
        let stripped = gameName
            .replacingOccurrences(of: "(", with: " ")
            .replacingOccurrences(of: ")", with: " ")
            .replacingOccurrences(of: "（", with: " ")
            .replacingOccurrences(of: "）", with: " ")
            .replacingOccurrences(of: "：", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        let rawParts = stripped.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let stopWords: Set<String> = ["the", "of", "and", "native", "apple", "silicon", "edition", "cut", "director", "win64", "game"]
        let tokens = rawParts
            .map { normalize($0) }
            .filter { $0.count >= 2 && !stopWords.contains($0) }

        var fullForms: [String] = [normalize(gameName)]
        if let open = gameName.firstIndex(of: "("), let close = gameName.lastIndex(of: ")"), open < close {
            let inside = String(gameName[gameName.index(after: open)..<close])
            fullForms.append(normalize(inside))
            let outside = String(gameName[..<open])
            fullForms.append(normalize(outside))
        }
        let pubTokens = publisher
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { normalize(String($0)) }
            .filter { $0.count >= 3 }

        return KeywordSet(
            fullNormalized: Array(Set(fullForms.filter { $0.count >= 3 })),
            tokens: Array(Set(tokens)),
            publisherTokens: Array(Set(pubTokens)),
            steamID: steamAppID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        )
    }

    private static func scoreFolderName(_ folderName: String, against keywords: KeywordSet) -> Int {
        let norm = normalize(folderName)
        guard norm.count >= 2 else { return 0 }
        var score = 0
        if !keywords.steamID.isEmpty && norm == keywords.steamID {
            score += 120
        }
        for full in keywords.fullNormalized {
            if norm == full {
                score = max(score, 110)
            } else if norm.contains(full) || full.contains(norm) {
                if min(norm.count, full.count) >= 4 {
                    score = max(score, 75)
                }
            }
        }
        var tokenHits = 0
        for token in keywords.tokens where token.count >= 3 {
            if norm.contains(token) {
                tokenHits += 1
            }
        }
        score += min(tokenHits * 28, 70)

        for pub in keywords.publisherTokens {
            if norm.contains(pub) {
                score += 18
                break
            }
        }
        return score
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func measureFolder(_ url: URL, maxFiles: Int) -> (bytes: Int64, files: Int, latestDate: Date?, hasSaveLikeFiles: Bool) {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return (0, 0, nil, false)
        }
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var latest: Date?
        var hasSaveExt = false

        for case let item as URL in enumerator {
            guard let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            totalFiles += 1
            totalBytes += Int64(vals.fileSize ?? 0)
            if let mod = vals.contentModificationDate {
                if latest == nil || mod > latest! {
                    latest = mod
                }
            }
            if !hasSaveExt && saveFileExtensions.contains(item.pathExtension.lowercased()) {
                hasSaveExt = true
            }
            if totalFiles >= maxFiles { break }
        }
        return (totalBytes, totalFiles, latest, hasSaveExt)
    }
}
