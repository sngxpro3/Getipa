import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var selfUpdate = SelfUpdateManager.shared
    @ObservedObject private var router = ActionRouter.shared
    @ObservedObject private var shareImport = ShareImportManager.shared
    @State private var shareItem: ShareItem?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// 宽高双 regular（iPhone Duo 内屏 / iPad）走侧栏导航；
    /// 其余（普通 iPhone、Duo 外屏、iPhone 横屏）走原 TabView，零变化。
    private var isWide: Bool {
        AdaptiveLayout.isWide(horizontal: horizontalSizeClass,
                              vertical: verticalSizeClass)
    }

    var body: some View {
        ZStack {
            Group {
                if isWide {
                    wideBody
                } else {
                    tabBody
                }
            }
            // 桌宠悬浮层（v1.3.6）：命中区只含宠物本体，不挡页面。
            PetOverlayView()
        }
        .task {
            // 打开 App 时检查一次更新（含 Getipa 自身新版弹窗判定）。
            await selfUpdate.checkOnLaunch()
            // 分享待处理批次（跳转失败保留的）启动时提示，与自更新弹窗排队。
            shareImport.scanPendingBatches()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in
            shareImport.scanPendingBatches()
            shareImport.presentNextIfPossible()
        }
        .onChange(of: selfUpdate.promptTag) { _ in
            shareImport.presentNextIfPossible()
        }
        .onOpenURL { url in
            if url.isFileURL {
                // 文档类型兜底：文件 App「用 Getipa 打开」。
                shareImport.handleDocument(url: url)
            } else {
                router.handle(url: url)
            }
        }
        .sheet(item: $shareImport.presenting) { presentation in
            ShareBatchView(presentation: presentation)
        }
        .alert("本地记录提示", isPresented: Binding(
            get: { library.dataWarning != nil },
            set: { if !$0 { library.dataWarning = nil } }
        )) {
            Button("知道了", role: .cancel) { library.dataWarning = nil }
        } message: {
            Text(library.dataWarning ?? "")
        }
        .sheet(item: $router.repoDetailItem) { item in
            NavigationStack { DetailView(item: item) }
        }
        .alert("添加软件源？", isPresented: Binding(
            get: { router.confirmAddSourceURL != nil },
            set: { if !$0 { router.confirmAddSourceURL = nil } }
        )) {
            Button("添加") { Task { await router.confirmAddSource() } }
            Button("取消", role: .cancel) { router.confirmAddSourceURL = nil }
        } message: {
            Text("外部链接请求添加软件源：\(router.confirmAddSourceURL ?? "")\n请确认来源可信后再添加。")
        }
        .alert("下载 IPA？", isPresented: Binding(
            get: { router.confirmDownload != nil },
            set: { if !$0 { router.confirmDownload = nil } }
        )) {
            Button("下载") { router.confirmStartDownload() }
            Button("取消", role: .cancel) { router.confirmDownload = nil }
        } message: {
            Text("外部链接请求下载：\(router.confirmDownload?.name ?? "")\n\(router.confirmDownload?.url ?? "")")
        }
        .alert("提示", isPresented: Binding(
            get: { router.message != nil },
            set: { if !$0 { router.message = nil } }
        )) {
            Button("知道了", role: .cancel) { router.message = nil }
        } message: {
            Text(router.message ?? "")
        }
        // 自更新弹窗：有新版才弹；稍后=今天不再弹，跳过=该版本不再弹。
        .alert("Getipa 有新版本", isPresented: Binding(
            get: { selfUpdate.promptTag != nil },
            set: { if !$0 { selfUpdate.snooze() } }
        )) {
            Button("立即更新") { selfUpdate.startUpdate() }
            Button("稍后") { selfUpdate.snooze() }
            Button("跳过此版本", role: .destructive) { selfUpdate.skip() }
        } message: {
            Text("新版本 \(selfUpdate.promptTag ?? "") 已发布（当前 \(selfUpdate.currentTag)）。点「立即更新」自动下载最新版，下载完成后打开分享页，你可自选签名工具安装。")
        }
        // 自更新下载进度；关闭后若有待分享文件则打开分享页。
        .sheet(isPresented: $selfUpdate.isDownloading, onDismiss: {
            if let pending = selfUpdate.pendingShareItem {
                selfUpdate.pendingShareItem = nil
                shareItem = pending
            }
        }) {
            selfUpdateProgressSheet
        }
        .sheet(item: $shareItem) { share in
            ShareSheet(items: [share.url])
        }
        .alert("提示", isPresented: Binding(
            get: { selfUpdate.errorMessage != nil },
            set: { if !$0 { selfUpdate.errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { selfUpdate.errorMessage = nil }
        } message: {
            Text(selfUpdate.errorMessage ?? "")
        }
        // 下载完成前台弹窗（全局一份，避免各页重复弹；开关关闭时不设置此消息）。
        .alert("下载完成", isPresented: Binding(
            get: { downloads.lastCompletedMessage != nil },
            set: { if !$0 { downloads.lastCompletedMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { downloads.lastCompletedMessage = nil }
        } message: {
            Text(downloads.lastCompletedMessage ?? "")
        }
        // 已有文件直接分享（不经下载进度 sheet）时立即打开分享页。
        .onChange(of: selfUpdate.pendingShareItem?.id) { _ in
            if !selfUpdate.isDownloading, let pending = selfUpdate.pendingShareItem {
                selfUpdate.pendingShareItem = nil
                shareItem = pending
            }
        }
    }

    /// 窄屏（普通 iPhone / Duo 外屏）：原底部 TabView，代码与界面零变化。
    private var tabBody: some View {
        TabView(selection: $settings.selectedTab) {
            StoreView()
                .tabItem { Label("商店", systemImage: "bag.fill") }
                .tag(0)
            SearchView()
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                .tag(1)
            DownloadsView()
                .tabItem { Label("已下载", systemImage: "arrow.down.circle.fill") }
                .tag(2)
            UpdatesView()
                .tabItem { Label("更新", systemImage: "bell.badge.fill") }
                .badge(library.updatesAvailable.count)
                .tag(3)
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(4)
        }
    }

    /// 宽屏（Duo 内屏 / iPad）：左侧栏列五大页面，右侧显示所选页面；
    /// 页面内部仍是各自的 NavigationStack，详情在右栏内推进。
    private var wideBody: some View {
        NavigationSplitView {
            List(selection: Binding(
                get: { settings.selectedTab as Int? },
                set: { if let value = $0 { settings.selectedTab = value } }
            )) {
                Label("商店", systemImage: "bag.fill").tag(0)
                Label("搜索", systemImage: "magnifyingglass").tag(1)
                Label("已下载", systemImage: "arrow.down.circle.fill").tag(2)
                Label("更新", systemImage: "bell.badge.fill")
                    .badge(library.updatesAvailable.count)
                    .tag(3)
                Label("设置", systemImage: "gearshape.fill").tag(4)
            }
            .listStyle(.sidebar)
            .navigationTitle("Getipa")
        } detail: {
            wideDetail
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder
    private var wideDetail: some View {
        switch settings.selectedTab {
        case 1:
            SearchView()
        case 2:
            DownloadsView()
        case 3:
            UpdatesView()
        case 4:
            SettingsView()
        default:
            StoreView()
        }
    }

    private var selfUpdateProgressSheet: some View {
        VStack(spacing: 16) {
            Text("正在下载 Getipa \(selfUpdate.downloadingTag ?? "")")
                .font(.headline)
            if let url = selfUpdate.downloadingAssetURL,
               let progress = downloads.progressByURL[url] {
                ProgressView(value: progress.fraction)
                Text("下载中 \(Int(progress.fraction * 100))%（\(Format.fileSize(progress.receivedBytes)) / \(Format.fileSize(progress.totalBytes))）\(progress.speedBytesPerSecond > 0 ? " · \(Format.speed(progress.speedBytesPerSecond))" : "")")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                Text("正在准备下载…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text("下载完成后将自动打开分享页，请选择你常用的签名工具。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("取消下载", role: .destructive) {
                selfUpdate.cancelDownload()
            }
            .buttonStyle(.bordered)
        }
        .padding(28)
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}
