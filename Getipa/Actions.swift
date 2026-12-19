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
