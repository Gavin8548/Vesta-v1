//
//  EngineInstallerService.swift
//
//  开源底层引擎一键下载、解压、权限修复、隔离清理与版本管理服务：
//  - 支持 Wine (Gcenx/macOS_Wine_builds)、DXMT (3Shain/dxmt)、DXVK (Gcenx/DXVK-macOS / doitsujin/dxvk)
//  - 支持 Apple D3DMetal (DX12) 从本机 CrossOver / GPTK / Whisky 一键挂载或手动导入 (.dmg / 目录 / Framework)
//  - 实时上报下载进度、已下载字节与速率 (MB/s)，支持随时取消与卸载
//

import Combine
import Foundation

nonisolated struct EngineCatalogItem: Identifiable, Hashable, Sendable {
    let id: String
    let category: EngineCategory
    let folderName: String
    let githubRepos: [String]
    let titleZH: String
    let titleEN: String
    let subtitleZH: String
    let subtitleEN: String
    let estimatedSizeText: String
    let requiresLocalOrManualImport: Bool

    func localizedTitle(_ language: AppLanguage) -> String {
        language == .chinese ? titleZH : titleEN
    }

    func localizedSubtitle(_ language: AppLanguage) -> String {
        language == .chinese ? subtitleZH : subtitleEN
    }

    static let catalog: [EngineCatalogItem] = [
        EngineCatalogItem(
            id: "wine",
            category: .wine,
            folderName: "Wine",
            githubRepos: ["Gcenx/macOS_Wine_builds"],
            titleZH: "Vesta 推荐 Wine 运行时",
            titleEN: "Vesta Recommended Wine Runtime",
            subtitleZH: "macOS 开源 Wine 运行环境，负责 Windows 进程与系统 API 兼容执行。",
            subtitleEN: "Open-source Wine runtime for macOS to execute Windows processes and Win32 APIs.",
            estimatedSizeText: "~180 MB",
            requiresLocalOrManualImport: false
        ),
        EngineCatalogItem(
            id: "dxmt",
            category: .dxmt,
            folderName: "DXMT",
            githubRepos: ["3Shain/dxmt"],
            titleZH: "DXMT (DX11 → Metal 高性能转换层)",
            titleEN: "DXMT (DX11 → Metal Translation)",
            subtitleZH: "针对 Apple Silicon 原生 Metal 优化的 DirectX 11 转换层，高帧率低开销。",
            subtitleEN: "Native Metal DirectX 11 translation layer optimized for Apple Silicon.",
            estimatedSizeText: "~12 MB",
            requiresLocalOrManualImport: false
        ),
        EngineCatalogItem(
            id: "dxvk",
            category: .dxvk,
            folderName: "DXVK",
            githubRepos: ["Gcenx/DXVK-macOS", "doitsujin/dxvk"],
            titleZH: "DXVK + MoltenVK (DX9-11 → Vulkan)",
            titleEN: "DXVK + MoltenVK (DX9-11 → Vulkan)",
            subtitleZH: "成熟稳定的 DirectX 9/10/11 转换层，适合经典游戏与老引擎兼容。",
            subtitleEN: "Mature DirectX 9/10/11 translation layer for broad game compatibility.",
            estimatedSizeText: "~18 MB",
            requiresLocalOrManualImport: false
        ),
        EngineCatalogItem(
            id: "d3dmetal",
            category: .d3dmetal,
            folderName: "D3DMetal",
            githubRepos: [],
            titleZH: "Apple D3DMetal (DX12 核心引擎)",
            titleEN: "Apple D3DMetal (DX12 Core)",
            subtitleZH: "Apple 官方 DirectX 12 转 Metal 核心组件；可从本机 CrossOver/GPTK 一键复用或手动导入。",
            subtitleEN: "Apple's DirectX 12 to Metal engine; reuse from local CrossOver/GPTK or import manually.",
            estimatedSizeText: "本机复用 / 导入",
            requiresLocalOrManualImport: true
        )
    ]
}

nonisolated struct EngineRemoteReleaseInfo: Sendable {
    let tagName: String
    let assetName: String
    let downloadURL: URL
    let assetSizeBytes: Int64
}

nonisolated enum EngineInstallPhase: Equatable, Sendable {
    case idle
    case fetchingRelease
    case downloading
    case extracting
    case configuring
    case installed
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .fetchingRelease, .downloading, .extracting, .configuring:
            return true
        default:
            return false
        }
    }
}

struct EngineInstallProgress: Equatable, Sendable {
    var phase: EngineInstallPhase = .idle
    var fraction: Double = 0
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var bytesPerSecond: Double = 0
}

// MARK: - Nonisolated URLSession Download Bridge

private nonisolated final class EngineDownloadBridge: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var lastSampleTime = Date()
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0
    private var continuation: CheckedContinuation<URL, Error>?
    private var onProgress: @Sendable (Int64, Int64, Double) -> Void

    init(onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void) {
        self.onProgress = onProgress
        super.init()
    }

    func download(url: URL) async throws -> (URL, URLSessionDownloadTask) {
        var request = URLRequest(url: url)
        request.setValue("Vesta-EngineInstaller/1.0", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            let fileURL = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                self.lock.lock()
                self.continuation = cont
                self.lastSampleTime = Date()
                self.lastSampleBytes = 0
                self.smoothedSpeed = 0
                self.lock.unlock()
                task.resume()
            }
            session.finishTasksAndInvalidate()
            return (fileURL, task)
        } onCancel: {
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        var speed: Double = 0
        lock.lock()
        let elapsed = now.timeIntervalSince(lastSampleTime)
        if elapsed >= 0.25 {
            let delta = max(0, totalBytesWritten - lastSampleBytes)
            let instant = Double(delta) / elapsed
            smoothedSpeed = smoothedSpeed == 0 ? instant : (smoothedSpeed * 0.65 + instant * 0.35)
            lastSampleTime = now
            lastSampleBytes = totalBytesWritten
        }
        speed = smoothedSpeed
        lock.unlock()
        onProgress(totalBytesWritten, totalBytesExpectedToWrite, speed)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // 必须同步移动到临时目录，否则系统回调返回后即删除 location
        let tempDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("vesta-engine-\(UUID().uuidString)-\(downloadTask.originalRequest?.url?.lastPathComponent ?? "archive")")
        do {
            try? FileManager.default.removeItem(at: tempDest)
            try FileManager.default.moveItem(at: location, to: tempDest)
            resolve(with: .success(tempDest))
        } catch {
            resolve(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            resolve(with: .failure(error))
        }
    }

    private func resolve(with result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

// MARK: - MainActor EngineInstallerService

@MainActor
final class EngineInstallerService: ObservableObject {
    static let shared = EngineInstallerService()

    @Published var progressByID: [String: EngineInstallProgress] = [:]
    @Published var remoteInfoByID: [String: EngineRemoteReleaseInfo] = [:]
    @Published var lastActionMessage: String = ""

    private var activeTasks: [String: Task<Void, Never>] = [:]

    private init() {}

    func progress(for id: String) -> EngineInstallProgress {
        progressByID[id] ?? EngineInstallProgress()
    }

    /// 预取开源引擎在 GitHub Releases 上的最新版本与包体大小。
    func refreshRemoteCatalogInfo() {
        for item in EngineCatalogItem.catalog where !item.githubRepos.isEmpty {
            if remoteInfoByID[item.id] != nil { continue }
            Task {
                if let info = try? await Self.fetchLatestRelease(for: item) {
                    remoteInfoByID[item.id] = info
                }
            }
        }
    }

    /// 一键下载并安装指定开源组件。
    func startInstall(item: EngineCatalogItem, onFinished: @escaping () -> Void) {
        guard !progress(for: item.id).phase.isBusy else { return }
        guard !item.requiresLocalOrManualImport else { return }

        progressByID[item.id] = EngineInstallProgress(phase: .fetchingRelease, fraction: 0.02)

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let release: EngineRemoteReleaseInfo
                if let cached = self.remoteInfoByID[item.id] {
                    release = cached
                } else {
                    release = try await Self.fetchLatestRelease(for: item)
                    self.remoteInfoByID[item.id] = release
                }

                try Task.checkCancellation()
                self.progressByID[item.id] = EngineInstallProgress(
                    phase: .downloading,
                    fraction: 0,
                    downloadedBytes: 0,
                    totalBytes: release.assetSizeBytes,
                    bytesPerSecond: 0
                )

                let itemID = item.id
                let expectedBytes = release.assetSizeBytes
                let bridge = EngineDownloadBridge { [weak self] downloaded, total, speed in
                    guard let self else { return }
                    let resolvedTotal = total > 0 ? total : expectedBytes
                    let frac = resolvedTotal > 0 ? min(1.0, Double(downloaded) / Double(resolvedTotal)) : 0
                    Task { @MainActor in
                        self.progressByID[itemID] = EngineInstallProgress(
                            phase: .downloading,
                            fraction: frac,
                            downloadedBytes: downloaded,
                            totalBytes: resolvedTotal,
                            bytesPerSecond: speed
                        )
                    }
                }

                let (archiveURL, _) = try await bridge.download(url: release.downloadURL)
                try Task.checkCancellation()

                self.progressByID[item.id] = EngineInstallProgress(
                    phase: .extracting,
                    fraction: 0.85,
                    downloadedBytes: release.assetSizeBytes,
                    totalBytes: release.assetSizeBytes,
                    bytesPerSecond: 0
                )

                let targetDir = EngineSelectionStore.enginesRoot
                    .appendingPathComponent(item.folderName, isDirectory: true)

                try await Task.detached(priority: .userInitiated) {
                    try Self.extractAndFinalize(
                        archiveURL: archiveURL,
                        assetName: release.assetName,
                        targetDir: targetDir,
                        item: item,
                        release: release
                    )
                }.value

                self.progressByID[item.id] = EngineInstallProgress(
                    phase: .installed,
                    fraction: 1.0,
                    downloadedBytes: release.assetSizeBytes,
                    totalBytes: release.assetSizeBytes,
                    bytesPerSecond: 0
                )
                self.lastActionMessage = "\(item.titleZH) \(release.tagName) 安装完成"
                self.activeTasks.removeValue(forKey: item.id)
                onFinished()
            } catch is CancellationError {
                self.progressByID[item.id] = EngineInstallProgress(phase: .idle)
                self.activeTasks.removeValue(forKey: item.id)
            } catch {
                self.progressByID[item.id] = EngineInstallProgress(phase: .failed(error.localizedDescription))
                self.activeTasks.removeValue(forKey: item.id)
            }
        }
        activeTasks[item.id] = task
    }

    func cancelInstall(id: String) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        progressByID[id] = EngineInstallProgress(phase: .idle)
    }

    /// 卸载由 Vesta 托管的引擎目录（~/Library/Application Support/Vesta/Engines/<folderName>）。
    func uninstall(folderName: String, onFinished: @escaping () -> Void) {
        let dir = EngineSelectionStore.enginesRoot.appendingPathComponent(folderName, isDirectory: true)
        Task {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: dir)
            }.value
            if let item = EngineCatalogItem.catalog.first(where: { $0.folderName == folderName }) {
                progressByID[item.id] = EngineInstallProgress(phase: .idle)
            }
            onFinished()
        }
    }

    /// 将本机已有 D3DMetal（CrossOver / Homebrew GPTK / 用户手动选择的目录或 .dmg）挂载/复制到 Vesta 托管目录。
    func mountLocalD3DMetal(from sourceURL: URL, onFinished: @escaping (Result<String, Error>) -> Void) {
        progressByID["d3dmetal"] = EngineInstallProgress(phase: .configuring, fraction: 0.5)
        let targetDir = EngineSelectionStore.enginesRoot.appendingPathComponent("D3DMetal", isDirectory: true)

        Task {
            do {
                let version = try await Task.detached(priority: .userInitiated) {
                    try Self.copyD3DMetal(from: sourceURL, to: targetDir)
                }.value
                progressByID["d3dmetal"] = EngineInstallProgress(phase: .installed, fraction: 1.0)
                lastActionMessage = "Apple D3DMetal (\(version)) 已挂载至 Vesta 引擎库"
                onFinished(.success(version))
            } catch {
                progressByID["d3dmetal"] = EngineInstallProgress(phase: .failed(error.localizedDescription))
                onFinished(.failure(error))
            }
        }
    }

    // MARK: - GitHub Releases Query

    private nonisolated static func fetchLatestRelease(for item: EngineCatalogItem) async throws -> EngineRemoteReleaseInfo {
        var lastError: Error = NSError(domain: "EngineInstaller", code: 404, userInfo: [
            NSLocalizedDescriptionKey: "未找到可用发行版本"
        ])

        for repo in item.githubRepos {
            guard let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { continue }
            var request = URLRequest(url: apiURL)
            request.timeoutInterval = 20
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Vesta-EngineInstaller/1.0", forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(domain: "EngineInstaller", code: http.statusCode, userInfo: [
                        NSLocalizedDescriptionKey: "GitHub API 返回状态码 \(http.statusCode)"
                    ])
                }
                let decoded = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
                if let asset = selectBestAsset(from: decoded.assets, category: item.category),
                   let url = URL(string: asset.browserDownloadURL) {
                    return EngineRemoteReleaseInfo(
                        tagName: decoded.tagName,
                        assetName: asset.name,
                        downloadURL: url,
                        assetSizeBytes: asset.size
                    )
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private nonisolated static func selectBestAsset(
        from assets: [GitHubReleasePayload.Asset],
        category: EngineCategory
    ) -> GitHubReleasePayload.Asset? {
        let supportedExts = [".tar.xz", ".tar.gz", ".tgz", ".txz", ".zip"]
        let candidates = assets.filter { asset in
            let lower = asset.name.lowercased()
            return supportedExts.contains(where: { lower.hasSuffix($0) })
        }
        switch category {
        case .wine:
            if let exact = candidates.first(where: {
                let l = $0.name.lowercased()
                return (l.contains("wine") || l.contains("crossover") || l.contains("staging")) && !l.contains("source")
            }) {
                return exact
            }
        case .dxmt:
            if let exact = candidates.first(where: {
                let l = $0.name.lowercased()
                return l.contains("dxmt") && !l.contains("debug")
            }) {
                return exact
            }
        case .dxvk:
            if let exact = candidates.first(where: {
                let l = $0.name.lowercased()
                return l.contains("dxvk") && !l.contains("native") && !l.contains("src")
            }) {
                return exact
            }
        case .d3dmetal:
            break
        }
        return candidates.first
    }

    // MARK: - Extraction, Quarantine Removal & Permissions

    private nonisolated static func extractAndFinalize(
        archiveURL: URL,
        assetName: String,
        targetDir: URL,
        item: EngineCatalogItem,
        release: EngineRemoteReleaseInfo
    ) throws {
        defer { try? FileManager.default.removeItem(at: archiveURL) }

        let fm = FileManager.default
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vesta-extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let lowerName = assetName.lowercased()
        if lowerName.hasSuffix(".zip") {
            try runTool("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, stagingDir.path])
        } else {
            try runTool("/usr/bin/tar", arguments: ["-xf", archiveURL.path, "-C", stagingDir.path])
        }

        // 若压缩包内只有一个顶层目录，则展开该顶层目录内容以保持结构整洁
        let topItems = (try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let sourceRoot: URL
        if topItems.count == 1,
           (try? topItems[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            sourceRoot = topItems[0]
        } else {
            sourceRoot = stagingDir
        }

        if fm.fileExists(atPath: targetDir.path) {
            try fm.removeItem(at: targetDir)
        }
        try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: sourceRoot, to: targetDir)

        // 1. 写入 version.json
        let manifest = EngineVersionManifest(
            id: item.id,
            name: item.titleEN,
            version: release.tagName,
            installedAt: Date(),
            sourceURL: release.downloadURL.absoluteString
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let manifestData = try? encoder.encode(manifest) {
            try? manifestData.write(to: targetDir.appendingPathComponent("version.json"))
        }

        // 2. 清除 macOS Gatekeeper com.apple.quarantine 隔离属性
        _ = try? runTool("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", targetDir.path])

        // 3. 修复 bin/ 下核心二进制可执行权限
        fixExecutablePermissions(in: targetDir)

        // 4. 若为 Wine，确保 wine64 存在或建立软链
        if item.category == .wine {
            _ = WineLocator.resolveWine64(in: targetDir)
        }
    }

    private nonisolated static func copyD3DMetal(from sourceURL: URL, to targetDir: URL) throws -> String {
        let fm = FileManager.default
        let ext = sourceURL.pathExtension.lowercased()

        if ext == "dmg" {
            let mountPoint = FileManager.default.temporaryDirectory
                .appendingPathComponent("vesta-dmg-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try runTool("/usr/bin/hdiutil", arguments: ["attach", sourceURL.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path])
            defer {
                _ = try? runTool("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"])
                try? fm.removeItem(at: mountPoint)
            }
            return try copyD3DMetalContents(from: mountPoint, to: targetDir)
        } else {
            return try copyD3DMetalContents(from: sourceURL, to: targetDir)
        }
    }

    private nonisolated static func copyD3DMetalContents(from sourceRoot: URL, to targetDir: URL) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: targetDir.path) {
            try fm.removeItem(at: targetDir)
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let sourcePath = sourceRoot.path
        if sourceRoot.lastPathComponent == "D3DMetal.framework" {
            let dest = targetDir.appendingPathComponent("D3DMetal.framework", isDirectory: true)
            try runTool("/usr/bin/ditto", arguments: [sourcePath, dest.path])
        } else {
            // 拷贝目录内容（支持 GPTK lib/external、CrossOver apple_gptk、或 DMG 内的 redist/lib）
            let subCandidates = [
                sourceRoot.appendingPathComponent("redist/lib/external", isDirectory: true),
                sourceRoot.appendingPathComponent("lib/external", isDirectory: true),
                sourceRoot
            ]
            let chosen = subCandidates.first(where: { fm.fileExists(atPath: $0.path) }) ?? sourceRoot
            try runTool("/usr/bin/ditto", arguments: [chosen.path, targetDir.path])
        }

        _ = try? runTool("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", targetDir.path])

        let version = "Mounted"
        let manifest = EngineVersionManifest(
            id: "d3dmetal",
            name: "Apple D3DMetal",
            version: version,
            installedAt: Date(),
            sourceURL: sourceRoot.path
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: targetDir.appendingPathComponent("version.json"))
        }
        return version
    }

    private nonisolated static func fixExecutablePermissions(in root: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return
        }
        for case let fileURL as URL in enumerator {
            let parentName = fileURL.deletingLastPathComponent().lastPathComponent
            let name = fileURL.lastPathComponent.lowercased()
            if parentName == "bin" || name == "wine" || name == "wine64" || name == "wineserver" {
                _ = try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fileURL.path)
            }
        }
    }

    @discardableResult
    private nonisolated static func runTool(_ launchPath: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: outputData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw NSError(domain: "EngineInstaller", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: output.isEmpty ? "执行 \(launchPath) 失败 (\(process.terminationStatus))" : output
            ])
        }
        return output
    }
}

private nonisolated struct GitHubReleasePayload: Decodable, Sendable {
    let tagName: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }

    struct Asset: Decodable, Sendable {
        let name: String
        let size: Int64
        let browserDownloadURL: String

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadURL = "browser_download_url"
        }
    }
}
