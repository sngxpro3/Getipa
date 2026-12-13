import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query = ""
    @Published private(set) var results: [StoreItem] = []
    @Published private(set) var isSearching = false
    @Published var errorMessage: String?
    @Published private(set) var hasSearched = false

    private let api = GitHubAPI.shared

    func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSearching else { return }
        isSearching = true
        hasSearched = true
        defer { isSearching = false }
        let includePrerelease = AppSettings.shared.includePrerelease
        do {
            // 粘贴的是仓库链接 / owner/repo 时直接定位单个仓库
            if let ref = RepoRefParser.parse(text), text.contains("/") {
                let repo = try await api.repository(owner: ref.owner, repo: ref.repo)
                if let item = try await api.verifiedStoreItem(repo: repo, includePrerelease: includePrerelease) {
                    results = [item]
                } else {
                    results = []
                    errorMessage = "\(repo.fullName) 的最新 Release 没有 IPA 资产，已按规则过滤。"
                }
                return
            }
            let repos = try await api.searchRepositories(
                query: "\(text) archived:false fork:false", perPage: 30)
            results = try await api.verifiedStoreItems(
                repos: repos, includePrerelease: includePrerelease, maxResults: 20)
            if results.isEmpty {
                errorMessage = "没有找到最新 Release 带 IPA 的项目，换个关键词试试，或直接粘贴仓库链接。"
            }
        } catch {
            results = []
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

struct SearchView: View {
    @StateObject private var viewModel = SearchViewModel()

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.isSearching {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在搜索并验证 IPA 资产…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.results.isEmpty {
                    ScrollView {
                        EmptyStateView(
                            icon: "magnifyingglass",
                            title: viewModel.hasSearched ? "没有结果" : "搜索 IPA 项目",
                            message: "输入关键词搜索 GitHub，只显示最新 Release 带 IPA 的项目；也可以直接粘贴仓库链接或 owner/repo 手动添加。"
                        )
                        .padding(.top, 60)
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(viewModel.results) { item in
                                NavigationLink {
                                    DetailView(item: item)
                                } label: {
                                    StoreCard(item: item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 14)
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .toolbarBackground(.regularMaterial, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .navigationTitle("搜索")
            .searchable(text: $viewModel.query, prompt: "关键词、仓库链接或 owner/repo")
            .onSubmit(of: .search) {
                Task { await viewModel.search() }
            }
            .alert("提示", isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )) {
                Button("知道了", role: .cancel) { viewModel.errorMessage = nil }
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
        }
    }
}
