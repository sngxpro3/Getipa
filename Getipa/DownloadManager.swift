import CryptoKit
import Foundation

/// 本地下载：带进度，完成后 SHA256 校验并登记到 LibraryStore。
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    struct Progress: Equatable {
        var fraction: Double
        var receivedBytes: Int64
        var totalBytes: Int64
    }

    /// key = 资产直链（原始 GitHub URL）
    @Published private(set) var progressByURL: [String: Progress] = [:]
    @Published var errorMessage: String?
    @Published var lastCompletedMessage: String?

    private struct Pending {
        let item: StoreItem
        let asset: GHAsset
        let originalURL: String
    }

    private var pendingByTaskID: [Int: Pending] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
    }

    func isDownloading(url: String) -> Bool {
        progressByURL[url] != nil
    }

    func startDownload(item: StoreItem, asset: GHAsset) {
        let originalURL = asset.browserDownloadURL
        guard progressByURL[originalURL] == nil else { return }
        let effectiveURL = AppSettings.shared.mirrored(originalURL)
        guard let url = URL(string: effectiveURL) else {
            errorMessage = "下载链接无效。"
            return
        }
        var request = URLRequest(url: url)
        request.setValue("Getipa/1.0.1 (iOS)", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)
        pendingByTaskID[task.taskIdentifier] = Pending(item: item, asset: asset, originalURL: originalURL)
        progressByURL[originalURL] = Progress(fraction: 0, receivedBytes: 0, totalBytes: asset.size)
        task.resume()
    }

    func cancelDownload(url: String) {
        for (taskID, pending) in pendingByTaskID where pending.originalURL == url {
            session.getAllTasks { tasks in
                tasks.first { $0.taskIdentifier == taskID }?.cancel()
            }
        }
    }

    // MARK: - 完成处理（主线程）

    fileprivate func handleFinished(taskID: Int, tempURL: URL) {
        guard let pending = pendingByTaskID.removeValue(forKey: taskID) else { return }
        progressByURL.removeValue(forKey: pending.originalURL)

        let asset = pending.asset
        let safeName = Self.sanitizedFileName(asset.name)
        let destination = LibraryStore.downloadsDirectory.appendingPathComponent(safeName)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: tempURL, to: destination)
        } catch {
            errorMessage = "保存下载文件失败：\(error.localizedDescription)"
            return
        }

        let sha256 = Self.sha256Hex(ofFileAt: destination)
        let expected = asset.sha256Hex
        let checksumOK: Bool?
        if let expected, let sha256 {
            checksumOK = (expected == sha256)
        } else {
            checksumOK = nil
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?
            .int64Value ?? asset.size

        let record = DownloadedItem(
            owner: pending.item.repo.ownerLogin,
            repo: pending.item.repo.repoName,
            repoFullName: pending.item.repo.fullName,
            tag: pending.item.release.tagName,
            assetName: asset.name,
            fileName: safeName,
            size: size,
            sha256: sha256,
            checksumOK: checksumOK,
            downloadURL: pending.originalURL,
            downloadedAt: Date(),
            avatarURL: pending.item.repo.owner.avatarURL
        )
        LibraryStore.shared.addDownload(record)
        NotificationManager.requestAuthorizationIfNeeded()
        if checksumOK == false {
            lastCompletedMessage = "已下载 \(asset.name)，但 SHA256 与 GitHub 记录不符，请谨慎使用（可能镜像文件被篡改或下载损坏）。"
        } else {
            lastCompletedMessage = "已下载 \(asset.name)，可在「已下载」里转入 LCSign。"
        }
    }

    fileprivate func handleFailed(taskID: Int, error: Error) {
        guard let pending = pendingByTaskID.removeValue(forKey: taskID) else { return }
        progressByURL.removeValue(forKey: pending.originalURL)
        if (error as NSError).code != NSURLErrorCancelled {
            errorMessage = "下载失败：\(error.localizedDescription)"
        }
    }

    fileprivate func handleProgress(taskID: Int, received: Int64, total: Int64) {
        guard let pending = pendingByTaskID[taskID] else { return }
        let expectedTotal = total > 0 ? total : pending.asset.size
        let fraction = expectedTotal > 0 ? Double(received) / Double(expectedTotal) : 0
        progressByURL[pending.originalURL] = Progress(
            fraction: min(max(fraction, 0), 1),
            receivedBytes: received,
            totalBytes: expectedTotal
        )
    }

    // MARK: - 工具

    static func sanitizedFileName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
        return cleaned.isEmpty ? "download.ipa" : cleaned
    }

    /// 流式计算文件 SHA256，避免大 IPA 全量载入内存。
    static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            } catch {
                return nil
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - URLSessionDownloadDelegate
// delegate 回调在后台队列；文件必须在回调返回前移走，
// 因此先同步移到临时位置，再切主线程做校验与登记。

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let taskID = downloadTask.taskIdentifier
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("getipa-\(UUID().uuidString).ipa")
        do {
            try FileManager.default.moveItem(at: location, to: staging)
        } catch {
            Task { @MainActor in
                DownloadManager.shared.handleFailed(taskID: taskID, error: error)
            }
            return
        }
        Task { @MainActor in
            DownloadManager.shared.handleFinished(taskID: taskID, tempURL: staging)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        let taskID = task.taskIdentifier
        Task { @MainActor in
            DownloadManager.shared.handleFailed(taskID: taskID, error: error)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in
            DownloadManager.shared.handleProgress(
                taskID: taskID, received: totalBytesWritten, total: totalBytesExpectedToWrite)
        }
    }
}
