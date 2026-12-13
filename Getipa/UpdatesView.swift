import SwiftUI

struct UpdatesView: View {
    @ObservedObject private var library = LibraryStore.shared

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
                                        Button(role: .destructive) {
                                            library.removeTracked(item)
                                        } label: {
                                            Label("取消监控", systemImage: "bell.slash")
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
                Text(item.hasUpdate
                     ? "已知 \(item.knownTag)，最新 \(item.latestTag ?? "")"
                     : "已知版本 \(item.knownTag)\(item.latestTag.map { "，最新 \($0)" } ?? "")")
                    .font(.caption)
                    .foregroundStyle(item.hasUpdate ? .orange : .secondary)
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
            if item.hasUpdate {
                Badge(text: "有更新", color: .orange)
            }
        }
        .padding(.vertical, 4)
    }
}
