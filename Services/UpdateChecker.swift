import Foundation

/// 上游发布检查结果。
///
/// 含义：描述当前 App 构建版本与 upstream appcast 最新发布版本之间的关系。
/// 作用：让本地 fork 构建只提示“上游有更新”，不再交给 Sparkle 下载或覆盖安装官方 DMG。
/// 作用域：仅用于设置页和状态栏菜单触发的手动检查更新流程。
/// 生命周期：每次检查创建一次，弹窗展示后即丢弃，不做持久化。
/// 业务调用方：AppDelegate 读取该结果并决定展示“需要 rebase”或“当前已同步”的提示。
/// 约束：只承载上游发布元数据，不代表本地 git 工作区已经执行 fetch/rebase。
struct UpstreamUpdateCheckResult: Sendable {
    /// 上游发布检查状态。
    ///
    /// 含义：当前版本与 appcast 最新版本的比较结论。
    /// 作用：驱动弹窗文案分支。
    /// 作用域：手动更新检查的单次结果内有效。
    /// 生命周期：随 UpstreamUpdateCheckResult 创建和销毁。
    /// 业务调用方：AppDelegate 根据状态决定是否提醒用户去 rebase。
    /// 约束：只比较版本号，不自动下载、不自动安装、不修改本地仓库。
    enum Status {
        /// 上游发布版本高于当前构建版本，需要回仓库 rebase 并重新构建。
        case updateAvailable
        /// 当前构建版本不低于 upstream appcast 的最新发布版本。
        case upToDate
    }

    /// 当前 App bundle 内的版本号。
    /// 来源：CFBundleShortVersionString，通常由本地构建脚本从仓库 VERSION 注入。
    let currentVersion: String
    /// upstream appcast 中第一条发布记录的版本号。
    /// 来源：sparkle:shortVersionString 或 sparkle:version。
    let latestVersion: String
    /// upstream appcast 中第一条发布记录的标题，用于让提示更可读。
    /// 来源：item/title，可为空。
    let releaseTitle: String?
    /// upstream appcast 中第一条发布记录的发布时间文本，用于辅助判断上游更新时间。
    /// 来源：item/pubDate，可为空。
    let publishedAt: String?
    /// 本次读取的 upstream appcast 地址，用于错误排查和用户确认数据源。
    let feedURL: URL
    /// 当前版本与上游发布版本的比较结论。
    let status: Status
}

/// upstream appcast 检查错误。
///
/// 含义：描述手动检查上游版本失败的原因。
/// 作用：把网络、HTTP、XML 解析、版本缺失等失败显式暴露给用户，而不是静默回退到官方自动更新。
/// 作用域：UpdateChecker.checkForUpstreamRelease 的一次异步调用。
/// 生命周期：失败时抛出并由 AppDelegate 转换成弹窗文案。
/// 业务调用方：AppDelegate 的检查更新入口。
/// 约束：错误不触发下载、不触发安装、不修改 Sparkle 或本地 git 状态。
enum UpstreamUpdateCheckError: LocalizedError, Sendable {
    /// appcast HTTP 状态码不是 2xx。
    case invalidHTTPStatus(Int)
    /// appcast XML 无法解析或缺少 item。
    case invalidAppcast(String)
    /// appcast 第一条发布记录缺少可比较的版本号。
    case missingVersion

    var errorDescription: String? {
        switch self {
        case .invalidHTTPStatus(let statusCode):
            return "上游更新源返回异常状态码：\(statusCode)"
        case .invalidAppcast(let reason):
            return "上游更新源解析失败：\(reason)"
        case .missingVersion:
            return "上游更新源没有提供可比较的版本号"
        }
    }
}

/// 上游发布检查器。
///
/// 含义：读取 jipika/WaifuX 的 appcast，只判断是否存在比当前构建更新的上游发布。
/// 作用：替代 Sparkle 的下载/安装式更新流程，保护本地 fork 魔改版本不被官方 DMG 覆盖。
/// 作用域：App 运行期的手动“检查更新”入口；不参与启动自动检查。
/// 生命周期：由 AppDelegate 持有并按需复用，无持久化状态。
/// 业务调用方：AppDelegate.checkForUpdates。
/// 约束：只做只读网络请求和 XML 解析；不会执行 git、不会下载 DMG、不会安装更新。
final class UpdateChecker: @unchecked Sendable {
    /// appcast 单条发布记录。
    ///
    /// 含义：从 upstream appcast 的第一条 item 抽取出的发布元数据。
    /// 作用：把 XML 解析细节隔离在 UpdateChecker 内部，避免 UI 层依赖 Sparkle 节点名。
    /// 作用域：仅在一次 appcast 解析和结果组装过程中有效。
    /// 生命周期：parseLatestRelease 创建，checkForUpstreamRelease 消费后释放。
    /// 业务调用方：UpdateChecker 内部方法。
    /// 约束：只保存文本元数据，不保存下载 URL，不触发安装行为。
    private struct AppcastRelease: Sendable {
        /// 发布版本号，来自 sparkle:shortVersionString 或 sparkle:version，用于和当前构建版本比较。
        let version: String
        /// 发布标题，来自 item/title，仅用于提示文案辅助展示。
        let title: String?
        /// 发布时间文本，来自 item/pubDate，仅用于提示文案辅助展示。
        let publishedAt: String?
    }

    /// upstream appcast 地址；构造后不可变，跨任务读取是线程安全的。
    private let appcastURL: URL
    /// 只读网络会话；URLSession 自身支持并发请求，UpdateChecker 不在其中保存可变业务状态。
    private let session: URLSession

    /// 创建上游发布检查器。
    ///
    /// - Parameters:
    ///   - appcastURL: upstream appcast 地址，默认读取官方 GitHub Pages feed；调用方可在测试中注入本地 feed。
    ///   - session: 执行只读网络请求的 URLSession，默认使用 shared session。
    /// - Returns: 可复用的更新检查器实例。
    /// - Side effects: 构造阶段不发起网络请求、不读写磁盘。
    init(
        appcastURL: URL = URL(string: "https://jipika.github.io/WaifuX/appcast.xml")!,
        session: URLSession = .shared
    ) {
        self.appcastURL = appcastURL
        self.session = session
    }

    /// 检查 upstream appcast 是否有高于当前构建版本的发布。
    ///
    /// - Parameter currentVersion: 当前 App bundle 版本号，来自 CFBundleShortVersionString；空值会按低版本处理。
    /// - Returns: 当前版本、上游版本、发布时间和比较结论。
    /// - Throws: 网络失败、HTTP 非 2xx、XML 解析失败或版本号缺失时抛出显式错误。
    /// - Call mode: 由用户点击“检查更新”触发的异步只读操作。
    /// - Callers: AppDelegate.checkForUpdates。
    /// - Side effects: 只访问 upstream appcast 网络地址，不下载 DMG、不安装更新、不修改本地仓库。
    /// - Failure handling: 调用方把错误展示给用户，并提醒可在仓库手动 fetch/rebase。
    func checkForUpstreamRelease(currentVersion: String) async throws -> UpstreamUpdateCheckResult {
        let (data, response) = try await session.data(from: appcastURL)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw UpstreamUpdateCheckError.invalidHTTPStatus(httpResponse.statusCode)
        }

        let release = try parseLatestRelease(from: data)
        guard !release.version.isEmpty else {
            throw UpstreamUpdateCheckError.missingVersion
        }

        let status: UpstreamUpdateCheckResult.Status = Self.compareVersions(currentVersion, release.version) == .orderedAscending
            ? .updateAvailable
            : .upToDate

        return UpstreamUpdateCheckResult(
            currentVersion: currentVersion,
            latestVersion: release.version,
            releaseTitle: release.title,
            publishedAt: release.publishedAt,
            feedURL: appcastURL,
            status: status
        )
    }

    /// 解析 appcast 第一条 item，作为当前 upstream 最新发布。
    ///
    /// - Parameter data: appcast XML 原始数据。
    /// - Returns: 第一条发布记录的版本、标题和发布时间。
    /// - Throws: XMLDocument 无法解析、缺少 rss/item 或缺少版本节点时抛出 invalidAppcast/missingVersion。
    /// - Call mode: checkForUpstreamRelease 内部同步解析步骤。
    /// - Callers: UpdateChecker.checkForUpstreamRelease。
    /// - Side effects: 无；仅解析内存数据。
    /// - Failure handling: 保留原始失败语义，由外层展示错误，不伪造“已是最新版”。
    private func parseLatestRelease(from data: Data) throws -> AppcastRelease {
        let document: XMLDocument
        do {
            document = try XMLDocument(data: data, options: [.nodePreserveWhitespace])
        } catch {
            throw UpstreamUpdateCheckError.invalidAppcast(error.localizedDescription)
        }

        guard let root = document.rootElement() else {
            throw UpstreamUpdateCheckError.invalidAppcast("缺少 XML 根节点")
        }
        guard let item = firstElement(named: "item", in: root) else {
            throw UpstreamUpdateCheckError.invalidAppcast("缺少发布 item")
        }

        let version = firstElementText(named: "shortVersionString", in: item)
            ?? firstElementText(named: "version", in: item)
        guard let version, !version.isEmpty else {
            throw UpstreamUpdateCheckError.missingVersion
        }

        return AppcastRelease(
            version: version,
            title: firstElementText(named: "title", in: item),
            publishedAt: firstElementText(named: "pubDate", in: item)
        )
    }

    /// 在 XML 子树中查找第一个指定本地名的元素。
    ///
    /// - Parameters:
    ///   - localName: 不含 namespace 前缀的元素名，例如 shortVersionString。
    ///   - node: 搜索起点。
    /// - Returns: 第一个匹配元素；找不到时返回 nil。
    /// - Call mode: appcast XML 解析内部递归调用。
    /// - Callers: parseLatestRelease 与 firstElementText。
    /// - Side effects: 无。
    /// - Failure handling: 命名空间前缀不稳定时同时匹配 name 后缀，避免 Sparkle XML 前缀变化导致误判。
    private func firstElement(named localName: String, in node: XMLNode) -> XMLElement? {
        if let element = node as? XMLElement, elementMatches(element, localName: localName) {
            return element
        }

        for child in node.children ?? [] {
            if let match = firstElement(named: localName, in: child) {
                return match
            }
        }
        return nil
    }

    /// 读取指定 XML 元素的修剪后文本。
    ///
    /// - Parameters:
    ///   - localName: 不含 namespace 前缀的元素名。
    ///   - node: 搜索起点。
    /// - Returns: 非空文本；元素不存在或文本为空时返回 nil。
    /// - Call mode: appcast XML 解析内部调用。
    /// - Callers: parseLatestRelease。
    /// - Side effects: 无。
    /// - Failure handling: 空白文本会被视作缺失，由外层决定是否抛错。
    private func firstElementText(named localName: String, in node: XMLNode) -> String? {
        guard let text = firstElement(named: localName, in: node)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    /// 判断 XML 元素是否匹配目标本地名。
    ///
    /// - Parameters:
    ///   - element: 待判断元素。
    ///   - localName: 不含 namespace 前缀的目标元素名。
    /// - Returns: 元素本地名或带前缀名称匹配时返回 true。
    /// - Call mode: XML 解析递归中的轻量判断。
    /// - Callers: firstElement。
    /// - Side effects: 无。
    /// - Failure handling: localName 为空时只会返回 false。
    private func elementMatches(_ element: XMLElement, localName: String) -> Bool {
        guard !localName.isEmpty else { return false }
        if element.localName == localName { return true }
        guard let name = element.name else { return false }
        return name == localName || name.hasSuffix(":\(localName)")
    }

    /// 比较 dotted 版本号。
    ///
    /// - Parameters:
    ///   - lhs: 左侧版本号，例如当前构建版本。
    ///   - rhs: 右侧版本号，例如 upstream 最新版本。
    /// - Returns: lhs 相对 rhs 的有序比较结果。
    /// - Call mode: 更新检查内部纯函数。
    /// - Callers: checkForUpstreamRelease。
    /// - Side effects: 无。
    /// - Failure handling: 非数字片段会被忽略；无法解析的版本按 0 处理，避免误判成需要下载官方包。
    private static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = numericVersionParts(from: lhs)
        let right = numericVersionParts(from: rhs)
        let count = max(left.count, right.count)

        for index in 0..<count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    /// 把版本字符串转换成可比较的数字片段。
    ///
    /// - Parameter version: 任意版本字符串，例如 38.0.132 或 v38.0.132。
    /// - Returns: 数字片段数组；没有数字时返回 [0]。
    /// - Call mode: 版本比较内部纯函数。
    /// - Callers: compareVersions。
    /// - Side effects: 无。
    /// - Failure handling: 无法转成 Int 的片段会被跳过，避免解析异常中断手动检查。
    private static func numericVersionParts(from version: String) -> [Int] {
        let parts = version.split { !$0.isNumber }.compactMap { Int($0) }
        return parts.isEmpty ? [0] : parts
    }
}
