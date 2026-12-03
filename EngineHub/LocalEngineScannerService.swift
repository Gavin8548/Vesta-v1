//
//  LocalEngineScannerService.swift
//
//  本机底层游戏引擎自动探测器与默认引擎配置中心：
//  - 自动扫描 CrossOver（免下载复用）、Apple GPTK / D3DMetal、Whisky、Vesta 托管及手动导入引擎
//  - 校验核心可执行文件与 DLL/Framework 完整性
//  - 持久化默认 Wine / DX11（DXMT/DXVK） / DX12（D3DMetal）路径供 AppLauncher 直接调用
//

import Foundation

nonisolated enum EngineCategory: String, Codable, CaseIterable, Sendable {
    case wine
    case dxmt
    case dxvk
    case d3dmetal

    func localizedTitle(_ language: AppLanguage) -> String {
        switch self {
        case .wine: return language == .chinese ? "Wine 运行时" : "Wine Runtime"
        case .dxmt: return "DXMT (DX11 → Metal)"
        case .dxvk: return "DXVK (DX9-11 → Vulkan)"
        case .d3dmetal: return "D3DMetal (DX12 → Metal)"
        }
    }
}

nonisolated enum EngineSourceOrigin: String, Codable, Sendable {
    case crossover
    case gptk
    case whisky
    case vestaManaged
    case manual

    func localizedBadge(_ language: AppLanguage) -> String {
        switch language {
        case .chinese:
            switch self {
            case .crossover: return "本机已就绪 · 免下载直接复用"
            case .gptk: return "Apple GPTK 已就绪"
            case .whisky: return "Whisky 组件复用"
            case .vestaManaged: return "Vesta 托管已就绪"
            case .manual: return "手动导入"
            }
        default:
            switch self {
            case .crossover: return "Ready · Direct CrossOver Reuse"
            case .gptk: return "Apple GPTK Ready"
            case .whisky: return "Whisky Runtime"
            case .vestaManaged: return "Vesta Managed Ready"
            case .manual: return "Manual Import"
            }
        }
    }
}

nonisolated struct DetectedEngine: Identifiable, Hashable, Sendable {
    var id: String { "\(category.rawValue):\(executableOrLibPath)" }
    let category: EngineCategory
    let origin: EngineSourceOrigin
    let name: String
    let version: String
    let rootPath: String
    let executableOrLibPath: String
    let hasD3DMetal: Bool
    let hasDXVK: Bool
    let hasDXMT: Bool
    let isValid: Bool
}

nonisolated struct EngineVersionManifest: Codable, Sendable {
    let id: String
    let name: String
    let version: String
    let installedAt: Date
    let sourceURL: String
}

nonisolated struct ActiveEngineDefaults: Equatable, Sendable {
    var winePath: String
    var dx11Backend: String // "dxmt" or "dxvk"
    var dxmtPath: String
    var dxvkPath: String
    var d3dMetalPath: String
}

nonisolated enum EngineSelectionStore {
    private enum Keys {
        static let dx11Backend = "Vesta.engines.defaultDX11Backend"
        static let dxmtPath = "Vesta.engines.defaultDXMTPath"
        static let dxvkPath = "Vesta.engines.defaultDXVKPath"
        static let d3dMetalPath = "Vesta.engines.defaultD3DMetalPath"
        static let manualPaths = "Vesta.engines.manualImportPaths"
    }

    static var enginesRoot: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vesta/Engines", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func currentDefaults() -> ActiveEngineDefaults {
        let d = UserDefaults.standard
        return ActiveEngineDefaults(
            winePath: d.string(forKey: WineLocator.defaultsKey) ?? "",
            dx11Backend: d.string(forKey: Keys.dx11Backend) ?? "dxmt",
            dxmtPath: d.string(forKey: Keys.dxmtPath) ?? "",
            dxvkPath: d.string(forKey: Keys.dxvkPath) ?? "",
            d3dMetalPath: d.string(forKey: Keys.d3dMetalPath) ?? ""
        )
    }

    static func setDefault(engine: DetectedEngine) {
        let d = UserDefaults.standard
        switch engine.category {
        case .wine:
            WineLocator.remember(engine.executableOrLibPath)
        case .dxmt:
            d.set("dxmt", forKey: Keys.dx11Backend)
            d.set(engine.rootPath, forKey: Keys.dxmtPath)
        case .dxvk:
            d.set("dxvk", forKey: Keys.dx11Backend)
            d.set(engine.rootPath, forKey: Keys.dxvkPath)
        case .d3dmetal:
            d.set(engine.rootPath, forKey: Keys.d3dMetalPath)
        }
    }

    static func setDX11Backend(_ backend: String) {
        UserDefaults.standard.set(backend, forKey: Keys.dx11Backend)
    }

    static func manualImportPaths() -> [String] {
        UserDefaults.standard.stringArray(forKey: Keys.manualPaths) ?? []
    }

    static func addManualImportPath(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        var list = manualImportPaths()
        if !list.contains(expanded) {
            list.append(expanded)
            UserDefaults.standard.set(list, forKey: Keys.manualPaths)
        }
    }

    /// 供 AppLauncher 注入底层图形转换引擎路径。
    static func applyEngineEnvironment(to environment: inout [String: String]) {
        let active = currentDefaults()
        if !active.dxmtPath.isEmpty, FileManager.default.fileExists(atPath: active.dxmtPath) {
            environment["VESTA_DXMT_PATH"] = active.dxmtPath
        }
        if !active.dxvkPath.isEmpty, FileManager.default.fileExists(atPath: active.dxvkPath) {
            environment["VESTA_DXVK_PATH"] = active.dxvkPath
        }
        if !active.d3dMetalPath.isEmpty, FileManager.default.fileExists(atPath: active.d3dMetalPath) {
            environment["VESTA_D3DMETAL_PATH"] = active.d3dMetalPath
            let existing = environment["DYLD_FALLBACK_LIBRARY_PATH"] ?? ""
            environment["DYLD_FALLBACK_LIBRARY_PATH"] = existing.isEmpty
                ? active.d3dMetalPath
                : active.d3dMetalPath + ":" + existing
        }
        environment["VESTA_DX11_BACKEND"] = active.dx11Backend
    }
}

nonisolated enum LocalEngineScannerService {
    static func scanAll() -> [DetectedEngine] {
        var results: [DetectedEngine] = []
        var seen = Set<String>()

        func add(_ item: DetectedEngine) {
            if seen.insert(item.id).inserted {
                results.append(item)
            }
        }

        // 1. 扫描 CrossOver 商业版（只读复用，绝不修改原文件）
        for item in scanCrossOver() { add(item) }

        // 2. 扫描 Apple GPTK / D3DMetal（Homebrew / Whisky / Vesta Engines）
        for item in scanGPTKAndD3DMetal() { add(item) }

        // 3. 扫描 Vesta 托管目录（~/Library/Application Support/Vesta/Engines 与 Engine/Libraries）
        for item in scanVestaManagedEngines() { add(item) }

        // 4. 扫描 Whisky 运行时
        for item in scanWhiskyEngines() { add(item) }

        // 5. 扫描用户手动导入目录
        for item in scanManualEngines() { add(item) }

        // 自动回填缺失的默认选择，让用户开箱即用
        autoAssignMissingDefaults(from: results)

        return results
    }

    // MARK: - 1. CrossOver

    private static func scanCrossOver() -> [DetectedEngine] {
        let home = NSHomeDirectory()
        let appPaths = [
            "/Applications/CrossOver.app",
            home + "/Applications/CrossOver.app"
        ]
        var found: [DetectedEngine] = []
        let fm = FileManager.default

        for appPath in appPaths where fm.fileExists(atPath: appPath) {
            let version = plistVersion(at: appPath + "/Contents/Info.plist") ?? "Detected"
            let sharedSupport = appPath + "/Contents/SharedSupport/CrossOver"
            let wineCandidates = [
                sharedSupport + "/bin/wine",
                sharedSupport + "/bin/wine64",
                sharedSupport + "/CrossOver-Hosted Application/wine"
            ]
            let gptkDir = sharedSupport + "/lib64/apple_gptk"
            let gptkAlt = sharedSupport + "/lib/apple_gptk"
            let dxvkDir = sharedSupport + "/lib64/dxvk"
            let dxvkAlt = sharedSupport + "/lib/dxvk"

            let resolvedGPTK = fm.fileExists(atPath: gptkDir) ? gptkDir : (fm.fileExists(atPath: gptkAlt) ? gptkAlt : nil)
            let resolvedDXVK = fm.fileExists(atPath: dxvkDir) ? dxvkDir : (fm.fileExists(atPath: dxvkAlt) ? dxvkAlt : nil)

            if let wineBin = wineCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
                found.append(DetectedEngine(
                    category: .wine,
                    origin: .crossover,
                    name: "CrossOver Wine",
                    version: "v\(version)",
                    rootPath: sharedSupport,
                    executableOrLibPath: wineBin,
                    hasD3DMetal: resolvedGPTK != nil,
                    hasDXVK: resolvedDXVK != nil,
                    hasDXMT: false,
                    isValid: true
                ))
            }
            if let resolvedGPTK {
                found.append(DetectedEngine(
                    category: .d3dmetal,
                    origin: .crossover,
                    name: "CrossOver D3DMetal",
                    version: "v\(version)",
                    rootPath: resolvedGPTK,
                    executableOrLibPath: resolvedGPTK,
                    hasD3DMetal: true,
                    hasDXVK: false,
                    hasDXMT: false,
                    isValid: true
                ))
            }
            if let resolvedDXVK {
                found.append(DetectedEngine(
                    category: .dxvk,
                    origin: .crossover,
                    name: "CrossOver DXVK",
                    version: "v\(version)",
                    rootPath: resolvedDXVK,
                    executableOrLibPath: resolvedDXVK,
                    hasD3DMetal: false,
                    hasDXVK: true,
                    hasDXMT: false,
                    isValid: true
                ))
            }
        }
        return found
    }

    // MARK: - 2. Apple GPTK / D3DMetal

    private static func scanGPTKAndD3DMetal() -> [DetectedEngine] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var found: [DetectedEngine] = []

        let cellarRoots = [
            "/opt/homebrew/Cellar/game-porting-toolkit",
            "/usr/local/Cellar/game-porting-toolkit"
        ]
        for cellar in cellarRoots {
            guard let versions = try? fm.contentsOfDirectory(atPath: cellar) else { continue }
            for ver in versions.sorted(by: >) {
                let root = "\(cellar)/\(ver)"
                if let libPath = findD3DMetalArtifact(in: root) {
                    found.append(DetectedEngine(
                        category: .d3dmetal,
                        origin: .gptk,
                        name: "Apple GPTK (Homebrew)",
                        version: ver,
                        rootPath: root,
                        executableOrLibPath: libPath,
                        hasD3DMetal: true,
                        hasDXVK: false,
                        hasDXMT: false,
                        isValid: true
                    ))
                }
            }
        }

        let standaloneD3D = [
            (EngineSelectionStore.enginesRoot.appendingPathComponent("D3DMetal", isDirectory: true).path, EngineSourceOrigin.vestaManaged, "Vesta D3DMetal"),
            (home + "/Library/Application Support/com.isaacmarovitz.Whisky/Libraries/D3DMetal", EngineSourceOrigin.whisky, "Whisky D3DMetal"),
            (home + "/Library/Application Support/Vesta/Engine/Libraries/D3DMetal", EngineSourceOrigin.vestaManaged, "Vesta D3DMetal")
        ]
        for (dirPath, origin, label) in standaloneD3D {
            guard let artifact = findD3DMetalArtifact(in: dirPath) else { continue }
            let ver = readManifestVersion(in: dirPath)
                ?? plistVersion(at: dirPath + "/D3DMetal.framework/Resources/Info.plist")
                ?? "Mounted"
            found.append(DetectedEngine(
                category: .d3dmetal,
                origin: origin,
                name: label,
                version: ver,
                rootPath: dirPath,
                executableOrLibPath: artifact,
                hasD3DMetal: true,
                hasDXVK: false,
                hasDXMT: false,
                isValid: true
            ))
        }
        return found
    }

    // MARK: - 3. Vesta Managed Engines (Engines/ & Engine/Libraries/)

    private static func scanVestaManagedEngines() -> [DetectedEngine] {
        let fm = FileManager.default
        var found: [DetectedEngine] = []

        // A. 新版独立引擎目录 ~/Library/Application Support/Vesta/Engines/
        let enginesRoot = EngineSelectionStore.enginesRoot
        if let children = try? fm.contentsOfDirectory(at: enginesRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for child in children {
                let name = child.lastPathComponent
                let lower = name.lowercased()
                let version = readManifestVersion(in: child.path) ?? "Installed"

                if lower.contains("wine") {
                    if let wineBin = WineLocator.resolveWine64(in: child), fm.isExecutableFile(atPath: wineBin) {
                        found.append(DetectedEngine(
                            category: .wine,
                            origin: .vestaManaged,
                            name: "Vesta Wine (\(name))",
                            version: version,
                            rootPath: child.path,
                            executableOrLibPath: wineBin,
                            hasD3DMetal: false,
                            hasDXVK: false,
                            hasDXMT: false,
                            isValid: true
                        ))
                    }
                } else if lower.contains("dxmt") {
                    if let dll = findDLL(named: ["d3d11.dll", "dxgi.dll"], in: child) {
                        found.append(DetectedEngine(
                            category: .dxmt,
                            origin: .vestaManaged,
                            name: "DXMT Engine",
                            version: version,
                            rootPath: child.path,
                            executableOrLibPath: dll,
                            hasD3DMetal: false,
                            hasDXVK: false,
                            hasDXMT: true,
                            isValid: true
                        ))
                    }
                } else if lower.contains("dxvk") {
                    if let dll = findDLL(named: ["d3d11.dll", "dxgi.dll"], in: child) {
                        found.append(DetectedEngine(
                            category: .dxvk,
                            origin: .vestaManaged,
                            name: "DXVK + MoltenVK",
                            version: version,
                            rootPath: child.path,
                            executableOrLibPath: dll,
                            hasD3DMetal: false,
                            hasDXVK: true,
                            hasDXMT: false,
                            isValid: true
                        ))
                    }
                }
            }
        }

        // B. 既有内置容器运行库 ~/Library/Application Support/Vesta/Engine/Libraries/
        let legacyLibraries = WineLocator.engineRoot.appendingPathComponent("Libraries", isDirectory: true)
        if fm.fileExists(atPath: legacyLibraries.path) {
            let whiskyVer = readWhiskyVersionPlist(at: legacyLibraries.appendingPathComponent("WhiskyWineVersion.plist")) ?? "Built-in"
            let dxmtDir = legacyLibraries.appendingPathComponent("DXMT", isDirectory: true)
            let dxvkDir = legacyLibraries.appendingPathComponent("DXVK", isDirectory: true)
            let hasDXMT = fm.fileExists(atPath: dxmtDir.path)
            let hasDXVK = fm.fileExists(atPath: dxvkDir.path)

            if let wineBin = WineLocator.resolveWine64(in: legacyLibraries), fm.isExecutableFile(atPath: wineBin) {
                found.append(DetectedEngine(
                    category: .wine,
                    origin: .vestaManaged,
                    name: "Vesta 内置 Wine 运行时",
                    version: whiskyVer,
                    rootPath: legacyLibraries.path,
                    executableOrLibPath: wineBin,
                    hasD3DMetal: false,
                    hasDXVK: hasDXVK,
                    hasDXMT: hasDXMT,
                    isValid: true
                ))
            }
            if hasDXMT {
                let dll = findDLL(named: ["d3d11.dll", "dxgi.dll"], in: dxmtDir) ?? dxmtDir.path
                found.append(DetectedEngine(
                    category: .dxmt,
                    origin: .vestaManaged,
                    name: "Vesta 内置 DXMT",
                    version: whiskyVer,
                    rootPath: dxmtDir.path,
                    executableOrLibPath: dll,
                    hasD3DMetal: false,
                    hasDXVK: false,
                    hasDXMT: true,
                    isValid: true
                ))
            }
            if hasDXVK {
                let dll = findDLL(named: ["d3d11.dll", "dxgi.dll"], in: dxvkDir) ?? dxvkDir.path
                found.append(DetectedEngine(
                    category: .dxvk,
                    origin: .vestaManaged,
                    name: "Vesta 内置 DXVK",
                    version: whiskyVer,
                    rootPath: dxvkDir.path,
                    executableOrLibPath: dll,
                    hasD3DMetal: false,
                    hasDXVK: true,
                    hasDXMT: false,
                    isValid: true
                ))
            }
        }

        return found
    }

    // MARK: - 4. Whisky

    private static func scanWhiskyEngines() -> [DetectedEngine] {
        let home = NSHomeDirectory()
        let root = URL(fileURLWithPath: home + "/Library/Application Support/com.isaacmarovitz.Whisky/Libraries", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path),
              let wineBin = WineLocator.findWine64(in: root),
              FileManager.default.isExecutableFile(atPath: wineBin) else {
            return []
        }
        let ver = readWhiskyVersionPlist(at: root.appendingPathComponent("WhiskyWineVersion.plist")) ?? "Whisky"
        return [
            DetectedEngine(
                category: .wine,
                origin: .whisky,
                name: "Whisky Wine",
                version: ver,
                rootPath: root.path,
                executableOrLibPath: wineBin,
                hasD3DMetal: findD3DMetalArtifact(in: root.path) != nil,
                hasDXVK: FileManager.default.fileExists(atPath: root.appendingPathComponent("DXVK").path),
                hasDXMT: FileManager.default.fileExists(atPath: root.appendingPathComponent("DXMT").path),
                isValid: true
            )
        ]
    }

    // MARK: - 5. Manual Imports

    private static func scanManualEngines() -> [DetectedEngine] {
        let fm = FileManager.default
        var found: [DetectedEngine] = []
        for path in EngineSelectionStore.manualImportPaths() where fm.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: path, isDirectory: &isDir)

            if !isDir.boolValue, fm.isExecutableFile(atPath: path) {
                found.append(DetectedEngine(
                    category: .wine,
                    origin: .manual,
                    name: "手动 Wine (\(url.lastPathComponent))",
                    version: "Custom",
                    rootPath: url.deletingLastPathComponent().path,
                    executableOrLibPath: path,
                    hasD3DMetal: false,
                    hasDXVK: false,
                    hasDXMT: false,
                    isValid: true
                ))
                continue
            }

            if let wineBin = WineLocator.resolveWine64(in: url), fm.isExecutableFile(atPath: wineBin) {
                found.append(DetectedEngine(
                    category: .wine,
                    origin: .manual,
                    name: "手动 Wine (\(url.lastPathComponent))",
                    version: readManifestVersion(in: path) ?? "Custom",
                    rootPath: path,
                    executableOrLibPath: wineBin,
                    hasD3DMetal: false,
                    hasDXVK: false,
                    hasDXMT: false,
                    isValid: true
                ))
            } else if let d3d = findD3DMetalArtifact(in: path) {
                found.append(DetectedEngine(
                    category: .d3dmetal,
                    origin: .manual,
                    name: "手动 D3DMetal (\(url.lastPathComponent))",
                    version: readManifestVersion(in: path) ?? "Custom",
                    rootPath: path,
                    executableOrLibPath: d3d,
                    hasD3DMetal: true,
                    hasDXVK: false,
                    hasDXMT: false,
                    isValid: true
                ))
            } else if let dll = findDLL(named: ["d3d11.dll", "dxgi.dll"], in: url) {
                let isDXMT = path.lowercased().contains("dxmt")
                found.append(DetectedEngine(
                    category: isDXMT ? .dxmt : .dxvk,
                    origin: .manual,
                    name: isDXMT ? "手动 DXMT (\(url.lastPathComponent))" : "手动 DXVK (\(url.lastPathComponent))",
                    version: readManifestVersion(in: path) ?? "Custom",
                    rootPath: path,
                    executableOrLibPath: dll,
                    hasD3DMetal: false,
                    hasDXVK: !isDXMT,
                    hasDXMT: isDXMT,
                    isValid: true
                ))
            }
        }
        return found
    }

    // MARK: - Helpers

    private static func autoAssignMissingDefaults(from detected: [DetectedEngine]) {
        let current = EngineSelectionStore.currentDefaults()
        if current.winePath.isEmpty || !FileManager.default.isExecutableFile(atPath: current.winePath) {
            if let bestWine = detected.first(where: { $0.category == .wine && $0.isValid }) {
                EngineSelectionStore.setDefault(engine: bestWine)
            }
        }
        if current.dxmtPath.isEmpty || !FileManager.default.fileExists(atPath: current.dxmtPath) {
            if let bestDXMT = detected.first(where: { $0.category == .dxmt && $0.isValid }) {
                EngineSelectionStore.setDefault(engine: bestDXMT)
            }
        }
        if current.dxvkPath.isEmpty || !FileManager.default.fileExists(atPath: current.dxvkPath) {
            if let bestDXVK = detected.first(where: { $0.category == .dxvk && $0.isValid }) {
                EngineSelectionStore.setDefault(engine: bestDXVK)
            }
        }
        if current.d3dMetalPath.isEmpty || !FileManager.default.fileExists(atPath: current.d3dMetalPath) {
            if let bestD3D = detected.first(where: { $0.category == .d3dmetal && $0.isValid }) {
                EngineSelectionStore.setDefault(engine: bestD3D)
            }
        }
    }

    static func findD3DMetalArtifact(in rootPath: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootPath) else { return nil }
        let directCandidates = [
            rootPath + "/D3DMetal.framework",
            rootPath + "/libd3dshared.dylib",
            rootPath + "/external/D3DMetal.framework",
            rootPath + "/external/libd3dshared.dylib",
            rootPath + "/lib/external/D3DMetal.framework"
        ]
        for path in directCandidates where fm.fileExists(atPath: path) {
            return path
        }
        let url = URL(fileURLWithPath: rootPath)
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        var scanned = 0
        for case let item as URL in enumerator {
            scanned += 1
            if scanned > 600 { break }
            let name = item.lastPathComponent
            if name == "D3DMetal.framework" || name == "libd3dshared.dylib" {
                return item.path
            }
        }
        return nil
    }

    private static func findDLL(named targets: [String], in root: URL) -> String? {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var scanned = 0
        for case let item as URL in enumerator {
            scanned += 1
            if scanned > 400 { break }
            let lower = item.lastPathComponent.lowercased()
            if targets.contains(lower) {
                return item.path
            }
        }
        return nil
    }

    private static func readManifestVersion(in dirPath: String) -> String? {
        let url = URL(fileURLWithPath: dirPath).appendingPathComponent("version.json")
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(EngineVersionManifest.self, from: data),
              !manifest.version.isEmpty else {
            return nil
        }
        return manifest.version
    }

    private static func plistVersion(at path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return (dict["CFBundleShortVersionString"] as? String) ?? (dict["CFBundleVersion"] as? String)
    }

    private static func readWhiskyVersionPlist(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let ver = dict["version"] as? [String: Any] else {
            return nil
        }
        let major = ver["major"] as? Int ?? 0
        let minor = ver["minor"] as? Int ?? 0
        let patch = ver["patch"] as? Int ?? 0
        if major > 0 {
            return "v\(major).\(minor).\(patch)"
        }
        return nil
    }
}
