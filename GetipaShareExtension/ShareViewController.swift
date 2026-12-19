import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Share Extension 入口（v1.5.2）

/// 接收 URL / 文本，分类后展示动作，点按跳主 App getipa:// 路由。
/// 添加源与下载不在扩展内执行：主 App ActionRouter 登记待确认项，
/// ContentView 弹窗经用户确认后才执行，扩展不能静默添加/下载。
final class ShareViewController: UIViewController {

    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let hosting = UIHostingController(
            rootView: ShareView(model: model,
                                onOpen: { [weak self] action in
                                    self?.openMainApp(action: action)
                                },
                                onCancel: { [weak self] in
                                    self?.cancel()
                                }))
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)

        loadSharedContent()
    }

    // MARK: 读取分享内容（URL 优先，其次文本）

    private func loadSharedContent() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem])?
            .flatMap { $0.attachments ?? [] } ?? []
        let fallbackText = (extensionContext?.inputItems as? [NSExtensionItem])?
            .compactMap { $0.attributedContentText?.string }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        if let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
        }) {
            provider.loadItem(forTypeIdentifier: UTType.url.identifier,
                              options: nil) { [weak self] item, _ in
                let url = item as? URL
                    ?? (item as? String).flatMap(URL.init(string:))
                DispatchQueue.main.async {
                    if let url, let action = ShareClassifier.classify(url: url) {
                        self?.model.action = action
                    } else if let fallbackText {
                        self?.model.action = ShareClassifier.classify(text: fallbackText)
                    }
                    self?.model.isLoading = false
                }
            }
            return
        }

        if let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }) {
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier,
                              options: nil) { [weak self] item, _ in
                let text = item as? String
                    ?? (item as? NSAttributedString)?.string
                    ?? fallbackText
                DispatchQueue.main.async {
                    if let text {
                        self?.model.action = ShareClassifier.classify(text: text)
                    }
                    self?.model.isLoading = false
                }
            }
            return
        }

        if let fallbackText {
            model.action = ShareClassifier.classify(text: fallbackText)
        }
        model.isLoading = false
    }

    // MARK: 打开主 App

    private func openMainApp(action: ShareAction) {
        guard let url = action.routeURL else {
            model.errorMessage = "链接构造失败，请复制链接后在 Getipa 内打开。"
            return
        }
        if openViaResponderChain(url) {
            // 给系统留出切到主 App 的时间再结束扩展，避免打开被取消。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.complete()
            }
            return
        }
        // 兜底：extensionContext.open（部分系统版本/扩展类型可用）。
        extensionContext?.open(url) { [weak self] success in
            DispatchQueue.main.async {
                if success {
                    self?.complete()
                } else {
                    self?.model.errorMessage =
                        "无法自动打开 Getipa，请手动打开 Getipa 后重试分享。"
                }
            }
        }
    }

    /// 扩展内 UIApplication.shared 不可用；沿响应链找到 UIApplication
    /// 并调用 openURL: 打开 getipa:// 路由（分享扩展打开宿主 App 的
    /// 通行做法，extensionContext.open 对 share-services 不保证可用）。
    private func openViaResponderChain(_ url: URL) -> Bool {
        let selector = NSSelectorFromString("openURL:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector),
               !(current is UIViewController),
               !(current is UIView) {
                _ = current.perform(selector, with: url)
                return true
            }
            responder = current.next
        }
        return false
    }

    private func complete() {
        extensionContext?.completeRequest(returningItems: nil,
                                          completionHandler: nil)
    }

    private func cancel() {
        extensionContext?.cancelRequest(
            withError: NSError(domain: "com.sngx.getipa.share",
                               code: NSUserCancelledError))
    }
}

// MARK: - 界面

/// 仅在主队列读写（loadItem 回调已切回主队列）。
final class ShareModel: ObservableObject {
    @Published var action: ShareAction?
    @Published var isLoading = true
    @Published var errorMessage: String?
}

struct ShareView: View {
    @ObservedObject var model: ShareModel
    let onOpen: (ShareAction) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if model.isLoading {
                    ProgressView("正在识别分享内容…")
                } else if let action = model.action {
                    Image(systemName: action.systemImage)
                        .font(.system(size: 44))
                        .foregroundStyle(.blue)
                    Text(action.title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text(action.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .truncationMode(.middle)
                    Button {
                        onOpen(action)
                    } label: {
                        Text("在 Getipa 中打开")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("无法识别分享内容")
                        .font(.headline)
                    Text("支持分享 GitHub 仓库、软件源链接、IPA 直链或关键词文本到 Getipa。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let errorMessage = model.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                Spacer()
            }
            .padding(24)
            .navigationTitle("Getipa")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}
