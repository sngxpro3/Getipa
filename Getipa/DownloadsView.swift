import SwiftUI

struct DownloadsView: View {
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var shareItem: ShareItem?
    @State private var pendingDelete: DownloadedItem?
    /// 排序方式（持久化）：时间 / 大小 / 名称。
    @AppStorage("downloadSort") private var sortRaw = DownloadSort.time.rawValue
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<String> = []
    @State private var showBatchDeleteConfirm = false

    enum DownloadSort: String, CaseIterable, Identifiable {
        case time = "按时间"
        case size = "按大小"
        case name = "按名称"
        var id: String { rawValue }
    }

    private var sort: DownloadSort { DownloadSort(rawValue: sortRaw) ?? .time }

    private var sortedDownloads: [DownloadedItem] {
        switch sort {
        case .time:
            return library.downloads.sorted { $0.downloadedAt > $1.downloadedAt }
        case .size:
            return library.downloads.sorted { $0.size > $1.size }
        case .name:
            return library.downloads.sorted {
                $0.assetName.localizedStandardCompare($1.assetName) == .orderedAscending
            }
        }
    }

    private var selectedItems: [DownloadedItem] {
        library.downloads.filter { selection.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.downloads.isEmpty && downloads.progressByURL.isEmpty {
                    ScrollView {
                        EmptyStateView(
                            icon: "arrow.down.circle",
                            title: "还没有本地下载",
                            message: "在商店或搜索里点「下载到本地」，IPA 会保存在这里，可随时通过分享面板转入 LCSign。"
                        )
                        .padding(.top, 60)
                    }
                } else {
                    List(selection: $selection) {
                        Section {
                            HStack(spacing: 16) {
                                Label("\(library.downloads.count) 个文件",
                                      systemImage: "doc.on.doc")
                                Label("占用 \(Format.fileSize(library.totalDownloadSize))",
                                      systemImage: "internaldrive")
                                Spacer()
                                Text(sort.rawValue)
                                    .foregroundStyle(.secondary)
                            }
                            .font(.subheadline.weight(.semibold))
                            .selectionDisabledCompat()
                        }
                        if !downloads.progressByURL.isEmpty {
                            Section("正在下载") {
                                ForEach(Array(downloads.progressByURL.keys.sorted()), id: \.self) { url in
                                    if let progress = downloads.progressByURL[url] {
                                        activeRow(url: url, progress: progress)
                                            .selectionDisabledCompat()
                                    }
                                }
                            }
                        }
                        Section {
                            ForEach(sortedDownloads) { item in
                                if editMode == .active {
                                    editRow(item).tag(item.id)
                                } else {
                                    row(item)
                                        .swipeActions(edge: .trailing) {
                                            Button(role: .destructive) {
                                                pendingDelete = item
                                            } label: {
                                                Label("删除", systemImage: "trash")
                                            }
                                        }
                                }
                            }
                        } header: {
                            Text("共 \(library.downloads.count) 个文件，占用 \(Format.fileSize(library.totalDownloadSize))")
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("已下载")
            .environment(\.editMode, $editMode)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if editMode == .active {
                        Button("删除所选（\(selection.count)）", role: .destructive) {
                            showBatchDeleteConfirm = true
                        }
                        .disabled(selection.isEmpty)
                        Button("完成") {
                            editMode = .inactive
                            selection = []
                        }
                    } else {
                        Menu {
                            ForEach(DownloadSort.allCases) { option in
                                Button {
                                    sortRaw = option.rawValue
                                } label: {
                                    if option == sort {
                                        Label(option.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(option.rawValue)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                        }
                        .accessibilityLabel("排序")
                        Button("编辑") { editMode = .active }
                            .disabled(library.downloads.isEmpty)
                    }
                }
            }
            .confirmationDialog(
                "删除所选 \(selection.count) 个文件？",
                isPresented: $showBatchDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    library.deleteDownloads(selectedItems)
                    selection = []
                    editMode = .inactive
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除所选本地 IPA 文件（占用 \(Format.fileSize(selectedItems.reduce(0) { $0 + $1.size }))），更新监控记录保留。此操作不可恢复。")
            }
            .toolbarBackground(.regularMaterial, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .sheet(item: $shareItem) { share in
                ShareSheet(items: [share.url])
            }
            .confirmationDialog("删除这个文件？", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let pendingDelete { library.deleteDownload(pendingDelete) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text(pendingDelete?.assetName ?? "")
            }
        }
    }

    private func activeRow(url: String, progress: DownloadManager.Progress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.assetName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer()
                Button("取消") {
                    downloads.cancelDownload(url: url)
                }
                .font(.caption)
            }
            ProgressView(value: progress.fraction)
            Text("下载中 \(Int(progress.fraction * 100))%（\(Format.fileSize(progress.receivedBytes)) / \(Format.fileSize(progress.totalBytes))）\(progress.speedBytesPerSecond > 0 ? " · \(Format.speed(progress.speedBytesPerSecond))" : "")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    /// 编辑模式简化行：只展示信息供多选，不带按钮/跳转，避免与选择手势冲突。
    private func editRow(_ item: DownloadedItem) -> some View {
        HStack(spacing: 12) {
            RepoAvatar(urlString: item.avatarURL, fallbackKey: item.repoFullName, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.assetName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text("\(item.repoFullName) · \(item.tag) · \(Format.fileSize(item.size))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ item: DownloadedItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RepoAvatar(urlString: item.avatarURL, fallbackKey: item.repoFullName, size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.assetName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text("\(item.repoFullName) · \(item.tag)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(Format.fileSize(item.size)) · \(Format.date(item.downloadedAt)) 下载")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            if item.checksumOK == false {
                Label("SHA256 与 GitHub 记录不符，请谨慎使用", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if item.checksumOK == true {
                Label("SHA256 校验通过", systemImage: "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            HStack(spacing: 10) {
                Button {
                    shareItem = ShareItem(url: library.fileURL(for: item))
                } label: {
                    Label("转入 LCSign / 分享", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button(role: .destructive) {
                    pendingDelete = item
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("删除")
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        // 整行点击进项目版本下载详情；行内按钮与左滑删除不受影响。
        .background(
            NavigationLink {
                ProjectDetailLoaderView(owner: item.owner, repo: item.repo,
                                        fullName: item.repoFullName)
            } label: {
                EmptyView()
            }
            .opacity(0)
        )
    }
}

// MARK: - iOS 16 兼容

private extension View {
    /// selectionDisabled 是 iOS 17 API；iOS 16 上不禁用选择（统计/下载中行无 tag，不会被选中）。
    @ViewBuilder
    func selectionDisabledCompat() -> some View {
        if #available(iOS 17.0, *) {
            self.selectionDisabled()
        } else {
            self
        }
    }
}
