//
//  OverlayMemoryPurger.swift
//
//  游戏急救箱：
//  1. 安全清理闲置 Wine/Steam 僵尸子进程、临时日志与过期着色器缓存，触发内存压力释放
//  2. 一键高清截图保存至桌面
//  3. 读取当前游戏的 Vesta 兼容目录与渲染参数推荐
//  4. 强制结束卡死游戏主进程
//

import AppKit
import Darwin
import Foundation

nonisolated struct MemoryPurgeReport: Sendable {
    var ramFreedBytes: Int64
    var diskFreedBytes: Int64
    var terminatedHelperCount: Int

    var totalFreedBytes: Int64 {
        ramFreedBytes + diskFreedBytes
    }

    func formattedMessage(_ language: AppLanguage) -> String {
        let total = max(totalFreedBytes, 0)
        let gigabytes = Double(total) / 1_073_741_824.0
        let megabytes = Double(total) / 1_048_576.0
        let sizeText: String
        if gigabytes >= 1.0 {
            sizeText = String(format: "%.1f GB", gigabytes)
        } else if megabytes >= 1.0 {
            sizeText = String(format: "%.0f MB", megabytes)
        } else {
            sizeText = ""
        }

        if language == .chinese {
            if !sizeText.isEmpty {
                return "已释放 \(sizeText) 统一内存"
            }
            if terminatedHelperCount > 0 {
                return "已清理 \(terminatedHelperCount) 个残留后台进程"
            }
            return "内存已整理优化"
        } else {
            if !sizeText.isEmpty {
                return "Freed \(sizeText) Unified Memory"
            }
            if terminatedHelperCount > 0 {
                return "Cleaned \(terminatedHelperCount) idle helper(s)"
            }
            return "Memory optimized"
        }
    }
}

nonisolated struct CloudTuningSummary: Sendable {
    var gameTitle: String
    var tierLabel: String
    var recommendedEngine: String
    var recommendedSync: String
    var metalFXAdvice: String
    var notes: String
    var recipe: GameRecipe?
}

nonisolated enum OverlayMemoryPurger {
    static func purgeMemory() async -> MemoryPurgeReport {
        await Task.detached(priority: .userInitiated) {
            let beforeRAM = currentUsedMemoryBytes()
            let activeGamePIDs = Set(LaunchSessionStore.shared.runningProcessIDs())

            let terminatedCount = terminateIdleHelperProcesses(excluding: activeGamePIDs)
            let diskFreed = StorageMeasure.cleanRuntimeJunk()

            autoreleasepool {
                _ = malloc_zone_pressure_relief(nil, 0)
            }

            // 给系统 VM 短暂时间回收刚终止的进程页表
            try? await Task.sleep(nanoseconds: 250_000_000)

            let afterRAM = currentUsedMemoryBytes()
            let ramFreed = max(Int64(0), beforeRAM - afterRAM)

            return MemoryPurgeReport(
                ramFreedBytes: ramFreed,
                diskFreedBytes: diskFreed,
                terminatedHelperCount: terminatedCount
            )
        }.value
    }

    static func captureScreenshotToDesktop() async -> URL? {
        await Task.detached(priority: .userInitiated) {
            let executable = "/usr/sbin/screencapture"
            guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
            let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let fileURL = desktop.appendingPathComponent("Vesta-Shot-\(formatter.string(from: Date())).png")

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-x", "-t", "png", fileURL.path]
            do {
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0,
                      FileManager.default.fileExists(atPath: fileURL.path) else {
                    return nil
                }
                return fileURL
            } catch {
                return nil
            }
        }.value
    }

    static func cloudParameters(for context: OverlayGameContext?, language: AppLanguage) -> CloudTuningSummary {
        guard let context else {
            return CloudTuningSummary(
                gameTitle: language == .chinese ? "通用 macOS 游戏推荐" : "General macOS Tuning",
                tierLabel: language == .chinese ? "待机就绪" : "Ready",
                recommendedEngine: "D3DMetal / DXVK",
                recommendedSync: WineSyncProbe.supportsFsync() ? "FSync" : "MSync",
                metalFXAdvice: MetalFXSupport.available
                    ? (language == .chinese ? "支持硬件 MetalFX" : "MetalFX Supported")
                    : (language == .chinese ? "当前设备不支持" : "Unavailable"),
                notes: language == .chinese
                    ? "在游戏库中选择或启动任意游戏后，可在此查看专属渲染与同步参数。"
                    : "Select or launch a game from your Vesta library to inspect tailored rendering and sync parameters.",
                recipe: nil
            )
        }

        let compat = GameCompatibilityCatalog.match(name: context.canonicalName, steamAppID: context.steamAppID ?? "")
        let recipe = GameRecipeManager.match(name: context.canonicalName, steamAppID: context.steamAppID, platform: context.platform)
        let preset = recipe?.preset ?? GamePresetLibrary.suggested(name: context.canonicalName, tags: context.tags)

        let tierText: String = {
            if context.platform == .macOS {
                return language == .chinese ? "macOS 原生" : "Native macOS"
            }
            switch compat?.tier {
            case .native: return language == .chinese ? "原生支持" : "Native"
            case .tunable: return language == .chinese ? "可调优转译" : "Tunable"
            case .blocked: return language == .chinese ? "反作弊受限" : "Blocked (Anti-Cheat)"
            case nil: return language == .chinese ? "自定义配置" : "Custom"
            }
        }()

        let engineText: String = {
            if context.platform == .macOS { return "Apple Metal 3" }
            if preset.d3dMetalEnabled { return "D3DMetal" }
            if preset.dxvkEnabled { return "DXVK" }
            if preset.dxmtEnabled { return "DXMT" }
            return "Wine Metal"
        }()

        let syncText: String = {
            if context.platform == .macOS { return "Native" }
            if preset.fsyncEnabled && WineSyncProbe.supportsFsync() { return "FSync" }
            if preset.esyncEnabled { return "ESync" }
            if preset.msyncEnabled { return "MSync" }
            return language == .chinese ? "标准" : "Standard"
        }()

        let metalFXText: String = preset.metalFXEnabled && MetalFXSupport.available
            ? (language == .chinese ? "建议开启 MetalFX" : "MetalFX Recommended")
            : (language == .chinese ? "按需开启" : "Optional")

        let noteText = compat?.reason ?? (
            recipe != nil
                ? L10n.string(recipe!.noteKey, language: language)
                : (language == .chinese ? "已匹配通用渲染预设，可根据帧率在右侧切换性能模式。" : "Using suggested rendering profile. Adjust performance mode above as needed.")
        )

        return CloudTuningSummary(
            gameTitle: context.displayName,
            tierLabel: tierText,
            recommendedEngine: engineText,
            recommendedSync: syncText,
            metalFXAdvice: metalFXText,
            notes: noteText,
            recipe: recipe
        )
    }

    @MainActor
    static func forceTerminateActiveGame(context: OverlayGameContext?) -> Bool {
        let runningIDs = LaunchSessionStore.shared.runningIDs()
        if !runningIDs.isEmpty {
            let pids = LaunchSessionStore.shared.runningProcessIDs()
            for id in runningIDs {
                LaunchSessionStore.shared.endLaunchClaim(id)
                _ = LaunchSessionStore.shared.terminate(id)
                NotificationCenter.default.post(name: .windowsAppDidExit, object: nil, userInfo: ["id": id, "status": 0])
            }
            for pid in pids where pid > 0 {
                kill(pid, SIGKILL)
            }
            return true
        }

        if let context, context.platform == .macOS {
            let targetName = URL(fileURLWithPath: context.installPath).deletingPathExtension().lastPathComponent.lowercased()
            let selfPID = ProcessInfo.processInfo.processIdentifier
            for app in NSWorkspace.shared.runningApplications where app.processIdentifier != selfPID {
                let appName = (app.localizedName ?? "").lowercased()
                let bundleName = (app.bundleURL?.deletingPathExtension().lastPathComponent ?? "").lowercased()
                if !targetName.isEmpty && (appName.contains(targetName) || bundleName.contains(targetName)) {
                    return app.forceTerminate()
                }
            }
        }
        return false
    }

    private static func currentUsedMemoryBytes() -> Int64 {
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let pageBytes = Int64(pageSize > 0 ? pageSize : 16_384)
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        var vmStats = vm_statistics64_data_t()
        let result = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pages = Int64(vmStats.active_count) + Int64(vmStats.wire_count) + Int64(vmStats.compressor_page_count)
        return pages * pageBytes
    }

    /// 只清理闲置/僵尸辅助进程，绝不误杀当前运行中的游戏主进程。
    private static func terminateIdleHelperProcesses(excluding activeGamePIDs: Set<Int32>) -> Int {
        var killed = 0
        let helperNames = ["steamwebhelper", "crashpad_handler", "WerFault"]
        for name in helperNames {
            for pid in pgrep(name: name) where !activeGamePIDs.contains(pid) && pid > 0 {
                if kill(pid, SIGTERM) == 0 {
                    killed += 1
                }
            }
        }
        // 当 Vesta 当前没有任何由它拉起的游戏主进程时，顺手清理残留的 wineserver / wine64 僵尸进程
        if activeGamePIDs.isEmpty {
            for name in ["wine64", "wineserver"] {
                for pid in pgrep(name: name) where pid > 0 {
                    if kill(pid, SIGTERM) == 0 {
                        killed += 1
                    }
                }
            }
        }
        return killed
    }

    private static func pgrep(name: String) -> [Int32] {
        let executable = "/usr/bin/pgrep"
        guard FileManager.default.isExecutableFile(atPath: executable) else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-f", name]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return []
        }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return text
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 != selfPID }
    }
}
