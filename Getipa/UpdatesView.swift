import SwiftUI

struct UpdatesView: View {
    @ObservedObject private var library = LibraryStore.shared
    /// 待确认取消监控的项目（弹窗防误触）。
    @State private var cancelCandidate: TrackedItem?

    var body: some View {
        NavigationStack {
            Group {
                if library.tracked.isEmpty {
                    ScrollView {
                        EmptyStateView(
                            icon: "bell.badge",
                            title: "暂无监控项目",
                            message: "下载到本地、收藏，或一键转入 LCSign 的项目会自动加入监控；有新版本时这里会列出并推送本地通知。"
                        )
                        .padding(.top, 60)
                    }
                    .refreshable { await library.checkForUpdates() }
                } else {
                    List {
                        if let message = library.lastCheckMessage {
                            Section {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !library.updatesAvailable.isEmpty {
                            Section("有更新（\(library.updatesAvailable.count)）") {
                                ForEach(library.updatesAvailable) { item in
                                    updateRow(item)
                                }
                            }
                        }
                        Section("全部监控（\(library.tracked.count)）") {
                            ForEach(library.tracked) { item in
                                trackedRow(item)
                                    .swipeActions(edge: .trailing) {
                                        // 暂停/恢复与取消监控并列；
                                        // Getipa 自身为默认监控，两者都不提供。
                                        if !item.isSelf {
                                            Button(role: .destructive) {
                                                cancelCandidate = item
                                            } label: {
                                                Label("取消监控", systemImage: "bell.slash.fill")
                                            }
                                            Button {
                                                library.togglePause(item)
                                                if item.isPaused {
                                                    Task { await library.checkForUpdates() }
                                                }
                                            } label: {
                                                Label(item.isPaused ? "恢复监控" : "暂停监控",
                                                      systemImage: item.isPaused ? "bell" : "bell.slash")
                                            }
                                            .tint(item.isPaused ? .green : .orange)
                                        }
                                    }
                            }
                        }
                    }
                    .refreshable { await library.checkForUpdates() }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("更新")
            .toolbarBackground(.regularMaterial, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .confirmationDialog(
                "取消监控 \(cancelCandidate?.repoFullName ?? "")？",
                isPresented: Binding(
                    get: { cancelCandidate != nil },
                    set: { if !$0 { cancelCandidate = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("取消监控", role: .destructive) {
                    if let item = cancelCandidate {
                        library.removeTracked(item)
                    }
                    cancelCandidate = nil
                }
                Button("保留监控", role: .cancel) { cancelCandidate = nil }
            } message: {
                Text("取消后该项目从监控列表移除，不再检查更新；已下载文件和收藏不受影响。只想暂时不提醒可用「暂停监控」。")
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await library.checkForUpdates() }
                    } label: {
                        if library.isCheckingUpdates {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(library.isCheckingUpdates)
                    .accessibilityLabel("立即检查更新")
                }
            }
        }
    }

    private func updateRow(_ item: TrackedItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RepoAvatar(urlString: item.avatarURL, fallbackKey: item.repoFullName, size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.repoFullName)
                        .font(.subheadline.weight(.semibold))
                    Text("\(item.knownTag) → \(item.latestTag ?? "")")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    if let name = item.latestAssetName {
                        Text("\(name)\(item.latestAssetSize.map { " · \(Format.fileSize($0))" } ?? "") · \(Format.date(item.latestPublishedAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if item.isFavorite {
                    Image(systemName: "heart.fill").foregroundStyle(.pink)
                }
            }
            HStack(spacing: 10) {
                Button {
                    LCSign.importTrackedUpdate(item)
                    library.markUpdateHandled(item)
                } label: {
                    Label("一键转入 LCSign 更新", systemImage: "paperplane.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!LCSign.isInstalled || item.latestAssetURL == nil)
                Button("忽略") {
                    library.markUpdateHandled(item)
                }
                .buttonStyle(.bordered)
            }
            if item.latestAssetURL == nil {
                Text("该项目没有带 IPA 的 Release（仅检测到新 tag），请到 GitHub 查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !LCSign.isInstalled {
                Text("未检测到 LCSign，无法一键转入。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 6)
    }

    private func trackedRow(_ item: TrackedItem) -> some View {
        HStack(spacing: 12) {
            RepoAvatar(urlString: item.avatarURL, fallbackKey: item.repoFullName, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.repoFullName)
                    .font(.subheadline.weight(.medium))
                Text(item.isPaused
                     ? "已暂停监控，已知版本 \(item.knownTag)"
                     : item.hasUpdate
                     ? "已知 \(item.knownTag)，最新 \(item.latestTag ?? "")"
                     : "已知版本 \(item.knownTag)\(item.latestTag.map { "，最新 \($0)" } ?? "")")
                    .font(.caption)
                    .foregroundStyle(item.hasUpdate && !item.isPaused ? .orange : .secondary)
                if let checked = item.lastCheckedAt {
                    Text("上次检查 \(Format.date(checked))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if item.isFavorite {
                Image(systemName: "heart.fill").foregroundStyle(.pink)
            }
            if item.isSelf {
                Badge(text: "默认监控", color: .indigo)
            } else if item.isPaused {
                Badge(text: "已暂停", color: .gray)
            } else if item.hasUpdate {
                Badge(text: "有更新", color: .orange)
            }
            if !item.isSelf {
                Button {
                    library.togglePause(item)
                    if item.isPaused {
                        Task { await library.checkForUpdates() }
                    }
                } label: {
                    Image(systemName: item.isPaused ? "bell" : "bell.slash")
                        .foregroundStyle(item.isPaused ? .green : .secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(item.isPaused ? "恢复监控" : "暂停监控")
                Button {
                    cancelCandidate = item
                } label: {
                    Image(systemName: "xmark.circle")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("取消监控")
            }
        }
        .padding(.vertical, 4)
        .opacity(item.isPaused ? 0.55 : 1)
    }
}
