//
//  ExternalVolumeMonitor.swift
//
//  实时监听外置硬盘（SSD）插拔，过滤系统内置卷与 Time Machine 备份卷，
//  读取文件系统格式、总容量与真实可用剩余空间（volumeAvailableCapacityForImportantUsageKey）。
//

import AppKit
import Combine
import Foundation

nonisolated struct ExternalVolumeInfo: Identifiable, Hashable, Sendable {
    var id: String { mountPath }
    let name: String
    let mountPath: String
    let fileSystemFormat: String
    let totalBytes: Int64
    let availableBytes: Int64
    let isWritable: Bool

    var isExFAT: Bool {
        let lower = fileSystemFormat.lowercased()
        return lower.contains("exfat") || lower.contains("ms-dos") || lower.contains("fat")
    }

    var usedRatio: Double {
        guard totalBytes > 0 else { return 0 }
        let used = max(0, totalBytes - availableBytes)
        return min(max(Double(used) / Double(totalBytes), 0), 1)
    }
}

@MainActor
final class ExternalVolumeMonitor: ObservableObject {
    static let shared = ExternalVolumeMonitor()

    @Published private(set) var volumes: [ExternalVolumeInfo] = []
    private var mountObserver: NSObjectProtocol?
    private var unmountObserver: NSObjectProtocol?

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        mountObserver = center.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshVolumes()
            }
        }
        unmountObserver = center.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshVolumes()
            }
        }
        refreshVolumes()
    }

    func refreshVolumes() {
        Task.detached(priority: .utility) {
            let scanned = Self.scanExternalVolumes()
            await MainActor.run { [weak self] in
                self?.volumes = scanned
            }
        }
    }

    nonisolated static func isVolumeMounted(mountPath: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mountPath, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        if let values = try? URL(fileURLWithPath: mountPath).resourceValues(forKeys: [.isVolumeKey]) {
            return values.isVolume == true
        }
        return true
    }

    nonisolated static func scanExternalVolumes() -> [ExternalVolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeLocalizedFormatDescriptionKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsReadOnlyKey,
            .volumeIsLocalKey
        ]

        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        let systemNames: Set<String> = ["macintosh hd", "data", "preboot", "recovery", "vm", "update"]
        var result: [ExternalVolumeInfo] = []

        for url in urls {
            let path = url.standardizedFileURL.path
            guard path != "/", path.hasPrefix("/Volumes/") else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }

            // 过滤非本地网络卷或纯内置系统卷
            if values.volumeIsLocal == false { continue }
            if values.volumeIsInternal == true && values.volumeIsRemovable != true && values.volumeIsEjectable != true {
                continue
            }

            let name = values.volumeName ?? url.lastPathComponent
            if systemNames.contains(name.lowercased()) { continue }

            // 过滤 Time Machine 备份卷
            if isTimeMachineVolume(at: url) { continue }

            let total = Int64(values.volumeTotalCapacity ?? 0)
            let importantAvail = values.volumeAvailableCapacityForImportantUsage
            let avail = importantAvail ?? Int64(values.volumeAvailableCapacity ?? 0)
            let format = values.volumeLocalizedFormatDescription ?? "External"
            let writable = (values.volumeIsReadOnly != true) && FileManager.default.isWritableFile(atPath: path)

            result.append(ExternalVolumeInfo(
                name: name,
                mountPath: path,
                fileSystemFormat: format,
                totalBytes: total,
                availableBytes: max(0, avail),
                isWritable: writable
            ))
        }

        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    nonisolated private static func isTimeMachineVolume(at url: URL) -> Bool {
        let markers = [
            "Backups.backupdb",
            ".MobileBackups",
            ".com.apple.timemachine.donotpresent",
            "backup_manifest.plist"
        ]
        for marker in markers {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(marker).path) {
                return true
            }
        }
        return url.lastPathComponent.lowercased().contains("time machine")
    }
}
