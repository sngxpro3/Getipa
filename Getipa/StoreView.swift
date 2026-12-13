import SwiftUI

struct StoreView: View {
    @StateObject private var viewModel = StoreViewModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("链路", selection: $viewModel.track) {
                    ForEach(StoreViewModel.Track.allCases) { track in
                        Text(track.rawValue).tag(track)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)

                content
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Getipa 商店")
            .task {
                await viewModel.loadIfNeeded()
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

    @ViewBuilder
    private var content: some View {
        let items = viewModel.track == .hot ? viewModel.hotItems : viewModel.recommendedItems
        let loading = viewModel.track == .hot ? viewModel.isLoadingHot : viewModel.isLoadingRecommended

        if items.isEmpty && loading {
            VStack(spacing: 12) {
                ProgressView()
                Text(viewModel.track == .hot
                     ? "正在按热度筛选带 IPA 的项目…"
                     : "正在加载少年歌行pro推荐…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            ScrollView {
                EmptyStateView(
                    icon: "tray",
                    title: "暂无可展示的项目",
                    message: "可能是网络问题或 GitHub API 额度用完。下拉刷新重试，或到「设置」填 GitHub Token 提高额度。"
                )
                .padding(.top, 60)
            }
            .refreshable { await viewModel.refreshCurrent() }
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    if viewModel.track == .hot && viewModel.hotFromCache {
                        Label("当前展示本地缓存，下拉可刷新", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(items) { item in
                        NavigationLink {
                            DetailView(item: item)
                        } label: {
                            StoreCard(item: item)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 20)
            }
            .refreshable { await viewModel.refreshCurrent() }
        }
    }
}
