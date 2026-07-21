import AppKit
import Foundation

/// Owns only external-display connection policy. Each wallpaper service keeps
/// ownership of its renderer and persisted state; the scheduler only receives
/// scheduler configuration requests from this coordinator.
@MainActor
final class ExternalDisplayConnectionCoordinator: NSObject {
    static let shared = ExternalDisplayConnectionCoordinator()

    /// 等待用户确认策略的外接显示器。
    ///
    /// 含义：表示一次热插拔事件中尚未处理的外接屏。
    /// 作用：在多个外接屏同时连接时排队弹出一次性策略选择，而不是并发弹窗。
    /// 作用域：仅在 ExternalDisplayConnectionCoordinator 当前进程内存中有效。
    /// 生命周期：检测到未处理显示器时创建；弹窗响应后立即移出队列。
    /// 业务调用方：presentNextPromptIfNeeded。
    /// 约束：fingerprint 使用新版 canonical 指纹，fingerprintAliases 用于兼容旧 UserDefaults 记录。
    private struct PendingDisplay {
        /// 当前屏幕的临时 screenID，用于弹窗响应后回找 NSScreen。
        let screenID: String
        /// 当前屏幕的 canonical 连接指纹，用于后续稳定持久化。
        let fingerprint: String
        /// 当前屏幕可兼容匹配的全部连接指纹，用于迁移旧版 noserial:<name> 记录。
        let fingerprintAliases: Set<String>
        /// 面向用户展示的显示器名称。
        let name: String
    }

    private struct ExternalDisplaySnapshot {
        let screenID: String
        let fingerprint: String
    }

    private let knownDisplayFingerprintsKey = "external_display_known_fingerprints_v1"
    private let legacyRetainedDisplayFingerprintsKey = "external_display_retained_fingerprints_v1"
    private var isStarted = false
    private var previousExternalDisplays: [String: ExternalDisplaySnapshot] = [:]
    private var pendingWorkItem: DispatchWorkItem?
    private var pendingDisplays: [PendingDisplay] = []
    private var isPresentingPrompt = false

    private override init() {
        super.init()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        migrateLegacyRetainedDisplayFingerprintsIfNeeded()
        previousExternalDisplays = Self.currentExternalDisplaySnapshots()
        markCurrentExternalDisplaysAsKnown()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleScreenParametersChanged() {
        AppLogger.error(.wallpaper, "ExternalDisplay screen parameters changed", metadata: [
            "previousExternalFingerprints": previousExternalDisplays.count,
            "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
        ])
        pendingWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.processCurrentDisplays()
            }
        }
        pendingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
    }

    private func processCurrentDisplays() {
        let scheduler = WallpaperSchedulerService.shared
        scheduler.relinkDisplayConfigsForCurrentScreens()

        let current = Self.currentExternalScreensByFingerprint()
        let currentFingerprints = Set(current.keys)
        let previousFingerprints = Set(previousExternalDisplays.keys)
        let connectedFingerprints = currentFingerprints.subtracting(previousFingerprints)

        AppLogger.error(.wallpaper, "ExternalDisplay processed display change", metadata: [
            "currentExternal": currentFingerprints.count,
            "connected": connectedFingerprints.count,
            "known": knownDisplayFingerprints.count,
            "connectedFingerprints": connectedFingerprints.joined(separator: ",")
        ])

        previousExternalDisplays = Self.currentExternalDisplaySnapshots()

        for fingerprint in connectedFingerprints {
            guard let screen = current[fingerprint] else { continue }
            handleConnectedExternalDisplay(screen)
        }
    }

    /// 处理新连上的外接显示器。
    ///
    /// 作用：决定是否恢复旧状态、按已有策略静默处理，或只在第一次看到该显示器时弹出策略选择。
    /// 输入：当前 macOS 枚举到的 NSScreen。
    /// 输出：可能恢复壁纸、触发一次自动切换，或把显示器加入弹窗队列。
    /// 调用方式：屏幕参数变化后由 processCurrentDisplays 触发。
    /// 调用方：ExternalDisplayConnectionCoordinator.processCurrentDisplays。
    /// 副作用：读取/迁移 UserDefaults 中的 known 指纹集合，可能调用调度器或壁纸服务。
    /// 失败处理：如果显示器在异步恢复期间断开，各壁纸服务会自行跳过；这里不伪造成功状态。
    private func handleConnectedExternalDisplay(_ screen: NSScreen) {
        Task { @MainActor in
            let aliases = screen.externalConnectionFingerprintAliases
            let fingerprint = screen.externalConnectionFingerprint

            if WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled {
                // 同步显示器模式没有单屏决策；新屏只跟随当前全局壁纸。
                markDisplayAsKnown(fingerprint, aliases: aliases)
                WallpaperSchedulerService.shared.synchronizeCurrentGlobalWallpaperToConnectedDisplays()
                return
            }

            if !knownDisplayFingerprints.isDisjoint(with: aliases) {
                markDisplayAsKnown(fingerprint, aliases: aliases)
                if await restorePreviousDisplayStateIfAvailable(for: screen) {
                    return
                }
                if WallpaperSchedulerService.shared.resolvedDisplayConfig(for: screen).isEnabled,
                   WallpaperSchedulerService.shared.hasSchedulableItems(for: screen.wallpaperScreenIdentifier) {
                    WallpaperSchedulerService.shared.triggerNextWallpaperNow(for: screen.wallpaperScreenIdentifier)
                }
                return
            }

            pendingDisplays.append(PendingDisplay(
                screenID: screen.wallpaperScreenIdentifier,
                fingerprint: fingerprint,
                fingerprintAliases: aliases,
                name: screen.localizedName
            ))
            presentNextPromptIfNeeded()
        }
    }

    private func restorePreviousDisplayStateIfAvailable(for screen: NSScreen) async -> Bool {
        if VideoWallpaperManager.shared.restorePreviousVideoWallpaperIfAvailable(for: screen) {
            return true
        }
        if await WallpaperEngineXBridge.shared.restorePreviousWallpaperIfAvailable(for: screen) {
            return true
        }
        if StaticImageWallpaperOverlayManager.shared.restorePreviousImageIfAvailable(for: screen) {
            return true
        }
        // Fallback: system-native static wallpaper (including video posters).
        return DesktopWallpaperSyncManager.shared.hasPersistedWallpaperForFingerprint(screen.wallpaperScreenFingerprint)
    }

    private func presentNextPromptIfNeeded() {
        guard !isPresentingPrompt, !pendingDisplays.isEmpty else { return }
        isPresentingPrompt = true
        let display = pendingDisplays.removeFirst()

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = t("externalDisplay.connected.title")
        alert.informativeText = String(format: t("externalDisplay.connected.message"), display.name)
        alert.addButton(withTitle: t("externalDisplay.randomAllWallpapers"))
        alert.addButton(withTitle: t("externalDisplay.openSchedulerSettings"))
        alert.addButton(withTitle: t("externalDisplay.openLibraryWithoutAuto"))
        alert.addButton(withTitle: t("externalDisplay.doNotUseAnyWallpaper"))

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        markDisplayAsKnown(display.fingerprint, aliases: display.fingerprintAliases)

        if let screen = NSScreen.screens.first(where: {
            $0.wallpaperScreenIdentifier == display.screenID
                || !$0.externalConnectionFingerprintAliases.isDisjoint(with: display.fingerprintAliases)
        }) {
            switch response {
            case .alertFirstButtonReturn:
                WallpaperSchedulerService.shared.configureExternalDisplayForRandomAllWallpapers(screen)
            case .alertSecondButtonReturn:
                WallpaperSchedulerService.shared.configureExternalDisplayWithoutAutoSwitch(screen)
                openSchedulerSettings()
            case .alertThirdButtonReturn:
                WallpaperSchedulerService.shared.configureExternalDisplayWithoutAutoSwitch(screen)
                openLibrary()
            default:
                WallpaperSchedulerService.shared.configureExternalDisplayWithoutAutoSwitch(screen)
            }
        }

        isPresentingPrompt = false
        presentNextPromptIfNeeded()
    }

    private var knownDisplayFingerprints: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: knownDisplayFingerprintsKey) ?? [])
    }

    /// 记录一块外接显示器已经完成过策略选择或已处于同步模式。
    ///
    /// 作用：把 canonical 指纹和兼容 alias 一起持久化，避免升级前保存的旧格式在下次重连时再次弹窗。
    /// 输入：`fingerprint` 是当前 canonical 指纹；`aliases` 是当前屏幕可兼容匹配的旧指纹集合。
    /// 输出：UserDefaults 中持久化后的 known 指纹集合。
    /// 调用方式：启动时、同步模式接入时、命中旧指纹迁移时、用户响应弹窗后同步调用。
    /// 调用方：start、handleConnectedExternalDisplay、presentNextPromptIfNeeded。
    /// 副作用：写入本机 UserDefaults；不修改壁纸文件和调度器配置。
    /// 失败处理：UserDefaults 写入失败时系统会按偏好设置默认语义处理，下次连接可能再次提示。
    private func markDisplayAsKnown(_ fingerprint: String, aliases: Set<String> = []) {
        var fingerprints = knownDisplayFingerprints
        let originalCount = fingerprints.count
        fingerprints.formUnion(aliases)
        fingerprints.insert(fingerprint)
        guard fingerprints.count != originalCount else { return }
        UserDefaults.standard.set(fingerprints.sorted(), forKey: knownDisplayFingerprintsKey)
    }

    /// 把当前已连接外接屏登记为已知屏幕。
    ///
    /// 作用：应用启动时不把已经接着的外接屏误当成“新插入”，并顺手写入旧格式 alias 兼容记录。
    /// 输入：当前 NSScreen 列表中的非内置显示器。
    /// 输出：UserDefaults 中持久化后的 known 指纹集合。
    /// 调用方式：ExternalDisplayConnectionCoordinator.start 启动时同步调用。
    /// 调用方：start。
    /// 副作用：写入本机 UserDefaults；不会展示弹窗。
    /// 失败处理：无显式失败回调；写入失败只影响下次启动/重连的去重判断。
    private func markCurrentExternalDisplaysAsKnown() {
        var fingerprints = Set<String>()
        for screen in NSScreen.screens where !screen.isBuiltInDisplay {
            fingerprints.formUnion(screen.externalConnectionFingerprintAliases)
            fingerprints.insert(screen.externalConnectionFingerprint)
        }
        markDisplaysAsKnown(fingerprints)
    }

    /// 批量写入已知外接屏指纹集合。
    ///
    /// 作用：统一处理启动登记和单屏登记后的 UserDefaults 持久化。
    /// 输入：需要写入的 canonical 或 alias 指纹集合；空集合表示无需变更。
    /// 输出：UserDefaults 中合并后的 known 指纹数组。
    /// 调用方式：启动登记当前外接屏时同步调用。
    /// 调用方：markCurrentExternalDisplaysAsKnown。
    /// 副作用：可能写入本机 UserDefaults。
    /// 失败处理：没有单独错误通道；写入失败只会影响后续去重判断，不影响当前壁纸应用流程。
    private func markDisplaysAsKnown(_ fingerprints: Set<String>) {
        var known = knownDisplayFingerprints
        let originalCount = known.count
        known.formUnion(fingerprints)
        guard known.count != originalCount else { return }
        UserDefaults.standard.set(known.sorted(), forKey: knownDisplayFingerprintsKey)
    }

    private func migrateLegacyRetainedDisplayFingerprintsIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: knownDisplayFingerprintsKey) == nil else { return }

        let retained = Set(defaults.stringArray(forKey: legacyRetainedDisplayFingerprintsKey) ?? [])
        guard !retained.isEmpty else { return }
        defaults.set(retained.sorted(), forKey: knownDisplayFingerprintsKey)
    }

    private func openLibrary() {
        MainNavigationRequestStore.requestLibraryTab()
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.showMainWindow()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func openSchedulerSettings() {
        UserDefaults.standard.set(true, forKey: "settings.openSchedulerOnNextAppearance")
        NotificationCenter.default.post(name: .openSchedulerSettings, object: nil)
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.showSettingsWindow(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private static func currentExternalScreensByFingerprint() -> [String: NSScreen] {
        var result: [String: NSScreen] = [:]
        for screen in NSScreen.screens where !screen.isBuiltInDisplay {
            result[screen.externalConnectionFingerprint] = screen
        }
        return result
    }

    private static func currentExternalDisplaySnapshots() -> [String: ExternalDisplaySnapshot] {
        Dictionary(uniqueKeysWithValues: currentExternalScreensByFingerprint().map { fingerprint, screen in
            (
                fingerprint,
                ExternalDisplaySnapshot(
                    screenID: screen.wallpaperScreenIdentifier,
                    fingerprint: fingerprint
                )
            )
        })
    }
}

extension Notification.Name {
    static let openSchedulerSettings = Notification.Name("com.waifux.openSchedulerSettings")
}
