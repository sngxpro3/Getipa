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

    private init() {}

    // MARK: 前台导航

    func openTab(_ tab: Int) { AppSettings.shared.selectedTab = tab }

    func openStore(track: StoreViewModel.Track) {
        pendingStoreTrack = track
        openTab(0)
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

    // MARK: 待确认动作

    func confirmAddSource() async {
        guard let url = confirmAddSourceURL else { return }
        confirmAddSourceURL = nil
        do {
            let preview = try await SourceService.preview(urlString: url)
            SourceStore.shared.add(preview.source)
            openStore(track: .sources)
            message = "已添加软件源「\(preview.source.name)」。"
        } catch {
            message = "添加软件源失败：\(error.localizedDescription)"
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
        let query = Dictionary(uniqueKeysWithValues:
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems ?? []).compactMap { item in
                item.value.map { (item.name, $0) }
            })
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
            default: openTab(0)
            }
        case "updates":
            openTab(3)
        case "search":
            if let q = query["q"], !q.isEmpty { search(q) } else { openTab(1) }
        case "repo":
            if let ref = RepoRefParser.parse(query["url"] ?? "") {
                Task { await openRepo(owner: ref.owner, repo: ref.repo) }
            } else {
                message = "项目地址无法识别，请传 GitHub 仓库地址。"
            }
        case "addsource":
            if let sourceURL = query["url"], !sourceURL.isEmpty {
                confirmAddSourceURL = sourceURL
            }
        case "download":
            if let downloadURL = query["url"], !downloadURL.isEmpty {
                confirmDownload = (downloadURL, query["name"] ?? "")
            }
        default:
            openTab(0)
        }
    }
}

/// GitHub 仓库地址解析：完整 URL 或 owner/repo。
enum RepoRefParser {
    static func parse(_ text: String) -> (owner: String, repo: String)? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
            if value.lowercased().hasPrefix(prefix) {
                value = String(value.dropFirst(prefix.count))
                break
            }
        }
        let parts = value.split(separator: "/").map(String.init)
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (parts[0], parts[1].replacingOccurrences(of: ".git", with: ""))
    }
}

// MARK: - 快捷指令（App Intents，iOS 16+）

struct CheckAllUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "查全部更新"
    static var description = IntentDescription("返回 Getipa 待更新项目数量与名单。")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let updates = LibraryStore.shared.updatesAvailable
        if updates.isEmpty {
            return .result(dialog: "当前没有待更新项目。")
        }
        let names = updates.map { "\($0.repoFullName) \($0.latestTag ?? "")" }
            .joined(separator: "、")
        return .result(dialog: "有 \(updates.count) 个项目待更新：\(names)")
    }
}

struct RefreshUpdatesIntent: AppIntent {
    static var title: LocalizedStringResource = "检查全部更新"
    static var description = IntentDescription("立即检查全部监控项目是否有新版。")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let count = await LibraryStore.shared.checkForUpdates()
        return .result(dialog: count > 0
            ? "检查完成，有 \(count) 个项目待更新。"
            : "检查完成，全部已是最新。")
    }
}

struct CheckProjectUpdateIntent: AppIntent {
    static var title: LocalizedStringResource = "查特定项目更新"
    static var description = IntentDescription("传入 GitHub 仓库地址，返回有无新版、最新版本与发布日期。")

    @Parameter(title: "仓库地址", description: "GitHub 仓库地址或 owner/repo")
    var repoURL: String

    static var parameterSummary: some ParameterSummary {
        Summary("查 \(\.$repoURL) 有没有更新")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = RepoRefParser.parse(repoURL) else {
            return .result(dialog: "仓库地址无法识别，请传 GitHub 仓库地址或 owner/repo。")
        }
        guard let release = try await GitHubAPI.shared.latestRelease(
            owner: ref.owner, repo: ref.repo, includePrerelease: false) else {
            return .result(dialog: "\(ref.owner)/\(ref.repo) 没有可用的正式版 Release。")
        }
        let dateText = release.publishedAt.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none)
        } ?? "日期未知"
        let tracked = LibraryStore.shared.tracked.first {
            $0.id == "\(ref.owner)/\(ref.repo)".lowercased()
        }
        if let tracked, !tracked.knownTag.isEmpty {
            if tracked.knownTag == release.tagName {
                return .result(dialog: "\(ref.owner)/\(ref.repo) 已是最新版 \(release.tagName)（\(dateText) 发布）。")
            }
            return .result(dialog: "\(ref.owner)/\(ref.repo) 有新版 \(release.tagName)（\(dateText) 发布），你已知版本是 \(tracked.knownTag)。")
        }
        return .result(dialog: "\(ref.owner)/\(ref.repo) 最新版是 \(release.tagName)（\(dateText) 发布）。")
    }
}

struct OpenPageIntent: AppIntent {
    static var title: LocalizedStringResource = "打开 Getipa 页面"
    static var description = IntentDescription("打开推荐、热门、软件源、更新等页面。")
    static var openAppWhenRun = true

    @Parameter(title: "页面", description: "recommended / hot / sources / updates / search / downloads / settings")
    var page: String

    static var parameterSummary: some ParameterSummary {
        Summary("打开 Getipa 的 \(\.$page) 页面")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ActionRouter.shared.handle(
            url: URL(string: "getipa://open?tab=\(page)")!)
        return .result()
    }
}

struct SearchProjectIntent: AppIntent {
    static var title: LocalizedStringResource = "搜索项目"
    static var description = IntentDescription("在 Getipa 中搜索 GitHub 项目。")
    static var openAppWhenRun = true

    @Parameter(title: "关键词")
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("在 Getipa 搜索 \(\.$query)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ActionRouter.shared.search(query)
        return .result()
    }
}

struct OpenProjectIntent: AppIntent {
    static var title: LocalizedStringResource = "打开项目详情"
    static var description = IntentDescription("传入 GitHub 仓库地址，打开项目详情。")
    static var openAppWhenRun = true

    @Parameter(title: "仓库地址")
    var repoURL: String

    static var parameterSummary: some ParameterSummary {
        Summary("打开 \(\.$repoURL) 的详情")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = RepoRefParser.parse(repoURL) else {
            return .result(dialog: "仓库地址无法识别。")
        }
        await ActionRouter.shared.openRepo(owner: ref.owner, repo: ref.repo)
        return .result(dialog: "已打开 \(ref.owner)/\(ref.repo)。")
    }
}

struct AddSourceIntent: AppIntent {
    static var title: LocalizedStringResource = "添加软件源"
    static var description = IntentDescription("传入软件源地址，打开 Getipa 并经确认后添加。")
    static var openAppWhenRun = true

    @Parameter(title: "源地址")
    var sourceURL: String

    static var parameterSummary: some ParameterSummary {
        Summary("添加软件源 \(\.$sourceURL)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ActionRouter.shared.confirmAddSourceURL = sourceURL
        return .result()
    }
}

struct DownloadLatestIntent: AppIntent {
    static var title: LocalizedStringResource = "下载项目最新版"
    static var description = IntentDescription("传入 GitHub 仓库地址，后台下载最新版 IPA 到本地。")

    @Parameter(title: "仓库地址")
    var repoURL: String

    static var parameterSummary: some ParameterSummary {
        Summary("下载 \(\.$repoURL) 的最新版 IPA")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = RepoRefParser.parse(repoURL) else {
            return .result(dialog: "仓库地址无法识别。")
        }
        let repository = try await GitHubAPI.shared.repository(owner: ref.owner, repo: ref.repo)
        guard let item = try await GitHubAPI.shared.verifiedStoreItem(
            repo: repository, includePrerelease: AppSettings.shared.includePrerelease),
              let asset = item.primaryAsset else {
            return .result(dialog: "\(repository.fullName) 的最新 Release 没有 IPA 资产。")
        }
        DownloadManager.shared.startDownload(item: item, asset: asset)
        return .result(dialog: "已开始下载 \(asset.name)，完成会通知你。")
    }
}

struct ToggleFavoriteIntent: AppIntent {
    static var title: LocalizedStringResource = "收藏或取消收藏项目"
    static var description = IntentDescription("传入 GitHub 仓库地址，切换收藏状态。")

    @Parameter(title: "仓库地址")
    var repoURL: String

    static var parameterSummary: some ParameterSummary {
        Summary("收藏或取消收藏 \(\.$repoURL)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = RepoRefParser.parse(repoURL) else {
            return .result(dialog: "仓库地址无法识别。")
        }
        let repository = try await GitHubAPI.shared.repository(owner: ref.owner, repo: ref.repo)
        guard let item = try await GitHubAPI.shared.verifiedStoreItem(
            repo: repository, includePrerelease: AppSettings.shared.includePrerelease) else {
            return .result(dialog: "\(repository.fullName) 的最新 Release 没有 IPA 资产。")
        }
        LibraryStore.shared.toggleFavorite(item: item)
        let favorite = LibraryStore.shared.isFavorite(owner: ref.owner, repo: ref.repo)
        return .result(dialog: favorite
            ? "已收藏 \(repository.fullName)。"
            : "已取消收藏 \(repository.fullName)。")
    }
}

struct TogglePetIntent: AppIntent {
    static var title: LocalizedStringResource = "桌宠开关"
    static var description = IntentDescription("开启或关闭 Getipa 桌宠。")

    @Parameter(title: "开启", default: true)
    var enabled: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("桌宠 \(\.$enabled)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        PetManager.shared.isEnabled = enabled
        return .result(dialog: enabled ? "桌宠已开启。" : "桌宠已关闭。")
    }
}

struct GetipaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CheckAllUpdatesIntent(),
                    phrases: ["查 \(.applicationName) 更新"],
                    shortTitle: "查全部更新", systemImageName: "bell.badge")
        AppShortcut(intent: RefreshUpdatesIntent(),
                    phrases: ["检查 \(.applicationName) 全部更新"],
                    shortTitle: "检查全部更新", systemImageName: "arrow.clockwise")
        AppShortcut(intent: OpenPageIntent(),
                    phrases: ["打开 \(.applicationName)"],
                    shortTitle: "打开页面", systemImageName: "bag")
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
        Entry(title: "查全部更新", detail: "返回待更新数量与名单，可接自动化定时播报。", example: nil),
        Entry(title: "检查全部更新", detail: "立即检查全部监控项目。", example: nil),
        Entry(title: "查特定项目更新", detail: "传 GitHub 仓库地址，返回有无新版、最新版本与日期。", example: "LinkPass888/Fila"),
        Entry(title: "打开 Getipa 页面", detail: "页面参数：recommended 推荐 / hot 热门 / sources 软件源 / updates 更新 / search 搜索 / downloads 已下载 / settings 设置。", example: "recommended"),
        Entry(title: "搜索项目", detail: "传关键词打开外部搜索结果。", example: "文件管理"),
        Entry(title: "打开项目详情", detail: "传 GitHub 仓库地址直达详情。", example: "https://github.com/LinkPass888/Fila"),
        Entry(title: "添加软件源", detail: "传源地址，打开 Getipa 经确认后添加。", example: "https://kb01111.github.io/Sideload-Sources/source.json"),
        Entry(title: "下载项目最新版", detail: "传仓库地址，后台下载最新版 IPA。", example: "LinkPass888/Fila"),
        Entry(title: "收藏或取消收藏项目", detail: "传仓库地址切换收藏。", example: "LinkPass888/Fila"),
        Entry(title: "桌宠开关", detail: "开启或关闭桌宠。", example: nil),
    ]

    private let schemeEntries: [Entry] = [
        Entry(title: "打开页面", detail: "tab 可选 store / recommended / hot / sources / search / downloads / updates / settings。", example: "getipa://open?tab=recommended"),
        Entry(title: "直达更新页", detail: "打开更新监控页。", example: "getipa://updates"),
        Entry(title: "搜索", detail: "q 为关键词。", example: "getipa://search?q=Fila"),
        Entry(title: "打开项目详情", detail: "url 为 GitHub 仓库地址（需 URL 编码）。", example: "getipa://repo?url=https%3A%2F%2Fgithub.com%2FLinkPass888%2FFila"),
        Entry(title: "添加软件源", detail: "url 为源地址，弹出信任确认后才添加。", example: "getipa://addsource?url=https%3A%2F%2Fkb01111.github.io%2FSideload-Sources%2Fsource.json"),
        Entry(title: "下载 IPA", detail: "url 为 IPA 直链、name 为文件名，弹出确认后才下载。", example: "getipa://download?url=https%3A%2F%2Fexample.com%2Fapp.ipa&name=app.ipa"),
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
        .padding(.vertical, 2)
    }
}
