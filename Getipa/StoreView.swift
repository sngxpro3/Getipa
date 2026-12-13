import SwiftUI

struct StoreView: View {
    @StateObject private var viewModel = StoreViewModel()
    @ObservedObject private var settings = AppSettings.shared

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
            .onAppear {
                // 从设置页改完条数回来时，按新条数校准展示（不足自动扩池）。
                viewModel.storeAppeared()
            }
            .onChange(of: viewModel.track) { _, _ in
                viewModel.storeAppeared()
            }
            .onChange(of: settings.hotPageSize) { _, _ in
                viewModel.applyHotPageSize()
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
                    if viewModel.track == .hot {
                        TrackBanner(
                            icon: "flame.fill",
                            title: "热门精选",
                            message: "根据 GitHub 仓库热度及星标数量随机推荐，每批 \(settings.hotPageSize) 个（可在「设置」调整为 3~10 个），点「换一批」换一组没看过的。",
                            colors: [.indigo, .purple]
                        )
                        if let notice = viewModel.hotNotice {
                            Label(notice, systemImage: "checkmark.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        HStack {
                            if viewModel.hotFromCache {
                                Label("本地缓存", systemImage: "clock.arrow.circlepath")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                Task { await viewModel.shuffleHot() }
                            } label: {
                                if viewModel.isShufflingHot {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("正在找新项目…")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                } else {
                                    Label("换一批", systemImage: "arrow.triangle.2.circlepath")
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isShufflingHot || viewModel.isLoadingHot)
                        }
                    } else {
                        TrackBanner(
                            icon: "seal.fill",
                            title: "少年歌行pro推荐",
                            message: "本页面是公众号少年歌行pro 甄选推荐的项目，每条都附推荐语，放心食用。",
                            colors: [.orange, .pink]
                        )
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
