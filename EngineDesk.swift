//
//  EngineDesk.swift
//
//  列出本机已经存在的 wine64，并记住默认引擎或某个游戏单独使用的引擎。
//  不下载未校验的包，也不启动 Whisky 界面。
//

import AppKit
import SwiftUI

struct EngineInstall: Identifiable, Equatable, Sendable {
    var path: String
    var title: String
    var kind: String

    var id: String { path }
}

nonisolated enum EngineDesk {
    private static let overrideKey = "Vesta.engineOverrides"

    static func scan() -> [EngineInstall] {
        var found: [EngineInstall] = []
        func add(_ title: String, _ path: String, _ kind: String) {
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else { return }
            guard !WineLocator.isRetiredDownload(expanded) else { return }
            guard FileManager.default.isExecutableFile(atPath: expanded) else { return }
            guard !found.contains(where: { $0.path == expanded }) else { return }
            found.append(EngineInstall(path: expanded, title: title, kind: kind))
        }

        if let saved = UserDefaults.standard.string(forKey: WineLocator.defaultsKey) {
            add("Saved", saved, "saved")
        }
        let libraries = WineLocator.engineRoot.appendingPathComponent("Libraries", isDirectory: true)
        if let wine = WineLocator.findWine64(in: libraries) {
            add("Vesta", wine, "vesta")
        }
        let home = NSHomeDirectory()
        let whisky = [
            "/Applications/Whisky.app/Contents/Resources/Wine/bin/wine64",
            home + "/Library/Application Support/com.isaacmarovitz.Whisky/Libraries"
        ]
        for path in whisky {
            if path.hasSuffix("wine64") {
                add("Whisky", path, "whisky")
            } else if let wine = WineLocator.findWine64(in: URL(fileURLWithPath: path, isDirectory: true)) {
                add("Whisky", wine, "whisky")
            }
        }
        for root in ["/Applications/CrossOver.app", home + "/Applications/CrossOver.app"] {
            let url = URL(fileURLWithPath: root, isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let wine = WineLocator.findWine64(in: url) {
                add("CrossOver", wine, "crossover")
            }
        }
        for root in ["/Applications/Game Porting Toolkit.app", home + "/Applications/Game Porting Toolkit.app"] {
            let url = URL(fileURLWithPath: root, isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let wine = WineLocator.findWine64(in: url) {
                add("Game Porting Toolkit", wine, "gptk")
            }
        }
        return found
    }

    static func rememberGlobal(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.isExecutableFile(atPath: expanded) else { return false }
        guard !WineLocator.isRetiredDownload(expanded) else { return false }
        WineLocator.remember(expanded)
        return true
    }

    static func path(for appID: UUID) -> String? {
        let raw = overrides()[appID.uuidString] ?? ""
        guard FileManager.default.isExecutableFile(atPath: raw) else { return nil }
        return raw
    }

    static func setOverride(_ path: String?, for appID: UUID) {
        var map = overrides()
        if let path, FileManager.default.isExecutableFile(atPath: path) {
            map[appID.uuidString] = path
        } else {
            map.removeValue(forKey: appID.uuidString)
        }
        UserDefaults.standard.set(map, forKey: overrideKey)
    }

    private static func overrides() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: overrideKey) as? [String: String] ?? [:]
    }
}

struct EngineManagerPane: View {
    @EnvironmentObject private var language: LanguageManager
    @State private var engines: [EngineInstall] = []
    @State private var page: EngineDeskPage = .hub
    @State private var selectedPath = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker(language.text(.enginePane), selection: $page) {
                Text(language.currentLanguage == .chinese ? "引擎探测与一键安装" : "Engine Hub & Installer")
                    .tag(EngineDeskPage.hub)
                Text(language.text(.supportedGames))
                    .tag(EngineDeskPage.games)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 8)

            switch page {
            case .hub:
                EngineManagerHubView {
                    Task { await reload() }
                }
            case .games:
                SupportedGamesPane(engines: engines, selectedPath: $selectedPath)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await reload() }
    }

    private func reload() async {
        let found = await Task.detached(priority: .utility) {
            EngineDesk.scan()
        }.value
        engines = found
        let saved = UserDefaults.standard.string(forKey: WineLocator.defaultsKey).map { ($0 as NSString).expandingTildeInPath } ?? ""
        if selectedPath.isEmpty || !found.contains(where: { $0.path == selectedPath }) {
            selectedPath = found.first { $0.path == saved }?.path ?? found.first?.path ?? ""
        }
    }
}

private enum EngineDeskPage {
    case hub
    case games
}
