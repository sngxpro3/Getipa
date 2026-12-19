import SwiftUI
import UIKit

// MARK: - 分享导入（v1.5.4）：分类统一在主 App，扩展只收集原始条目
//
// 规则（sngx 定版）：
// - 文件：IPA/TIPA 转入已下载标「外部导入」；TXT/MD 不收文件本身，
//   只读内容提取 URL；其他格式逐项显示不支持。
// - URL：GitHub 仓库/Release 页进详情；JSON/可嗅探网页预览后加自定义源；
//   IPA/TIPA 直链转入下载；普通网页嗅探不到 IPA 明确提示不支持不误判。
// - 多 URL/混合：批量确认页勾选一次处理，结果汇总，失败保留批次可重试。
// - 降级：App Group 不可用时 URL/文本走 inline 批次，文件提示不支持；
//   主功能零依赖扩展权限。

enum ShareEntryGroup: String, CaseIterable {
    case importFile = "导入文件"
    case addSource = "添加软件源"
    case download = "下载直链"
    case openProject = "打开项目"
    case unsupported = "不支持"
}

enum ShareEntryAction: Hashable {
    case importFile(relativePath: String, fileName: String)
    case addSource(urlString: String)
    case download(urlString: String, fileName: String)
    case openRepo(owner: String, repo: String)
    case search(query: String)
    case openLink(urlString: String)
    case unsupported(reason: String)

    var group: ShareEntryGroup {
        switch self {
        case .importFile: return .importFile
        case .addSource: return .addSource
        case .download: return .download
        case .openRepo, .search, .openLink: return .openProject
        case .unsupported: return .unsupported
        }
    }

    var dedupeKey: String {
        switch self {
        case .importFile(let path, _): return "file:\(path)"
        case .addSource(let url): return "source:\(url.lowercased())"
        case .download(let url, _): return "download:\(url.lowercased())"
        case .openRepo(let owner, let repo):
            return "repo:\(owner.lowercased())/\(repo.lowercased())"
        case .search(let query): return "search:\(query.lowercased())"
        case .openLink(let url): return "link:\(url.lowercased())"
        case .unsupported(let reason): return "unsupported:\(reason)"
        }
    }
}

struct ShareEntry: Identifiable {
    let id = UUID()
    var action: ShareEntryAction
    var title: String
    var detail: String
    var isSelected: Bool
    /// 软件源预览结果（串行嗅探后填入），执行添加时直接用，不重复请求。
    var previewedSource: SoftwareSource?
    var previewNote: String?

    var group: ShareEntryGroup { action.group }
    var isSelectable: Bool {
        if case .unsupported = action { return false }
        return true
    }
}

// MARK: - 分类（主 App 唯一实现）

enum ShareClassifierMain {

    static func classify(urlString raw: String) -> ShareEntry {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("getipa://") {
            return ShareEntry(action: .openLink(urlString: trimmed),
                              title: "打开 Getipa 链接", detail: trimmed,
                              isSelected: true)
        }
        if trimmed.hasPrefix("git@"),
           let ref = RepoRefParser.parse(trimmed) {
            return repoEntry(owner: ref.owner, repo: ref.repo)
        }
        guard let normalized = SourceLink.unwrap(trimmed),
              let url = URL(string: normalized),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return unsupported(title: trimmed, reason: "链接无法识别")
        }
        let lowerPath = url.path.lowercased()
        // IPA/TIPA 直链（含 GitHub Release 资产）优先于仓库识别。
        if lowerPath.hasSuffix(".ipa") || lowerPath.hasSuffix(".tipa") {
            let fileName = ShareTextTools.sanitizedFileName(
                url.lastPathComponent.removingPercentEncoding
                    ?? url.lastPathComponent)
            return ShareEntry(
                action: .download(urlString: normalized, fileName: fileName),
                title: "下载 \(fileName)", detail: normalized,
                isSelected: true)
        }
        if host == "github.com" || host == "www.github.com" {
            return classifyGitHub(url: url)
        }
        // JSON 源与普通网页都先预览嗅探：预览到应用才允许添加，
        // 嗅探不到在批量页标不支持，避免任意文章误判为源。
        return ShareEntry(action: .addSource(urlString: normalized),
                          title: "添加为软件源", detail: normalized,
                          isSelected: true)
    }

    private static func classifyGitHub(url: URL) -> ShareEntry {
        let parts = url.path.split(separator: "/").map(String.init)
        let reserved: Set<String> = ["settings", "notifications", "explore",
                                     "topics", "search", "login", "join",
                                     "marketplace", "sponsors", "features",
                                     "pricing", "about", "orgs", "users"]
        guard let first = parts.first else {
            return unsupported(title: url.absoluteString, reason: "链接无法识别")
        }
        if reserved.contains(first.lowercased()) {
            let keyword = parts.last ?? first
            return searchEntry(query: keyword.removingPercentEncoding ?? keyword)
        }
        guard parts.count >= 2 else {
            return searchEntry(query: first.removingPercentEncoding ?? first)
        }
        let owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo = String(repo.dropLast(4)) }
        guard isValidComponent(owner), isValidComponent(repo) else {
            return unsupported(title: url.absoluteString, reason: "仓库地址无法识别")
        }
        // 仓库内源 JSON 文件页 → raw 直链按软件源预览添加。
        if parts.count >= 5,
           parts[2] == "blob" || parts[2] == "raw",
           url.path.lowercased().hasSuffix(".json") {
            let rest = parts[3...].joined(separator: "/")
            let rawURL = "https://raw.githubusercontent.com/\(owner)/\(repo)/\(rest)"
            return ShareEntry(action: .addSource(urlString: rawURL),
                              title: "添加为软件源", detail: rawURL,
                              isSelected: true)
        }
        // 仓库主页 / releases / tree 等子页统一进项目详情（sngx 定版）。
        return repoEntry(owner: owner, repo: repo)
    }

    static func classify(text: String) -> [ShareEntry] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let extracted = ShareTextTools.extractLinks(from: trimmed)
        if !extracted.links.isEmpty {
            var entries = extracted.links.map { classify(urlString: $0) }
            if extracted.truncated > 0 {
                entries.append(unsupported(
                    title: "另有 \(extracted.truncated) 条链接未处理",
                    reason: "单批最多处理 \(ShareBatchLimits.maxExtractedURLs) 条，请分批分享"))
            }
            return entries
        }
        if let ref = RepoRefParser.parse(trimmed),
           !trimmed.contains(where: { $0.isWhitespace }) {
            return [repoEntry(owner: ref.owner, repo: ref.repo)]
        }
        return [searchEntry(query: String(trimmed.prefix(100)))]
    }

    static func repoEntry(owner: String, repo: String) -> ShareEntry {
        ShareEntry(action: .openRepo(owner: owner, repo: repo),
                   title: "打开项目 \(owner)/\(repo)",
                   detail: "https://github.com/\(owner)/\(repo)",
                   isSelected: true)
    }

    static func searchEntry(query: String) -> ShareEntry {
        ShareEntry(action: .search(query: query),
                   title: "搜索「\(query)」",
                   detail: "未识别到链接，将按关键词搜索 GitHub 项目。",
                   isSelected: true)
    }

    static func unsupported(title: String, reason: String) -> ShareEntry {
        ShareEntry(action: .unsupported(reason: reason),
                   title: title, detail: reason, isSelected: false)
    }

    private static func isValidComponent(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let valid = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-_."))
        return value.unicodeScalars.allSatisfy { valid.contains($0) }
    }
}

// MARK: - 批次管理（呈现队列 / 待处理扫描 / 文档打开）

struct ShareBatchPresentation: Identifiable {
    let id: String
    let manifest: ShareBatchManifest
    /// 批次目录（App Group 或文档临时目录）；inline 批次为 nil（无文件）。
    let directory: URL?
}

@MainActor
final class ShareImportManager: ObservableObject {
    static let shared = ShareImportManager()

    @Published var presenting: ShareBatchPresentation?
    private var queued: [ShareBatchPresentation] = []
    private let snoozeKey = "shareBatchSnoozed"

    private init() {}

    func present(manifest: ShareBatchManifest, directory: URL?) {
        let presentation = ShareBatchPresentation(
            id: manifest.id, manifest: manifest, directory: directory)
        if presenting == nil, canPresentNow {
            presenting = presentation
        } else if presenting?.id != presentation.id,
                  !queued.contains(where: { $0.id == presentation.id }) {
            queued.append(presentation)
        }
    }

    /// 与自更新弹窗/单值确认弹窗排队不叠加（自检中风险项）。
    private var canPresentNow: Bool {
        SelfUpdateManager.shared.promptTag == nil
            && ActionRouter.shared.confirmAddSourceURL == nil
            && ActionRouter.shared.confirmDownload == nil
            && ActionRouter.shared.repoDetailItem == nil
    }

    func dismissCurrent(snooze: Bool) {
        if snooze, let current = presenting {
            var snoozed = UserDefaults.standard
                .dictionary(forKey: snoozeKey) as? [String: Double] ?? [:]
            snoozed[current.id] = Date().timeIntervalSince1970
            UserDefaults.standard.set(snoozed, forKey: snoozeKey)
        }
        presenting = nil
        presentNextIfPossible()
    }

    func presentNextIfPossible() {
        guard presenting == nil, canPresentNow, !queued.isEmpty else { return }
        presenting = queued.removeFirst()
    }

    /// getipa://share-import?batch=<id>
    func loadBatch(id: String) {
        guard let directory = ShareGroup.batchDirectory(id: id),
              let data = try? Data(contentsOf: directory
                .appendingPathComponent("manifest.json")),
              let manifest = ShareBatchManifest.decode(data),
              manifest.isComplete else {
            ActionRouter.shared.message =
                "分享批次读取失败：内容可能已被清理，请重新分享。"
            return
        }
        present(manifest: manifest, directory: directory)
    }

    /// 启动/回前台扫描待处理批次：半成品过期清理，
    /// 完整批次提示处理（稍后过的当天不重复打扰）。
    func scanPendingBatches() {
        guard let inbox = ShareGroup.inboxURL,
              let dirs = try? FileManager.default.contentsOfDirectory(
                at: inbox, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let snoozed = UserDefaults.standard
            .dictionary(forKey: snoozeKey) as? [String: Double] ?? [:]
        var pending: [(Date, ShareBatchPresentation)] = []
        for dir in dirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            let modified = (try? dir.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date.distantPast
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = ShareBatchManifest.decode(data),
                  manifest.isComplete else {
                // 半成品（扩展被杀等）超过 1 小时清理，不误删正在收集的。
                if Date().timeIntervalSince(modified) > 3600 {
                    try? FileManager.default.removeItem(at: dir)
                }
                continue
            }
            if let snoozedAt = snoozed[manifest.id],
               Date().timeIntervalSince1970 - snoozedAt < 24 * 3600 {
                continue
            }
            pending.append((manifest.createdAt,
                            ShareBatchPresentation(id: manifest.id,
                                                   manifest: manifest,
                                                   directory: dir)))
        }
        for (_, presentation) in pending.sorted(by: { $0.0 < $1.0 }) {
            present(manifest: presentation.manifest,
                    directory: presentation.directory)
        }
        presentNextIfPossible()
    }

    /// 文档类型兜底（文件 App「用 Getipa 打开」，不依赖 App Group）：
    /// IPA/TIPA 导入、TXT/MD 读 URL、其他明确不支持。
    func handleDocument(url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fileName = ShareTextTools.sanitizedFileName(url.lastPathComponent)
        let ext = (fileName as NSString).pathExtension.lowercased()
        let supported = ["ipa", "tipa", "txt", "md"].contains(ext)

        let batchID = UUID().uuidString
        let directory = LibraryStore.documentsDirectory
            .appendingPathComponent("ShareImportTemp/\(batchID)", isDirectory: true)
        var item: ShareRawItem
        if supported {
            let filesDir = directory.appendingPathComponent("files", isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: filesDir, withIntermediateDirectories: true)
                let destination = filesDir.appendingPathComponent(fileName)
                try FileManager.default.copyItem(at: url, to: destination)
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: destination.path)[.size] as? NSNumber)?.int64Value
                item = ShareRawItem(kind: .file, value: fileName,
                                    relativePath: "files/\(fileName)",
                                    size: size)
            } catch {
                ActionRouter.shared.message =
                    "打开文件失败：\(error.localizedDescription)"
                return
            }
        } else {
            item = ShareRawItem(
                kind: .unsupportedFile, value: fileName,
                note: "不支持此文件格式，仅接受 IPA/TIPA 文件与 TXT/MD 链接清单")
        }
        let manifest = ShareBatchManifest(id: batchID, items: [item])
        present(manifest: manifest, directory: supported ? directory : nil)
    }
}

// MARK: - 批量确认页

@MainActor
final class ShareBatchViewModel: ObservableObject {
    enum Phase { case preparing, ready, executing, summary }

    @Published var phase: Phase = .preparing
    @Published var preparingText = "正在识别分享内容…"
    @Published var entries: [ShareEntry] = []
    @Published var results: [String] = []
    @Published var failureCount = 0

    let presentation: ShareBatchPresentation
    private var didPrepare = false

    init(presentation: ShareBatchPresentation) {
        self.presentation = presentation
    }

    var selectedCount: Int { entries.filter { $0.isSelected && $0.isSelectable }.count }
    var selectableCount: Int { entries.filter { $0.isSelectable }.count }

    func prepare() async {
        guard !didPrepare else { return }
        didPrepare = true
        var expanded: [ShareEntry] = []
        for item in presentation.manifest.items {
            expanded.append(contentsOf: expand(item))
        }
        if presentation.manifest.truncatedCount > 0 {
            expanded.append(ShareClassifierMain.unsupported(
                title: "另有 \(presentation.manifest.truncatedCount) 项未收集",
                reason: "单批上限链接 \(ShareBatchLimits.maxURLs) / 文件 \(ShareBatchLimits.maxFiles)，请分批分享"))
        }
        // 去重保序（多 URL 重复、文案与附件同链接等）。
        var seen = Set<String>()
        entries = expanded.filter { entry in
            if case .unsupported = entry.action { return true }
            return seen.insert(entry.action.dedupeKey).inserted
        }
        // 软件源串行预览嗅探（防批量网络放大/源站限流）：
        // 预览到应用才允许添加，嗅探不到标不支持。
        let sourceIndices = entries.indices.filter {
            if case .addSource = entries[$0].action { return true }
            return false
        }
        for (offset, index) in sourceIndices.enumerated() {
            guard case .addSource(let urlString) = entries[index].action
            else { continue }
            preparingText = "正在预览软件源（\(offset + 1)/\(sourceIndices.count)）…"
            do {
                let preview = try await SourceService.preview(urlString: urlString)
                if preview.source.apps.isEmpty {
                    entries[index].action = .unsupported(
                        reason: "未在该链接中找到可添加的软件源应用")
                    entries[index].detail = "未在该链接中找到可添加的软件源应用"
                    entries[index].isSelected = false
                } else {
                    entries[index].previewedSource = preview.source
                    let already = SourceStore.shared.contains(url: preview.source.url)
                    entries[index].title = "添加软件源「\(preview.source.name)」"
                    entries[index].previewNote = already
                        ? "已在我的软件源中，执行时跳过"
                        : "含 \(preview.source.apps.count) 个应用，确认后添加"
                }
            } catch {
                entries[index].action = .unsupported(
                    reason: "软件源预览失败：\(error.localizedDescription)")
                entries[index].detail =
                    "软件源预览失败：\(error.localizedDescription)"
                entries[index].isSelected = false
            }
        }
        phase = .ready
    }

    private func expand(_ item: ShareRawItem) -> [ShareEntry] {
        switch item.kind {
        case .url:
            return [ShareClassifierMain.classify(urlString: item.value)]
        case .text:
            return ShareClassifierMain.classify(text: item.value)
        case .unsupportedFile:
            return [ShareClassifierMain.unsupported(
                title: item.value,
                reason: item.note ?? "不支持此文件格式")]
        case .file:
            let ext = item.fileExtension
            if ext == "ipa" || ext == "tipa" {
                guard let relativePath = item.relativePath,
                      presentation.directory != nil else {
                    return [ShareClassifierMain.unsupported(
                        title: item.value,
                        reason: "当前签名权限不支持文件分享导入，请在文件 App 中用 Getipa 打开该文件")]
                }
                return [ShareEntry(
                    action: .importFile(relativePath: relativePath,
                                        fileName: item.value),
                    title: "导入 \(item.value)",
                    detail: "转入「已下载」并标记外部导入",
                    isSelected: true)]
            }
            if ext == "txt" || ext == "md" {
                return expandTextFile(item)
            }
            return [ShareClassifierMain.unsupported(
                title: item.value,
                reason: "不支持此文件格式，仅接受 IPA/TIPA 文件与 TXT/MD 链接清单")]
        }
    }

    private func expandTextFile(_ item: ShareRawItem) -> [ShareEntry] {
        guard let relativePath = item.relativePath,
              let directory = presentation.directory else {
            return [ShareClassifierMain.unsupported(
                title: item.value,
                reason: "当前签名权限不支持文件分享导入，请在文件 App 中用 Getipa 打开该文件")]
        }
        let fileURL = directory.appendingPathComponent(relativePath)
        if let size = item.size, size > ShareBatchLimits.maxTextFileBytes {
            return [ShareClassifierMain.unsupported(
                title: item.value,
                reason: "文件超过 \(ShareBatchLimits.maxTextFileBytes / 1024 / 1024)MB，不读取其中链接")]
        }
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= ShareBatchLimits.maxTextFileBytes,
              let text = ShareTextTools.decodeTextData(data) else {
            return [ShareClassifierMain.unsupported(
                title: item.value, reason: "文件读取失败或编码无法识别")]
        }
        let extracted = ShareTextTools.extractLinks(from: text)
        guard !extracted.links.isEmpty else {
            return [ShareClassifierMain.unsupported(
                title: item.value, reason: "文件中未找到可处理链接")]
        }
        var entries = extracted.links.map {
            ShareClassifierMain.classify(urlString: $0)
        }
        if extracted.truncated > 0 {
            entries.append(ShareClassifierMain.unsupported(
                title: "另有 \(extracted.truncated) 条链接未处理",
                reason: "单批最多处理 \(ShareBatchLimits.maxExtractedURLs) 条，请分批分享"))
        }
        return entries
    }

    func toggle(_ entry: ShareEntry) {
        guard entry.isSelectable,
              let index = entries.firstIndex(where: { $0.id == entry.id })
        else { return }
        entries[index].isSelected.toggle()
    }

    func setAllSelected(_ selected: Bool) {
        for index in entries.indices where entries[index].isSelectable {
            entries[index].isSelected = selected
        }
    }

    /// 执行所选：逐项处理、汇总回应；失败保留批次目录可重试
    /// （成功项靠哈希/源地址/下载去重，重跑不重复）。
    func execute() async {
        phase = .executing
        results = []
        failureCount = 0
        let selected = entries.filter { $0.isSelected && $0.isSelectable }
        for entry in selected {
            switch entry.action {
            case .importFile(let relativePath, let fileName):
                importFile(relativePath: relativePath, fileName: fileName)
            case .addSource:
                addSource(entry)
            case .download(let urlString, let fileName):
                startDownload(urlString: urlString, fileName: fileName)
            case .openRepo(let owner, let repo):
                results.append("项目 \(owner)/\(repo)：在下方点开详情")
            case .search(let query):
                results.append("搜索「\(query)」：在下方点开")
            case .openLink:
                results.append("Getipa 链接：在下方点开")
            case .unsupported:
                break
            }
        }
        if failureCount == 0, let directory = presentation.directory {
            try? FileManager.default.removeItem(at: directory)
        }
        phase = .summary
        let summary = failureCount == 0
            ? "分享处理完成，共 \(selected.count) 项。"
            : "分享处理完成，\(failureCount) 项失败已保留，可稍后重试。"
        NotificationManager.notifyInfo(title: "分享处理完成",
                                       body: summary, tab: 2)
    }

    private func importFile(relativePath: String, fileName: String) {
        guard let directory = presentation.directory else {
            failureCount += 1
            results.append("\(fileName)：导入失败（无批次目录）")
            return
        }
        let sourceURL = directory.appendingPathComponent(relativePath)
        // 相对路径只允许批次内 files/ 下，防清单被篡改穿越。
        guard relativePath.hasPrefix("files/"),
              !relativePath.contains("..") else {
            failureCount += 1
            results.append("\(fileName)：导入失败（路径不合法）")
            return
        }
        guard let sha256 = DownloadManager.sha256Hex(ofFileAt: sourceURL) else {
            failureCount += 1
            results.append("\(fileName)：导入失败（文件读取失败）")
            return
        }
        if LibraryStore.shared.downloads.contains(where: { $0.sha256 == sha256 }) {
            results.append("\(fileName)：已存在相同文件，跳过")
            return
        }
        let safeName = ShareTextTools.sanitizedFileName(fileName)
        let destination = Self.uniqueDestination(fileName: safeName)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } catch {
            failureCount += 1
            results.append("\(fileName)：导入失败（\(error.localizedDescription)）")
            return
        }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        let record = DownloadedItem(
            owner: "external", repo: "import", repoFullName: "外部导入",
            tag: "", assetName: safeName,
            fileName: destination.lastPathComponent,
            size: size, sha256: sha256, checksumOK: nil,
            downloadURL: "", downloadedAt: Date(), avatarURL: nil,
            originKind: DownloadedItem.externalImportOrigin)
        LibraryStore.shared.addExternalImport(record)
        results.append("\(fileName)：已转入「已下载」（外部导入）")
    }

    private static func uniqueDestination(fileName: String) -> URL {
        let dir = LibraryStore.downloadsDirectory
        var candidate = dir.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            return candidate
        }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(base)-\(counter)"
                                   : "\(base)-\(counter).\(ext)"
            candidate = dir.appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }

    private func addSource(_ entry: ShareEntry) {
        guard let source = entry.previewedSource else {
            failureCount += 1
            results.append("\(entry.title)：添加失败（预览结果丢失）")
            return
        }
        if SourceStore.shared.contains(url: source.url) {
            results.append("软件源「\(source.name)」：已存在，跳过")
            return
        }
        SourceStore.shared.add(source)
        results.append("软件源「\(source.name)」：已添加（含 \(source.apps.count) 个应用）")
    }

    private func startDownload(urlString: String, fileName: String) {
        if DownloadManager.shared.isDownloading(url: urlString) {
            results.append("\(fileName)：正在下载中，跳过")
            return
        }
        let item = StoreItem(
            repo: GHRepository(id: 0, name: fileName, fullName: fileName,
                               owner: GHOwner(login: "external", avatarURL: nil),
                               description: nil, stargazersCount: 0,
                               language: nil, htmlURL: urlString,
                               updatedAt: nil, topics: nil),
            release: GHRelease(id: 0, tagName: "", name: nil, body: nil,
                               draft: false, prerelease: false,
                               publishedAt: nil, htmlURL: urlString,
                               assets: []))
        let asset = GHAsset(id: 0, name: fileName, size: 0,
                            browserDownloadURL: urlString,
                            digest: nil, downloadCount: nil, updatedAt: nil)
        // 只走现有下载入口，核心零改动；镜像规则由 DownloadManager 内部处理。
        DownloadManager.shared.startDownload(item: item, asset: asset)
        results.append("\(fileName)：已开始下载，可在「已下载」查看进度")
    }

    /// 汇总页导航动作（多仓库逐个点开，不同时打开多个详情）。
    var navigationEntries: [ShareEntry] {
        entries.filter { entry in
            guard entry.isSelected else { return false }
            switch entry.action {
            case .openRepo, .search, .openLink: return true
            default: return false
            }
        }
    }

    func discardBatch() {
        if let directory = presentation.directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

struct ShareBatchView: View {
    @StateObject private var model: ShareBatchViewModel
    @Environment(\.dismiss) private var dismiss

    init(presentation: ShareBatchPresentation) {
        _model = StateObject(wrappedValue:
            ShareBatchViewModel(presentation: presentation))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .preparing:
                    VStack(spacing: 16) {
                        ProgressView()
                        Text(model.preparingText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready, .executing:
                    entryList
                case .summary:
                    summaryList
                }
            }
            .navigationTitle("分享处理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.phase == .preparing {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("稍后") {
                            ShareImportManager.shared.dismissCurrent(snooze: true)
                            dismiss()
                        }
                    }
                }
                if model.phase == .ready {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("稍后") {
                            ShareImportManager.shared.dismissCurrent(snooze: true)
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(model.selectedCount == model.selectableCount
                               ? "取消全选" : "全选") {
                            model.setAllSelected(
                                model.selectedCount != model.selectableCount)
                        }
                        .disabled(model.selectableCount == 0)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if model.phase == .ready {
                    VStack(spacing: 10) {
                        Button {
                            Task { await model.execute() }
                        } label: {
                            Text("处理所选（\(model.selectedCount)）")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(model.selectedCount == 0)
                        Button("丢弃此分享", role: .destructive) {
                            model.discardBatch()
                            ShareImportManager.shared.dismissCurrent(snooze: false)
                            dismiss()
                        }
                        .font(.caption)
                    }
                    .padding()
                    .background(.bar)
                }
            }
        }
        .task { await model.prepare() }
        // 必须经稍后/丢弃/处理明确离开，避免滑动关闭后批次状态不清。
        .interactiveDismissDisabled(true)
    }

    private var entryList: some View {
        List {
            ForEach(ShareEntryGroup.allCases, id: \.self) { group in
                let groupEntries = model.entries.filter { $0.group == group }
                if !groupEntries.isEmpty {
                    Section(group.rawValue) {
                        ForEach(groupEntries) { entry in
                            entryRow(entry)
                        }
                    }
                }
            }
        }
    }

    private func entryRow(_ entry: ShareEntry) -> some View {
        Button {
            model.toggle(entry)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: entry.isSelectable
                      ? (entry.isSelected
                         ? "checkmark.circle.fill" : "circle")
                      : "xmark.circle")
                    .foregroundStyle(entry.isSelectable
                                     ? (entry.isSelected ? .blue : .secondary)
                                     : .red)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text(entry.previewNote ?? entry.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                Spacer(minLength: 0)
            }
        }
        .disabled(!entry.isSelectable || model.phase == .executing)
    }

    private var summaryList: some View {
        List {
            Section("处理结果") {
                ForEach(model.results, id: \.self) { result in
                    Text(result).font(.subheadline)
                }
                if model.failureCount > 0 {
                    Text("失败项已保留，重新打开 Getipa（分享批次）或重新打开文件可重试；成功项不会重复处理。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !model.navigationEntries.isEmpty {
                Section("打开") {
                    ForEach(model.navigationEntries) { entry in
                        Button(entry.title) {
                            openNavigation(entry)
                        }
                    }
                }
            }
            Section {
                Button("完成") {
                    ShareImportManager.shared.dismissCurrent(snooze: false)
                    dismiss()
                }
            }
        }
    }

    private func openNavigation(_ entry: ShareEntry) {
        ShareImportManager.shared.dismissCurrent(snooze: false)
        dismiss()
        switch entry.action {
        case .openRepo(let owner, let repo):
            Task { await ActionRouter.shared.openRepo(owner: owner, repo: repo) }
        case .search(let query):
            ActionRouter.shared.search(query)
        case .openLink(let urlString):
            if let url = URL(string: urlString) {
                ActionRouter.shared.handle(url: url)
            }
        default:
            break
        }
    }
}
