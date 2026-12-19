import SwiftUI
import AppIntents

// MARK: - 动作层（v1.4.2）：快捷指令与 URL Scheme 共用

/// 外部入口（快捷指令 / getipa://）的统一动作层。
/// 前台动作改 selectedTab / 待办状态由各页消费；添加源与下载
/// 只登记待确认项，ContentView 弹窗经用户确认后才执行，
/// 外部链接不能静默添加源或下载。
@MainActor
final class ActionRouter: ObservableObject {
    static let shared = ActionRouter()

    @Published var pendingStoreTrack: StoreViewModel.Track?
    @Published var pendingSearchQuery: String?
    @Published var repoDetailItem: StoreItem?
    @Published var confirmAddSourceURL: String?
    @Published var confirmDownload: (url: String, name: String)?
    @Published var message: String?
    /// 待消费的准确分段导航意图（v1.5.5 分享结果页去向按钮）：
    /// 更新页收藏段 / 软件源页自定义源段，只切 tab 会停在上次分段。
    @Published var pendingUpdatesFavorites = false
    @Published var pendingCustomSources = false

    private init() {}

    // MARK: 前台导航

    func openTab(_ tab: Int) { AppSettings.shared.selectedTab = tab }

    func openStore(track: StoreViewModel.Track) {
        pendingStoreTrack = track
        openTab(0)
    }

    func openFavorites() {
        pendingUpdatesFavorites = true
        openTab(3)
    }

    func openDownloads() { openTab(2) }

    func openCustomSources() {
        pendingCustomSources = true
        openStore(track: .sources)
    }

    func search(_ query: String) {
        pendingSearchQuery = query
        openTab(1)
    }

    func openRepo(owner: String, repo: String) async {
        do {
            let repository = try await GitHubAPI.shared.repository(owner: owner, repo: repo)
            if let item = try await GitHubAPI.shared.verifiedStoreItem(
                repo: repository, includePrerelease: AppSettings.shared.includePrerelease) {
                repoDetailItem = item
            } else {
                message = "\(repository.fullName) 的最新 Release 没有 IPA 资产。"
            }
        } catch {
            message = "打开项目失败：\(error.localizedDescription)"
        }
    }

    func confirmAddSource() async {
        guard let url = confirmAddSourceURL else { return }
        confirmAddSourceURL = nil
        do {
            let preview = try await SourceService.preview(urlString: url)
            SourceStore.shared.add(preview.source)
            openStore(track: .sources)
            message = "已添加软件源「\(preview.source.name)」。"
            NotificationManager.notifyInfo(title: "软件源已添加",
                body: "已添加软件源「\(preview.source.name)」。",
                tab: 0)
        } catch {
            message = "添加软件源失败：\(error.localizedDescription)"
            NotificationManager.notifyInfo(title: "添加软件源失败",
                body: message ?? "", tab: 0)
        }
    }

    func confirmStartDownload() {
        guard let pending = confirmDownload else { return }
        confirmDownload = nil
        let name = pending.name.isEmpty
            ? (URL(string: pending.url)?.lastPathComponent ?? "download.ipa")
            : pending.name
        let item = StoreItem(
            repo: GHRepository(id: 0, name: name, fullName: name,
                               owner: GHOwner(login: "external", avatarURL: nil),
                               description: nil, stargazersCount: 0, language: nil,
                               htmlURL: pending.url, updatedAt: nil, topics: nil),
            release: GHRelease(id: 0, tagName: "", name: nil, body: nil,
                               draft: false, prerelease: false, publishedAt: nil,
                               htmlURL: pending.url, assets: []))
        let asset = GHAsset(id: 0, name: name, size: 0,
                            browserDownloadURL: pending.url,
                            digest: nil, downloadCount: nil, updatedAt: nil)
        DownloadManager.shared.startDownload(item: item, asset: asset)
        openTab(2)
    }

    // MARK: URL Scheme

    /// getipa://open?tab=store|search|downloads|updates|settings
    /// getipa://repo?url=<github地址> / search?q= / addsource?url=
    /// getipa://download?url=&name= / updates
    func handle(url: URL) {
        guard url.scheme?.lowercased() == "getipa" else { return }
        let host = (url.host ?? "").lowercased()
        var query: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            if let value = item.value { query[item.name] = value }
        }
        switch host {
        case "open":
            switch query["tab"]?.lowercased() {
            case "search": openTab(1)
            case "downloads": openTab(2)
            case "updates": openTab(3)
            case "settings": openTab(4)
            case "recommended": openStore(track: .recommended)
            case "hot": openStore(track: .hot)
            case "sources": openStore(track: .sources)
            case "store", nil: openTab(0)
            default:
                message = "页面参数无法识别，可选 store / recommended / hot / sources / search / downloads / updates / settings。"
                openTab(0)
            }
        case "updates":
            openTab(3)
        case "share-import":
            // 分享扩展批次交接（App Group 清单），批量确认页处理。
            if let batch = query["batch"], !batch.isEmpty {
                ShareImportManager.shared.loadBatch(id: batch)
            } else {
                message = "分享批次参数缺失，请重新分享。"
            }
        case "share-batch":
            // 无 App Group 时的 inline 降级批次（仅 URL/文本）。
            if let data = query["data"],
               let manifest = ShareBatchManifest.decodeInline(data) {
                ShareImportManager.shared.present(manifest: manifest,
                                                  directory: nil)
            } else {
                message = "分享内容读取失败，请重新分享。"
            }
        case "search":
            if let q = query["q"], !q.isEmpty { search(q) }
            else { message = "搜索链接缺少关键词参数 q。"; openTab(1) }
        case "repo":
            if let ref = RepoRefParser.parse(query["url"] ?? "") {
                Task { await openRepo(owner: ref.owner, repo: ref.repo) }
            } else {
                message = "项目地址无法识别，请传 GitHub 仓库地址。"
            }
        case "addsource":
            if let sourceURL = query["url"], !sourceURL.isEmpty {
                confirmAddSourceURL = sourceURL
            } else {
                message = "添加软件源链接缺少源地址参数 url。"
            }
        case "download":
            if let downloadURL = query["url"], !downloadURL.isEmpty {
                confirmDownload = (downloadURL, query["name"] ?? "")
            } else {
                message = "下载链接缺少 IPA 地址参数 url。"
            }
        default:
            message = "无法识别的 getipa:// 链接：\(host)。"
            openTab(0)
        }
    }
}

// MARK: - 快捷指令（App Intents，iOS 16+）

struct CheckAllUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "读取待更新名单"
    static var description = IntentDescription("只读本地已知结果，返回待更新数量、名单与仓库地址列表（可遍历逐个自动下载），不联网。")
    @Parameter(title: "静默（不弹结果）", default: false) var silent: Bool
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let updates = await MainActor.run { LibraryStore.shared.updatesAvailable }
        // 返回值：待更新项目的仓库地址列表（owner/repo），
        // 快捷指令可「重复」遍历逐个调用「下载项目最新 IPA」自动下载。
        // dialog 播报数量+名单供 Siri/手动运行（v1.4.7 恢复播报）；
        // 静默开时不给 dialog，自动化无感完成。
        let repos = updates.map(\.repoFullName).filter { RepoRefParser.parse($0) != nil }
        let names = updates.map { "\($0.repoFullName) \($0.latestTag ?? "")" }
            .joined(separator: "、")
        let text = updates.isEmpty
            ? "暂无待更新项，监控项目全部已是最新。"
            : "有 \(updates.count) 个待更新：\(names)。"
        if !silent {
            await MainActor.run {
                NotificationManager.notifyInfo(title: "待更新名单", body: text, tab: 3)
            }
        }
        return .result(value: repos)
    }
}

struct RefreshUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "检查监控中所有项目更新情况"
    static var description = IntentDescription("立即联网检查全部监控项目。默认静默无感完成：有更新由 Getipa 自己发带图标的通知点名（去重），快捷指令无需再拼通知，避免重复。")
    @Parameter(title: "静默（不弹结果）", default: true) var silent: Bool
    @Parameter(title: "有更新时 App 通知", default: true) var notifyApp: Bool
    @Parameter(title: "自动下载更新", default: false) var autoDownload: Bool
    @Parameter(title: "无更新时也通知", default: false) var notifyWhenNoUpdate: Bool
    static var parameterSummary: some ParameterSummary {
        Summary("检查监控更新，静默 \(\.$silent)，App 通知 \(\.$notifyApp)，自动下载 \(\.$autoDownload)，无更新也通知 \(\.$notifyWhenNoUpdate)")
    }
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let outcome = await Self.execute(notifyApp: notifyApp, autoDownload: autoDownload,
                                         notifyWhenNoUpdate: notifyWhenNoUpdate)
        if !silent {
            await MainActor.run {
                NotificationManager.notifyInfo(title: "检查更新完成", body: outcome.text, tab: 3)
            }
        }
        return .result(value: outcome.count)
    }

    static func execute(notifyApp: Bool, autoDownload: Bool,
                        notifyWhenNoUpdate: Bool) async -> (count: Int, text: String) {
        let outcome = await { @MainActor () async -> (count: Int, text: String) in
            // App 自发通知（带 logo、点名+版本号、仅新发现去重）；
            // 快捷指令只负责触发，不再重复通知。
            await LibraryStore.shared.checkForUpdates(notify: notifyApp, forceRefresh: true)
            let check = LibraryStore.shared.lastCheckOutcome
            let updates = LibraryStore.shared.updatesAvailable
            // 误报坑（v1.4.7）：正在检查/无监控/有失败时不发「无更新」。
            if updates.isEmpty && notifyApp && notifyWhenNoUpdate
                && check.state == .completed && check.failedCount == 0 {
                NotificationManager.notifyNoUpdates()
            }
            var started: [String] = []
            var skipped: [String] = []
            if autoDownload {
                for item in updates {
                    if item.isSourceItem {
                        skipped.append("\(item.repoFullName)（软件源项目，请在更新页下载）")
                        continue
                    }
                    guard let ref = RepoRefParser.parse(item.repoFullName),
                          let repository = try? await GitHubAPI.shared.repository(
                            owner: ref.owner, repo: ref.repo),
                          let storeItem = try? await GitHubAPI.shared.verifiedStoreItem(
                            repo: repository,
                            includePrerelease: AppSettings.shared.includePrerelease),
                          let asset = storeItem.primaryAsset else {
                        skipped.append("\(item.repoFullName)（无 IPA 资产或获取失败）")
                        continue
                    }
                    DownloadManager.shared.startDownload(item: storeItem, asset: asset)
                    started.append(item.repoFullName)
                }
            }
            var text: String
            switch check.state {
            case .alreadyChecking:
                text = "正在检查更新中，请稍后再看结果。"
            case .noMonitored:
                text = check.message.isEmpty
                    ? "暂无被监控的项目，下载或收藏后会自动监控更新。"
                    : check.message
            case .completed:
                if updates.isEmpty {
                    text = check.failedCount > 0
                        ? "检查完成，但有 \(check.failedCount) 个项目未能检查（网络或限流），暂时没发现待更新项，结果可能不完整。"
                        : "检查完成，监控项目全部已是最新。"
                } else {
                    let names = updates.map { "\($0.repoFullName) \($0.latestTag ?? "")" }
                        .joined(separator: "、")
                    text = "检查完成，有 \(updates.count) 个待更新：\(names)。"
                    if check.failedCount > 0 {
                        text += "另有 \(check.failedCount) 个项目未能检查。"
                    }
                }
            }
            if autoDownload && !updates.isEmpty {
                if !started.isEmpty {
                    text += "已开始自动下载：\(started.joined(separator: "、"))。"
                }
                if !skipped.isEmpty {
                    text += "未自动下载：\(skipped.joined(separator: "；"))。"
                }
            }
            if notifyApp,
               await NotificationManager.authorizationStatus() == .denied {
                text += "注意：Getipa 通知权限已被拒绝，App 通知发不出来，请到系统「设置 → 通知 → Getipa」开启。"
            }
            return (updates.count, text)
        }()
        return outcome
    }
}

@MainActor
struct CheckProjectUpdateIntent: AppIntent {
    static var title: LocalizedStringResource = "查单个项目新版"
    static var description = IntentDescription("传入 GitHub 仓库地址，返回有无新版、最新版本与发布日期。")
    @Parameter(title: "仓库地址") var repoURL: String
    static var parameterSummary: some ParameterSummary { Summary("查 \(\.$repoURL) 有没有更新") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = RepoRefParser.parse(repoURL) else {
            return .result(dialog: "仓库地址无法识别，请传 GitHub 仓库地址或 owner/repo。")
        }
        let release: GHRelease?
        do {
            release = try await GitHubAPI.shared.latestRelease(
                owner: ref.owner, repo: ref.repo, includePrerelease: false)
        } catch {
            return .result(dialog: "查询 \(ref.fullName) 失败：\(error.localizedDescription)")
        }
        guard let release else {
            return .result(dialog: "\(ref.fullName) 没有可用的正式版 Release。")
        }
        let dateText = release.publishedAt.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none)
        } ?? "日期未知"
        let tracked = LibraryStore.shared.tracked.first { $0.id == ref.fullName.lowercased() }
        if let tracked, !tracked.knownTag.isEmpty {
            if tracked.knownTag == release.tagName {
                return .result(dialog: "\(ref.fullName) 已是最新版 \(release.tagName)（\(dateText) 发布）。")
            }
            return .result(dialog: "\(ref.fullName) 有新版 \(release.tagName)（\(dateText) 发布），你已知版本是 \(tracked.knownTag)。")
        }
        return .result(dialog: "\(ref.fullName) 最新版是 \(release.tagName)（\(dateText) 发布）。")
    }
}

@MainActor
struct OpenPageIntent: AppIntent {
    static var title: LocalizedStringResource = "打开 Getipa 指定页面"
    static var description = IntentDescription("打开推荐、热门、软件源、更新等页面。")
    static var openAppWhenRun = true
    @Parameter(title: "页面") var page: String
    static var parameterSummary: some ParameterSummary { Summary("打开 Getipa 的 \(\.$page) 页面") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let known = ["store", "recommended", "hot", "sources",
                     "search", "downloads", "updates", "settings"]
        guard known.contains(page.lowercased()) else {
            return .result(dialog: "页面参数无法识别，可选：\(known.joined(separator: " / "))。")
        }
        if let url = URL(string: "getipa://open?tab=\(page)") {
            ActionRouter.shared.handle(url: url)
        }
        return .result(dialog: "已打开 Getipa 的 \(page) 页面。")
    }
}

@MainActor
struct SearchProjectIntent: AppIntent {
    static var title: LocalizedStringResource = "搜索 GitHub 项目"
    static var description = IntentDescription("在 Getipa 中搜索 GitHub 项目。")
    static var openAppWhenRun = true
    @Parameter(title: "关键词") var query: String
    static var parameterSummary: some ParameterSummary { Summary("在 Getipa 搜索 \(\.$query)") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            return .result(dialog: "搜索关键词为空，请输入要搜索的项目名。")
        }
        ActionRouter.shared.search(keyword)
        return .result(dialog: "已在 Getipa 搜索「\(keyword)」。")
    }
}

@MainActor
struct OpenProjectIntent: AppIntent {
    static var title: LocalizedStringResource = "打开项目详情页"
    static var description = IntentDescription("传入 GitHub 仓库地址，打开项目详情。")
    static var openAppWhenRun = true
    @Parameter(title: "仓库地址") var repoURL: String
    @Parameter(title: "静默（不弹结果）", default: true) var silent: Bool
    static var parameterSummary: some ParameterSummary { Summary("打开 \(\.$repoURL) 的详情") }
    func perform() async throws -> some IntentResult {
        guard let ref = RepoRefParser.parse(repoURL) else {
            NotificationManager.notifyInfo(title: "打开项目详情页失败",
                body: "仓库地址无法识别，请传 GitHub 仓库地址或 owner/repo。", tab: 0)
            return .result()
        }
        await ActionRouter.shared.openRepo(owner: ref.owner, repo: ref.repo)
        if !silent {
            NotificationManager.notifyInfo(title: "项目详情页",
                body: ActionRouter.shared.message ?? "已打开 \(ref.fullName) 的详情页。", tab: 0)
        }
        return .result()
    }
}

@MainActor
struct AddSourceIntent: AppIntent {
    static var title: LocalizedStringResource = "添加软件源"
    static var description = IntentDescription("传入软件源地址，打开 Getipa 并经确认后添加。")
    static var openAppWhenRun = true
    @Parameter(title: "源地址") var sourceURL: String
    static var parameterSummary: some ParameterSummary { Summary("添加软件源 \(\.$sourceURL)") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "源地址为空，请输入软件源地址。")
        }
        ActionRouter.shared.confirmAddSourceURL = trimmed
        return .result(dialog: "已打开 Getipa，请确认后添加该软件源；添加结果会再通知你。")
    }
}

@MainActor
struct DownloadLatestIntent: AppIntent {
    static var title: LocalizedStringResource = "下载项目最新 IPA"
    static var description = IntentDescription("传入 GitHub 仓库地址，后台下载最新版 IPA 到本地。")
    @Parameter(title: "仓库地址") var repoURL: String
    @Parameter(title: "静默（不弹结果）", default: true) var silent: Bool
    static var parameterSummary: some ParameterSummary { Summary("下载 \(\.$repoURL) 的最新版 IPA") }
    func perform() async throws -> some IntentResult {
        guard let ref = RepoRefParser.parse(repoURL) else {
            NotificationManager.notifyInfo(title: "下载失败",
                body: "仓库地址无法识别，请传 GitHub 仓库地址或 owner/repo。", tab: 2)
            return .result()
        }
        do {
            let repository = try await GitHubAPI.shared.repository(owner: ref.owner, repo: ref.repo)
            guard let item = try await GitHubAPI.shared.verifiedStoreItem(
                repo: repository, includePrerelease: AppSettings.shared.includePrerelease),
                  let asset = item.primaryAsset else {
                NotificationManager.notifyInfo(title: "下载失败",
                    body: "\(ref.fullName) 的最新 Release 没有 IPA 资产，未开始下载。", tab: 2)
                return .result()
            }
            DownloadManager.shared.startDownload(item: item, asset: asset)
            if !silent {
                NotificationManager.notifyInfo(title: "已开始下载",
                    body: "\(ref.fullName) 最新版 \(asset.name)，完成或失败都会通知你。", tab: 2)
            }
        } catch {
            NotificationManager.notifyInfo(title: "下载失败",
                body: "\(ref.fullName)：\(error.localizedDescription)", tab: 2)
        }
        return .result()
    }
}

@MainActor
struct ToggleFavoriteIntent: AppIntent {
    static var title: LocalizedStringResource = "收藏或取消收藏项目"
    static var description = IntentDescription("传入 GitHub 仓库地址，切换收藏状态。")
    @Parameter(title: "仓库地址") var repoURL: String
    @Parameter(title: "静默（不弹结果）", default: true) var silent: Bool
    static var parameterSummary: some ParameterSummary { Summary("收藏或取消收藏 \(\.$repoURL)") }
    func perform() async throws -> some IntentResult {
        guard let ref = RepoRefParser.parse(repoURL) else {
            NotificationManager.notifyInfo(title: "收藏操作失败",
                body: "仓库地址无法识别，请传 GitHub 仓库地址或 owner/repo。", tab: 3)
            return .result()
        }
        do {
            let repository = try await GitHubAPI.shared.repository(owner: ref.owner, repo: ref.repo)
            guard let item = try await GitHubAPI.shared.verifiedStoreItem(
                repo: repository, includePrerelease: AppSettings.shared.includePrerelease) else {
                NotificationManager.notifyInfo(title: "收藏操作失败",
                    body: "\(ref.fullName) 的最新 Release 没有 IPA 资产，未收藏。", tab: 3)
                return .result()
            }
            LibraryStore.shared.toggleFavorite(item: item)
            let favorite = LibraryStore.shared.isFavorite(owner: ref.owner, repo: ref.repo)
            let text = favorite ? "已收藏 \(ref.fullName)，并开始监控更新。"
                                : "已取消收藏 \(ref.fullName)。"
            NotificationManager.notifyInfo(title: "收藏状态已更新", body: text, tab: 3)
        } catch {
            NotificationManager.notifyInfo(title: "收藏操作失败",
                body: error.localizedDescription, tab: 3)
        }
        return .result()
    }
}

@MainActor
struct TogglePetIntent: AppIntent {
    static var title: LocalizedStringResource = "桌宠开关"
    static var description = IntentDescription("开启或关闭 Getipa 桌宠。")
    @Parameter(title: "开启") var enabled: Bool
    @Parameter(title: "静默（不弹结果）", default: true) var silent: Bool
    func perform() async throws -> some IntentResult {
        PetManager.shared.isEnabled = enabled
        let text = enabled ? "桌宠已开启。" : "桌宠已关闭。"
        if enabled { PetManager.shared.showBubble("我回来啦～") }
        NotificationManager.notifyInfo(title: "桌宠开关", body: text, tab: 4)
        return .result()
    }
}

// MARK: - 说明页（设置 → 快捷指令与链接）

struct ActionsGuideView: View {
    @State private var copied: String?

    private struct Entry: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        let example: String?
    }

    private let shortcutEntries: [Entry] = [
        Entry(title: "读取待更新名单", detail: "只读本地已知结果不联网：播报待更新数量与名单，返回值是仓库地址列表（可遍历逐个自动下载）；静默开则不播报只返回列表。", example: nil),
        Entry(title: "检查监控中所有项目更新情况", detail: "一步触发无感完成：默认静默不弹结果，有更新由 Getipa 自己发带图标通知点名+版本号（去重不重复），检查失败/限流也会如实通知；可开「自动下载更新」逐个下载最新 IPA，软件源项目会点名跳过。拼法：快捷指令里只放这一个动作，定时自动化触发即可，无需再拼如果/通知。快捷指令中心第 3 条添加后，喊「嘿 Siri，更新状态」会语音播报结果。", example: nil),
        Entry(title: "查单个项目新版", detail: "传 GitHub 仓库地址，返回有无新版、最新版本与日期。", example: "sngxpro3/Getipa"),
        Entry(title: "打开 Getipa 指定页面", detail: "页面参数：recommended 推荐 / hot 热门 / sources 软件源 / updates 更新 / search 搜索 / downloads 已下载 / settings 设置。", example: "recommended"),
        Entry(title: "搜索 GitHub 项目", detail: "传关键词打开外部搜索结果。", example: "文件管理"),
        Entry(title: "打开项目详情页", detail: "传 GitHub 仓库地址直达详情。", example: "https://github.com/sngxpro3/Getipa"),
        Entry(title: "添加软件源", detail: "传源地址，打开 Getipa 经确认后添加。", example: "https://kb01111.github.io/Sideload-Sources/source.json"),
        Entry(title: "下载项目最新 IPA", detail: "传仓库地址，后台下载最新版 IPA。", example: "sngxpro3/Getipa"),
        Entry(title: "下载项目历史版本 IPA", detail: "传仓库地址，先返回全部历史版本清单，选定版本后下载对应 IPA。", example: "sngxpro3/Getipa"),
        Entry(title: "收藏或取消收藏项目", detail: "传仓库地址切换收藏。", example: "sngxpro3/Getipa"),
        Entry(title: "桌宠开关", detail: "开启或关闭桌宠。", example: nil),
    ]

    private let schemeEntries: [Entry] = [
        Entry(title: "打开页面", detail: "tab 可选 store / recommended / hot / sources / search / downloads / updates / settings。", example: "getipa://open?tab=recommended"),
        Entry(title: "直达更新页", detail: "打开更新监控页。", example: "getipa://updates"),
        Entry(title: "搜索", detail: "q 为关键词。", example: "getipa://search?q=Getipa"),
        Entry(title: "打开项目详情页", detail: "url 为 GitHub 仓库地址（需 URL 编码）。", example: "getipa://repo?url=https%3A%2F%2Fgithub.com%2Fsngxpro3%2FGetipa"),
        Entry(title: "添加软件源", detail: "url 为源地址，弹出信任确认后才添加。", example: "getipa://addsource?url=https%3A%2F%2Fkb01111.github.io%2FSideload-Sources%2Fsource.json"),
        Entry(title: "下载 IPA", detail: "url 为 IPA 直链、name 为文件名，弹出确认后才下载。", example: "getipa://download?url=https%3A%2F%2Fgithub.com%2Fsngxpro3%2FGetipa%2Freleases%2Flatest%2Fdownload%2FGetipa-unsigned.ipa&name=Getipa-unsigned.ipa"),
    ]

    var body: some View {
        List {
            Section("快捷指令") {
                Text("在「快捷指令」App 中搜索 Getipa 即可添加以下动作；查更新类可后台运行并接自动化。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(shortcutEntries) { entry in row(entry) }
            }
            Section("URL Scheme（getipa://）") {
                Text("可在其他 App、网页或快捷指令「打开 URL」中调用；添加源与下载都会先弹窗确认。点示例可复制。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(schemeEntries) { entry in row(entry) }
            }
        }
        .navigationTitle("快捷指令与链接")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func row(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.title).font(.subheadline.weight(.semibold))
            Text(entry.detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let example = entry.example {
                HStack(spacing: 4) {
                    Text("示例：").font(.caption).foregroundStyle(.secondary)
                    Button {
                    UIPasteboard.general.string = example
                    copied = example
                } label: {
                    HStack(spacing: 4) {
                        Text(example).font(.caption.monospaced())
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: copied == example ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                    }
                }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 历史版本下载动作（v1.4.4）

@MainActor
struct DownloadHistoryIntent: AppIntent {
    static var title: LocalizedStringResource = "下载项目历史版本 IPA"
    static var description = IntentDescription("传入 GitHub 仓库地址，返回全部历史版本清单，选定版本后下载对应 IPA。")
    @Parameter(title: "仓库地址") var repoURL: String
    @Parameter(title: "版本") var version: String?
    static var parameterSummary: some ParameterSummary {
        Summary("下载 \(\.$repoURL) 的历史版本 \(\.$version)")
    }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = RepoRefParser.parse(repoURL) else {
            return .result(dialog: "仓库地址无法识别。")
        }
        let result: GitHubAPI.ReleaseListResult
        do {
            result = try await GitHubAPI.shared.releaseListForCheck(
                owner: ref.owner, repo: ref.repo, channel: .beta,
                forceRefresh: false, allowAtomFallback: false)
        } catch {
            return .result(dialog: "获取 \(ref.fullName) 历史版本失败：\(error.localizedDescription)")
        }
        let withIPA = result.releases.filter { !$0.ipaAssets.isEmpty }
        guard !withIPA.isEmpty else {
            return .result(dialog: "\(ref.fullName) 没有带 IPA 的历史版本。")
        }
        let wanted = version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if wanted.isEmpty {
            // 先返回清单并请用户选定版本，选完自动继续下载。
            let list = withIPA.map(\.tagName).joined(separator: "、")
            throw $version.requestValue(
                IntentDialog("可选版本：\(list)。请输入要下载的版本号。"))
        }
        guard let release = withIPA.first(where: { $0.tagName == wanted }),
              let asset = release.ipaAssets.first else {
            let list = withIPA.map(\.tagName).joined(separator: "、")
            return .result(dialog: "没有版本 \(wanted)。可选版本：\(list)")
        }
        let repository: GHRepository
        do {
            repository = try await GitHubAPI.shared.repository(owner: ref.owner, repo: ref.repo)
        } catch {
            return .result(dialog: "获取 \(ref.fullName) 信息失败：\(error.localizedDescription)")
        }
        let item = StoreItem(repo: repository, release: release)
        DownloadManager.shared.startDownload(item: item, asset: asset)
        return .result(dialog: "已开始下载 \(ref.fullName) \(release.tagName) 的 \(asset.name)。")
    }
}

// MARK: - AppShortcuts 预置与 Siri 语音（v1.4.4，iOS 16+）


// MARK: - 快捷指令中心（v1.4.4）

/// 远程清单 shortcuts.json（仓库根，独立文件不与推荐/推送源/桌宠清单冲突）。
/// 卡片点按跳 iCloud 分享链接一键添加（官方导入通道，不受未签名文件限制）。
struct ShortcutCard: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String?
    let category: String?
    let icon: String?
    let url: String
    let order: Int?
    /// 卡片底色样式（v1.4.7）：blue/purple/green/orange/pink/teal/red/indigo，
    /// 清单未指定时按 order 轮换，仿快捷指令彩色底增加视觉差异。
    let style: String?

    enum CodingKeys: String, CodingKey { case id, name, detail, category, icon, url, order, style }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        url = try c.decode(String.self, forKey: .url)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? url
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        order = try c.decodeIfPresent(Int.self, forKey: .order)
        style = try c.decodeIfPresent(String.self, forKey: .style)
    }

    var cardColor: Color {
        let palette: [Color] = [.blue, .purple, .green, .orange,
                                .pink, .teal, .red, .indigo]
        switch style?.lowercased() {
        case "blue": return .blue
        case "purple": return .purple
        case "green": return .green
        case "orange": return .orange
        case "pink": return .pink
        case "teal": return .teal
        case "red": return .red
        case "indigo": return .indigo
        default:
            let index = max(0, (order ?? 1) - 1) % palette.count
            return palette[index]
        }
    }
}

private struct ShortcutsFile: Codable {
    let version: Int?
    let shortcuts: [ShortcutCard]
    enum CodingKeys: String, CodingKey { case version, shortcuts }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version)
        shortcuts = try c.decodeIfPresent([ShortcutCard].self, forKey: .shortcuts) ?? []
    }
}

@MainActor
final class ShortcutCenterStore: ObservableObject {
    static let shared = ShortcutCenterStore()
    @Published private(set) var cards: [ShortcutCard] = []
    @Published private(set) var newCount = 0
    @Published private(set) var loadError: String?
    private var lastCheck: Date?
    private init() {}

    private var seenIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "shortcutCenterSeenIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "shortcutCenterSeenIDs") }
    }

    /// 启动/回前台调用：防缓存拉清单，有新卡片桌宠气泡提醒 + 设置红点。
    func check(force: Bool = false) async {
        if !force, let lastCheck, Date().timeIntervalSince(lastCheck) < 600 { return }
        lastCheck = Date()
        do {
            let data = try await DisplayMirror.data(
                from: "https://raw.githubusercontent.com/sngxpro3/Getipa/main/shortcuts.json",
                cacheBust: true)
            let file = try JSONDecoder().decode(ShortcutsFile.self, from: data)
            cards = file.shortcuts.sorted { ($0.order ?? 999) < ($1.order ?? 999) }
            loadError = nil
            let fresh = cards.filter { !seenIDs.contains($0.id) }
            newCount = fresh.count
            if let first = fresh.first,
               AppSettings.shared.notifyShortcutCardEnabled {
                NotificationManager.notifyInfo(
                    title: "快捷指令中心有新指令",
                    body: fresh.count > 1
                        ? "新增 \(fresh.count) 条指令，去设置 → 快捷指令中心一键添加。"
                        : "新增「\(first.name)」，去设置 → 快捷指令中心一键添加。",
                    tab: 4)
                PetManager.shared.showBubble(
                    fresh.count > 1
                        ? "快捷指令中心有 \(fresh.count) 条新指令，去设置里看看～"
                        : "快捷指令中心新增「\(first.name)」，去设置里一键添加～")
            }
        } catch {
            loadError = "清单拉取失败，下拉重试。"
        }
    }

    func markSeen() {
        seenIDs = Set(cards.map(\.id))
        newCount = 0
    }
}

struct ShortcutCenterView: View {
    @ObservedObject private var store = ShortcutCenterStore.shared

    var body: some View {
        List {
            Section {
                Text("点卡片跳 iCloud 分享链接，在快捷指令中一键添加。新增指令会在这里自动出现。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.cards.isEmpty {
                Section {
                    Text(store.loadError ?? "暂无指令卡片，敬请期待。")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("全部指令") {
                    ForEach(store.cards) { card in
                        Button {
                            if let url = URL(string: card.url) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: card.icon ?? "bolt.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .background(card.cardColor.gradient,
                                                in: RoundedRectangle(cornerRadius: 9))
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(card.name).font(.subheadline.weight(.semibold))
                                        if let category = card.category, !category.isEmpty {
                                            Text(category).font(.caption2)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(Color.secondary.opacity(0.15),
                                                            in: Capsule())
                                        }
                                    }
                                    if let detail = card.detail, !detail.isEmpty {
                                        Text(detail).font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(card.cardColor.opacity(0.12))
                    }
                }
            }
        }
        .navigationTitle("快捷指令中心")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.check(force: true) }
        .task {
            await store.check(force: true)
            store.markSeen()
        }
    }
}

/// Siri 专用（拆分）：ProvidesDialog 播报；自动化动作无 dialog 无感完成。
/// 同一 Intent 无法条件返回 dialog（nil 不是 IntentDialog），故拆分。
struct SpokenCheckUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "语音检查更新"
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await RefreshUpdatesIntent.execute(
            notifyApp: true, autoDownload: false, notifyWhenNoUpdate: false)
        return .result(dialog: "\(outcome.text)")
    }
}

struct SpokenUpdateListIntent: AppIntent {
    static var title: LocalizedStringResource = "语音待更新名单"
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let updates = await MainActor.run { LibraryStore.shared.updatesAvailable }
        let names = updates.map { "\($0.repoFullName) \($0.latestTag ?? "")" }
            .joined(separator: "、")
        let text = updates.isEmpty
            ? "暂无待更新项，监控项目全部已是最新。"
            : "有 \(updates.count) 个待更新：\(names)。"
        return .result(dialog: "\(text)")
    }
}

struct GetipaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SpokenCheckUpdatesIntent(),
            phrases: [
                "用 \(.applicationName) 检查更新",
                "\(.applicationName) 有更新吗",
                "检查 \(.applicationName) 监控项目更新",
            ],
            shortTitle: "检查更新",
            systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(
            intent: SpokenUpdateListIntent(),
            phrases: [
                "\(.applicationName) 待更新名单",
                "用 \(.applicationName) 读待更新名单",
            ],
            shortTitle: "待更新名单",
            systemImageName: "list.bullet")
    }
}
