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
        // iOS 18 起废弃的 openURL: 在扩展里被系统强制返回 false
        // （真机现象：点「在 Getipa 中打开」什么都不发生），必须改用
        // 现代 openURL:options:completionHandler:，并以真实回调判定
        // 成功/失败，不能再假设调用即成功。级联尝试：
        // UIWindowScene → UIApplication（响应链）→ extensionContext。
        var candidates: [AnyObject] = []
        if let scene = view.window?.windowScene {
            candidates.append(scene)
        }
        var responder: UIResponder? = self
        while let current = responder {
            if current is UIWindowScene || current is UIApplication {
                if !candidates.contains(where: { $0 === current }) {
                    candidates.append(current)
                }
            }
            responder = current.next
        }

        var finished = false
        func finish(_ success: Bool) {
            guard !finished else { return }
            finished = true
            if success {
                // 给系统留出切到主 App 的时间再结束扩展，避免打开被取消。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.complete()
                }
            } else {
                model.errorMessage =
                    "无法自动打开 Getipa，请手动打开 Getipa 后重试分享。"
            }
        }

        func attempt(_ index: Int) {
            guard !finished else { return }
            guard index < candidates.count else {
                // 兜底：extensionContext.open（share-services 不保证可用）。
                extensionContext?.open(url) { success in
                    DispatchQueue.main.async { finish(success) }
                }
                return
            }
            // 单次尝试 2 秒无回调视为失败，继续下一候选，避免无回应。
            var callbackFired = false
            let timeout = DispatchWorkItem {
                guard !callbackFired else { return }
                callbackFired = true
                attempt(index + 1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
            let invoked = invokeOpen(on: candidates[index], url: url) { success in
                DispatchQueue.main.async {
                    guard !callbackFired else { return }
                    callbackFired = true
                    timeout.cancel()
                    if success { finish(true) } else { attempt(index + 1) }
                }
            }
            if !invoked {
                timeout.cancel()
                callbackFired = true
                attempt(index + 1)
            }
        }
        attempt(0)
    }

    /// 扩展内 UIApplication.shared / UIScene.open 编译期不可用，
    /// 经 ObjC 运行时动态调用现代 openURL:options:completionHandler:
    /// （废弃的 openURL: 自 iOS 18 起在扩展内被强制返回 false）。
    private func invokeOpen(on target: AnyObject, url: URL,
                            completion: @escaping (Bool) -> Void) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        guard let object = target as? NSObject,
              object.responds(to: selector) else {
            return false
        }
        typealias Completion = @convention(block) (Bool) -> Void
        typealias Method = @convention(c) (AnyObject, Selector, URL,
                                           NSDictionary?, Completion?) -> Void
        let method = unsafeBitCast(object.method(for: selector), to: Method.self)
        method(object, selector, url, nil) { success in
            completion(success)
        }
        return true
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
