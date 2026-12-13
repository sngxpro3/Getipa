import Foundation

/// 商店双链路数据：热门精选（自动）+ 少年歌行pro推荐（人工）。
@MainActor
final class StoreViewModel: ObservableObject {
    enum Track: String, CaseIterable, Identifiable {
        case hot = "热门精选"
        case recommended = "少年歌行pro推荐"
        var id: String { rawValue }
    }

    @Published var track: Track = .hot
    /// 当前展示的一批热门精选（条数由设置 hotPageSize 决定）。
    @Published private(set) var hotItems: [StoreItem] = []
    /// 热门候选池：比一页大，「换一批」只从池中随机抽取，不打 API。
    private(set) var hotPool: [StoreItem] = []
    @Published private(set) var recommendedItems: [StoreItem] = []
    @Published private(set) var isLoadingHot = false
    @Published private(set) var isLoadingRecommended = false
    @Published var errorMessage: String?
    @Published private(set) var hotFromCache = false

    private let api = GitHubAPI.shared
    private var didLoad = false

    /// 内置种子：首次安装且无缓存/限流时，先验证这些仓库兜底展示。
    /// 它们仍会走「最新 Release 带 IPA 才展示」的验证，不合格自动过滤。
    private let seedRefs: [RepoRef] = [
        RepoRef(owner: "SideStore", repo: "SideStore"),
        RepoRef(owner: "LiveContainer", repo: "LiveContainer"),
        RepoRef(owner: "khcrysalis", repo: "Feather"),
        RepoRef(owner: "utmapp", repo: "UTM"),
        RepoRef(owner: "StephenDev0", repo: "StikDebug"),
        RepoRef(owner: "sngxpro3", repo: "t9-dialer"),
    ]

    func loadIfNeeded() async {
        guard !didLoad else { return }
        didLoad = true
        // 先读缓存立刻展示，再后台刷新
        if let cached = HotCache.load() {
            setHotPool(cached)
            hotFromCache = true
        }
        async let hot: Void = refreshHot()
        async let rec: Void = refreshRecommended()
        _ = await (hot, rec)
    }

    func refreshCurrent() async {
        switch track {
        case .hot: await refreshHot(force: true)
        case .recommended: await refreshRecommended()
        }
    }

    // MARK: - 热门精选

    func refreshHot(force: Bool = false) async {
        guard !isLoadingHot else { return }
        if !force, HotCache.isFresh(), !hotItems.isEmpty {
            return
        }
        isLoadingHot = true
        defer { isLoadingHot = false }
        let includePrerelease = AppSettings.shared.includePrerelease
        do {
            // GitHub 搜索无法直接筛「Release 带 IPA」，先按热度搜 iOS 相关仓库，再逐个验证。
            let repos = try await api.searchRepositories(
                query: "topic:ios stars:>300 archived:false fork:false",
                perPage: 50
            )
            var items = try await api.verifiedStoreItems(
                repos: repos, includePrerelease: includePrerelease, maxResults: 30
            )
            if items.isEmpty {
                items = try await seedItems(includePrerelease: includePrerelease)
            }
            if !items.isEmpty {
                setHotPool(items)
                hotFromCache = false
                HotCache.save(items)
            }
        } catch {
            // 离线/限流：有缓存就继续展示缓存；完全没数据再试种子并报错提示。
            if hotItems.isEmpty {
                if let seeded = try? await seedItems(includePrerelease: includePrerelease),
                   !seeded.isEmpty {
                    setHotPool(seeded)
                    hotFromCache = true
                }
            } else {
                hotFromCache = true
            }
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 设置热门池并随机抽取第一批展示。
    private func setHotPool(_ pool: [StoreItem]) {
        hotPool = pool
        hotItems = Self.randomBatch(from: pool, size: AppSettings.shared.hotPageSize, excluding: [])
    }

    /// 「换一批」：从池中随机抽取与当前批不重复的一组（池不足时尽量轮换），不请求 API。
    func shuffleHot() {
        guard hotPool.count > 1 else { return }
        let size = AppSettings.shared.hotPageSize
        let currentIDs = Set(hotItems.map(\.id))
        var batch = Self.randomBatch(from: hotPool, size: size, excluding: currentIDs)
        if batch.isEmpty {
            batch = Self.randomBatch(from: hotPool, size: size, excluding: [])
        }
        hotItems = batch
    }

    /// 设置里改了每页条数后，按新条数重新抽取展示（不请求 API）。
    func applyHotPageSize() {
        guard !hotPool.isEmpty else { return }
        let size = AppSettings.shared.hotPageSize
        guard hotItems.count != min(size, hotPool.count) else { return }
        hotItems = Self.randomBatch(from: hotPool, size: size, excluding: [])
    }

    private static func randomBatch(from pool: [StoreItem], size: Int,
                                    excluding excludedIDs: Set<String>) -> [StoreItem] {
        let candidates = pool.filter { !excludedIDs.contains($0.id) }
        let source = candidates.count >= min(size, pool.count) ? candidates : pool
        return Array(source.shuffled().prefix(size))
    }

    private func seedItems(includePrerelease: Bool) async throws -> [StoreItem] {
        var repos: [GHRepository] = []
        for ref in seedRefs {
            if let repo = try? await api.repository(owner: ref.owner, repo: ref.repo) {
                repos.append(repo)
            }
        }
        return try await api.verifiedStoreItems(
            repos: repos, includePrerelease: includePrerelease, maxResults: 30
        )
    }

    // MARK: - 少年歌行pro推荐

    func refreshRecommended() async {
        guard !isLoadingRecommended else { return }
        isLoadingRecommended = true
        defer { isLoadingRecommended = false }
        let includePrerelease = AppSettings.shared.includePrerelease

        let recommendations: [Recommendation]
        if let fetched = try? await api.fetchRecommendations(), !fetched.isEmpty {
            recommendations = fetched
        } else if let bundled = Self.bundledRecommendations() {
            recommendations = bundled
        } else {
            recommendations = []
        }

        var items: [StoreItem] = []
        for rec in recommendations {
            do {
                let repo = try await api.repository(owner: rec.owner, repo: rec.repo)
                if var item = try await api.verifiedStoreItem(repo: repo, includePrerelease: includePrerelease) {
                    item.recommendationNote = rec.note
                    item.recommendationCategory = rec.category
                    items.append(item)
                }
            } catch let error as GitHubAPIError {
                if case .rateLimited = error {
                    errorMessage = error.errorDescription
                    break
                }
                continue
            } catch {
                continue
            }
        }
        if !items.isEmpty || recommendedItems.isEmpty {
            recommendedItems = items
        }
    }

    static func bundledRecommendations() -> [Recommendation]? {
        guard let url = Bundle.main.url(forResource: "recommendations", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? RecommendationsParser.parse(data: data)
    }
}

// MARK: - 热门精选本地缓存

enum HotCache {
    private struct Payload: Codable {
        let savedAt: Date
        let items: [StoreItem]
    }

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("hot-items-cache.json")
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func save(_ items: [StoreItem]) {
        let payload = Payload(savedAt: Date(), items: items)
        if let data = try? encoder().encode(payload) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    static func load() -> [StoreItem]? {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? decoder().decode(Payload.self, from: data),
              !payload.items.isEmpty else {
            return nil
        }
        return payload.items
    }

    /// 缓存 6 小时内视为新鲜，避免频繁消耗 API 额度。
    static func isFresh() -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? decoder().decode(Payload.self, from: data) else {
            return false
        }
        return Date().timeIntervalSince(payload.savedAt) < 6 * 3600
    }
}
