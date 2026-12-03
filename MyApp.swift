import AppKit
import Combine
import Darwin
import SwiftUI

@MainActor
final class AppearanceController: ObservableObject {
    @Published var preference: AppearancePreference = .light {
        didSet {
            guard preference != oldValue else { return }
            VestaMainWindow.applyAppearance(preference)
        }
    }
}

extension AppearancePreference {
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(VestaAppDelegate.self) private var appDelegate
    @StateObject private var appearance = AppearanceController()
    @AppStorage("MyApp.showsMenuBar") private var showsMenuBar = true
    @State private var menuBarVisible = false
    @State private var menuBarReady = false

    var body: some Scene {
        WindowGroup("Vesta") {
            ContentView()
                .environmentObject(LanguageManager.shared)
                .environmentObject(appearance)
                .background(.background)
                .preferredColorScheme(appearance.preference.colorScheme)
                .task {
                    await Task.yield()
                    menuBarVisible = showsMenuBar
                    await Task.yield()
                    menuBarReady = true
                }
                .onChange(of: showsMenuBar) { _, value in
                    guard menuBarVisible != value else { return }
                    menuBarVisible = value
                }
                .onChange(of: menuBarVisible) { _, value in
                    guard menuBarReady, showsMenuBar != value else { return }
                    showsMenuBar = value
                }
        }
        .defaultSize(width: 920, height: 580)
        .windowResizability(.contentMinSize)

        MenuBarExtra("Vesta", systemImage: "flame.fill", isInserted: $menuBarVisible) {
            MenuBarLaunchRoot()
        }
    }
}

/// 点击顶栏后才读取最近游戏。场景构建期间不碰单例。
private struct MenuBarLaunchRoot: View {
    @State private var live = false

    var body: some View {
        Group {
            if live {
                VestaMenuBarLauncher()
                    .environmentObject(LanguageManager.shared)
            }
        }
        .task {
            await Task.yield()
            live = true
        }
    }
}

/// 打开系统自带的关闭、最小化、缩放和全屏。不额外加按钮，也不把窗口锁死在固定尺寸。
@MainActor
enum VestaMainWindow {
    static func enableNativeControls() {
        for window in NSApp.windows where window.canBecomeMain && !window.isSheet {
            var mask = window.styleMask
            mask.formUnion([.titled, .closable, .miniaturizable, .resizable])
            window.styleMask = mask
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.collectionBehavior.remove(.fullScreenNone)
            window.collectionBehavior.remove(.fullScreenAuxiliary)
            window.standardWindowButton(.closeButton)?.isEnabled = true
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = true
            window.standardWindowButton(.zoomButton)?.isEnabled = true
            window.contentMinSize = NSSize(width: 920, height: 580)
        }
    }

    /// 标题栏、侧边栏毛玻璃和系统控件只认窗口外观。这里把它和 SwiftUI 的色彩模式对齐。
    static func applyAppearance(_ preference: AppearancePreference) {
        let appearance = preference.nsAppearance
        NSApp.appearance = appearance
        for window in NSApp.windows {
            window.appearance = appearance
        }
    }
}

/// 后台常驻内存深度优化器：
/// - 限制 URLCache.shared 内存上限（8 MB），保留磁盘缓存
/// - 监听应用退至后台、隐藏或窗口最小化，自动清理内存图片池、URL 内存缓存与隐藏态悬浮窗离屏纹理
/// - 自动降低 GameDetectionService 后台检测频率，并通过 malloc_zone_pressure_relief 将空闲堆页归还系统
@MainActor
final class BackgroundMemoryOptimizer {
    static let shared = BackgroundMemoryOptimizer()

    private var observers: [NSObjectProtocol] = []
    private var lastPurgeAt: Date = .distantPast
    private var installed = false

    private init() {}

    func install() {
        guard !installed else { return }
        installed = true

        // 限制全局 URLCache 内存容量为 8 MB（避免 AsyncImage / 网络响应无限堆积物理内存）
        URLCache.shared.memoryCapacity = 8 * 1024 * 1024
        URLCache.shared.diskCapacity = max(URLCache.shared.diskCapacity, 40 * 1024 * 1024)

        let center = NotificationCenter.default
        let backgroundEvents: [Notification.Name] = [
            NSApplication.didResignActiveNotification,
            NSApplication.willHideNotification,
            NSWindow.didMiniaturizeNotification
        ]
        for name in backgroundEvents {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.handleEnterBackground()
                }
            }
            observers.append(token)
        }

        let activeToken = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.handleEnterForeground()
            }
        }
        observers.append(activeToken)
    }

    func handleEnterForeground() {
        GameDetectionService.shared.setBackgroundMode(false)
    }

    func handleEnterBackground() {
        GameDetectionService.shared.setBackgroundMode(true)
        let now = Date()
        guard now.timeIntervalSince(lastPurgeAt) >= 2.0 else { return }
        lastPurgeAt = now

        let beforeMB = Self.currentResidentMemoryMB()
        autoreleasepool {
            ArtworkImageCache.shared.purgeMemoryCache()
            BannerSource.purgeMemoryCache()
            URLCache.shared.removeAllCachedResponses()
            OverlayWindowManager.shared.releaseUnusedPanelsIfHidden()
        }

        Task.detached(priority: .utility) {
            autoreleasepool {
                _ = malloc_zone_pressure_relief(nil, 0)
            }
            let afterMB = Self.currentResidentMemoryMB()
            print(String(format: "[MemoryOptimizer] background purge complete: %.1f MB -> %.1f MB", beforeMB, afterMB))
        }
    }

    nonisolated static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / 1_048_576.0
    }
}

nonisolated final class VestaAppDelegate: NSObject, NSApplicationDelegate {
    nonisolated func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            BackgroundMemoryOptimizer.shared.install()
            _ = OverlayWindowManager.shared
        }
        Task.detached(priority: .background) {
            await VestaAPIClient.shared.warmUpInBackground()
            _ = MigrationJournalStore.recoverPendingJournals()
        }
        #if DEBUG
        if VestaDevelopmentAccess.enabled {
            return
        }
        #endif
        DispatchQueue.global(qos: .utility).async {
            WineProcessCleanup.cleanStaleLocks()
            let report = BundleIntegrity.verify()
            guard !report.signatureValid else { return }
            DispatchQueue.main.async {
                VestaNotice.show(
                    title: L10n.string(.integrityFailedTitle, language: L10n.savedLanguage()),
                    message: L10n.string(.integrityFailedBody, language: L10n.savedLanguage())
                )
            }
        }
    }

    nonisolated func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            OverlayWindowManager.shared.shutdown()
        }
        let credits = LaunchSessionStore.shared.consumeOpenPlaytime()
        if !credits.isEmpty {
            MainActor.assumeIsolated {
                AppLibraryStore.creditPlaytime(credits)
            }
        }
        WineProcessCleanup.terminateLingeringWine()
    }
}
