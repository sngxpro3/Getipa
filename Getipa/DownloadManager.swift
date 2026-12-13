import CryptoKit
import Foundation

/// 本地下载：带进度与速度显示，完成后 SHA256 校验并登记到 LibraryStore。
///
/// v1.0.2 下载优化（LCSign 为闭源，按其文档行为——URLSession 默认、
/// 单请求 60 秒 / 整体 6 小时——叠加通用提速手段）：
/// - 进度回调节流：约每 0.25 秒或进度变化 ≥1% 才更新界面，
///   不再每块数据都切主线程刷 @Published（旧版主线程与 SwiftUI 重绘被刷爆）。
/// - 动态分块多连接（参照 Gopeed 的分块调度思路）：文件 >8MB 且服务器
///   支持 Range（探测到 206）时切成许多 1~2MB 小块，4~8 个 worker
///   从块队列动态领取，谁先下完谁领下一块，慢连接只拖住一小块；
///   单块失败自动重试（最多 3 次、间隔递增），重试仍失败才整单
///   回退单连接（只回退一次）。不支持 Range 直接单连接。
/// - 连接配置：每主机最多 8 连接、不等网络恢复、禁用缓存、
///   Accept-Encoding: identity（IPA 已压缩，避免无谓解压）。
/// - 进度带实时速度（MB/s），方便判断镜像/代理是否生效。
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    struct Progress: Equatable {
        var assetName: String
        var fraction: Double
        var receivedBytes: Int64
        var totalBytes: Int64
        var speedBytesPerSecond: Double
    }

    /// key = 资产直链（原始 GitHub URL）
    @Published private(set) var progressByURL: [String: Progress] = [:]
    @Published var errorMessage: String?
    @Published var lastCompletedMessage: String?

    fileprivate struct Pending {
        let item: StoreItem
        let asset: GHAsset
        let originalURL: String
        let effectiveURL: URL
    }

    /// 一个下载任务的全部状态。delegate 回调在串行队列、启停在主线程，
    /// 所有可变状态都经 manager 的 lock 保护。
    fileprivate final class Job {
        let pending: Pending
        var generation = 0
        var cancelledByUser = false
        var finished = false
        var didFallbackToSingle = false
        var tasks: [URLSessionTask] = []
        // 动态分块状态：块队列 + 多 worker 领取（参照 Gopeed 分块调度）
        var assembledURL: URL?
        var chunkSize: Int64 = 0
        var chunkCount = 0
        var workerCount = 0
        /// 下一块未领取的下标（块队列指针）。
        var nextChunkIndex = 0
        /// 等待重试的块（下标 -> 可重试时间），到期后优先被 worker 领取。
        var retryReadyAt: [Int: Date] = [:]
        var chunkReceived: [Int64] = []
        var chunkReceivedTotal: Int64 = 0
        var chunkDone: [Bool] = []
        var chunkAttempts: [Int] = []
        /// 响应非 206 被主动取消的块，didComplete 时按失败（而非用户取消）处理。
        var chunkResponseFailed: Set<Int> = []
        var completedChunks = 0
        var activeChunkTasks = 0
        var chunkHandles: [Int: FileHandle] = [:]
        // 单连接状态
        var singleReceived: Int64 = 0
        var totalBytes: Int64
        // 进度节流与速度估算
        var lastPublishDate = Date.distantPast
        var lastPublishedFraction = -1.0
        var lastSpeedDate = Date()
        var lastSpeedBytes: Int64 = 0
        var speedBytesPerSecond: Double = 0

        init(pending: Pending) {
            self.pending = pending
            self.totalBytes = pending.asset.size
        }

        var receivedBytes: Int64 {
            chunkCount == 0 ? singleReceived : chunkReceivedTotal
        }

        func chunkRange(_ index: Int) -> (start: Int64, end: Int64, length: Int64) {
            let start = Int64(index) * chunkSize
            let end = min(start + chunkSize, totalBytes) - 1
            return (start, end, end - start + 1)
        }
    }

    private var jobsByURL: [String: Job] = [:]
    /// taskIdentifier -> (job, 分块下标；单连接为 -1, generation)
    // 以下两项被 delegate 后台队列访问，靠 lock 自行保护，故标 nonisolated(unsafe)。
    nonisolated(unsafe) private var jobByTaskID: [Int: (job: Job, chunk: Int, generation: Int)] = [:]
    nonisolated(unsafe) private let lock = NSLock()
    /// Range 探测任务的 continuation（taskIdentifier -> continuation），lock 保护。
    nonisolated(unsafe) private var probeContinuations: [Int: CheckedContinuation<Int64?, Never>] = [:]

    // 首次访问在主线程（探测任务），之后 delegate 队列的 launchWorkers 也会用。
    nonisolated(unsafe) private lazy var session: URLSession = {
        let config = Self.makeConfiguration()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.sngx.getipa.download-delegate"
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()


    private static func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return config
    }

    private override init() {
        super.init()
    }

    func isDownloading(url: String) -> Bool {
        progressByURL[url] != nil
    }

    func startDownload(item: StoreItem, asset: GHAsset) {
        let originalURL = asset.browserDownloadURL
        guard jobsByURL[originalURL] == nil else { return }
        let effectiveURLString = AppSettings.shared.mirrored(originalURL)
        guard let effectiveURL = URL(string: effectiveURLString) else {
            errorMessage = "下载链接无效。"
            return
        }
        let pending = Pending(item: item, asset: asset,
                              originalURL: originalURL, effectiveURL: effectiveURL)
        let job = Job(pending: pending)
        jobsByURL[originalURL] = job
        publishProgress(job: job, force: true)
        // 脱离视图生命周期的任务：探测 Range 后决定分段或单连接。
        Task { [weak self] in
            await self?.begin(job: job)
        }
    }

    func cancelDownload(url: String) {
        guard let job = jobsByURL[url] else { return }
        lock.lock()
        job.cancelledByUser = true
        job.generation += 1
        let tasks = job.tasks
        job.tasks = []
        cleanupAssembled(job: job)
        lock.unlock()
        tasks.forEach { $0.cancel() }
        jobsByURL.removeValue(forKey: url)
        progressByURL.removeValue(forKey: url)
    }

    // MARK: - 启动：探测与分块

    private func begin(job: Job) async {
        let threshold: Int64 = 8 * 1024 * 1024
        if job.pending.asset.size > threshold,
           let total = await probeRangeSupport(job: job),
           total > threshold {
            if startChunked(job: job, totalBytes: total) {
                return
            }
        }
        startSingle(job: job)
    }

    /// 发 1 字节 Range 请求探测：返回 206 且能解析总大小才算支持分段。
    /// 走 delegate 在收到响应头时立即取消，避免服务器忽略 Range 时
    /// 把整个文件当探测响应下载下来。
    private func probeRangeSupport(job: Job) async -> Int64? {
        var request = makeRequest(url: job.pending.effectiveURL)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 20
        return await withCheckedContinuation { continuation in
            let task = session.dataTask(with: request)
            lock.lock()
            probeContinuations[task.taskIdentifier] = continuation
            job.tasks = [task]
            lock.unlock()
            task.resume()
        }
    }

    /// 探测任务结束/响应到达时恢复 continuation（只恢复一次）。
    nonisolated fileprivate func finishProbe(taskID: Int, total: Int64?) {
        lock.lock()
        let continuation = probeContinuations.removeValue(forKey: taskID)
        lock.unlock()
        continuation?.resume(returning: total)
    }

    nonisolated private func makeRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Getipa/1.0.2 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    /// 动态分块多连接下载（参照 Gopeed 的分块调度思路）：
    /// 文件切成许多小块，多个 worker 从块队列动态领取，谁先下完谁领
    /// 下一块，慢连接只拖住一小块，天然负载均衡。
    /// 返回 false 表示本地准备失败，调用方回退单连接。
    private func startChunked(job: Job, totalBytes: Int64) -> Bool {
        // 块大小：≤64MB 用 1MB，更大用 2MB；块数上限 512，超限则放大块。
        var chunkSize: Int64 = totalBytes <= 64 * 1024 * 1024
            ? 1024 * 1024 : 2 * 1024 * 1024
        var chunkCount = Int((totalBytes + chunkSize - 1) / chunkSize)
        if chunkCount > 512 {
            chunkSize = (totalBytes + 511) / 512
            chunkCount = Int((totalBytes + chunkSize - 1) / chunkSize)
        }
        // worker 数：按文件大小 4~8，不超过块数（也受每主机 8 连接上限约束）。
        let workersBySize = totalBytes <= 16 * 1024 * 1024 ? 4
            : (totalBytes <= 64 * 1024 * 1024 ? 6 : 8)
        let workerCount = min(workersBySize, chunkCount)

        let assembled = FileManager.default.temporaryDirectory
            .appendingPathComponent("getipa-chunks-\(UUID().uuidString).ipa")
        guard FileManager.default.createFile(atPath: assembled.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: assembled) else {
            return false
        }
        do {
            try handle.truncate(atOffset: UInt64(totalBytes))
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: assembled)
            return false
        }

        lock.lock()
        if job.cancelledByUser || job.finished {
            lock.unlock()
            try? FileManager.default.removeItem(at: assembled)
            return true
        }
        job.totalBytes = totalBytes
        job.assembledURL = assembled
        job.chunkSize = chunkSize
        job.chunkCount = chunkCount
        job.workerCount = workerCount
        job.nextChunkIndex = 0
        job.retryReadyAt = [:]
        job.chunkReceived = Array(repeating: 0, count: chunkCount)
        job.chunkReceivedTotal = 0
        job.chunkDone = Array(repeating: false, count: chunkCount)
        job.chunkAttempts = Array(repeating: 0, count: chunkCount)
        job.chunkResponseFailed = []
        job.completedChunks = 0
        job.activeChunkTasks = 0
        job.tasks = []
        lock.unlock()
        launchWorkers(job: job)
        return true
    }

    /// 补满 worker：只要有空闲 worker 且队列里有可领取的块就启动新任务。
    /// delegate 串行队列与主线程都可调用，状态经 lock 保护。
    nonisolated fileprivate func launchWorkers(job: Job) {
        lock.lock()
        defer { lock.unlock() }
        guard !job.cancelledByUser, !job.finished, job.chunkCount > 0 else { return }
        while job.activeChunkTasks < job.workerCount {
            guard let chunk = claimNextChunk(job: job) else { return }
            let range = job.chunkRange(chunk)
            var request = makeRequest(url: job.pending.effectiveURL)
            request.setValue("bytes=\(range.start)-\(range.end)",
                             forHTTPHeaderField: "Range")
            let task = session.dataTask(with: request)
            jobByTaskID[task.taskIdentifier] = (job, chunk, job.generation)
            job.tasks.append(task)
            job.activeChunkTasks += 1
            task.resume()
        }
    }

    /// 领取下一块：到期的重试块优先，其次队列中的新块。调用前需持有 lock。
    nonisolated private func claimNextChunk(job: Job) -> Int? {
        let now = Date()
        if let ready = job.retryReadyAt
            .filter({ $0.value <= now })
            .min(by: { $0.key < $1.key })?.key {
            job.retryReadyAt.removeValue(forKey: ready)
            return ready
        }
        guard job.nextChunkIndex < job.chunkCount else { return nil }
        let chunk = job.nextChunkIndex
        job.nextChunkIndex += 1
        return chunk
    }

    /// 单块失败：有限次重试（间隔递增），重试期间 worker 先去领新块；
    /// 重试仍失败则整单回退单连接（只回退一次）。
    nonisolated fileprivate func handleChunkFailure(job: Job, chunk: Int) {
        lock.lock()
        guard !job.cancelledByUser, !job.finished,
              chunk >= 0, chunk < job.chunkCount, !job.chunkDone[chunk] else {
            lock.unlock()
            return
        }
        job.chunkAttempts[chunk] += 1
        let attempts = job.chunkAttempts[chunk]
        // 本块已收字节作废，重下时覆盖写同一偏移，进度不重复计。
        job.chunkReceivedTotal -= job.chunkReceived[chunk]
        job.chunkReceived[chunk] = 0
        if let handle = job.chunkHandles.removeValue(forKey: chunk) {
            try? handle.close()
        }
        let generation = job.generation
        if attempts <= 3 {
            let delay = [0.5, 1.0, 2.0][attempts - 1]
            job.retryReadyAt[chunk] = Date().addingTimeInterval(delay)
            lock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                // generation 变化（取消/回退）后旧定时器自动失效。
                self.lock.lock()
                let valid = job.generation == generation
                    && !job.cancelledByUser && !job.finished
                self.lock.unlock()
                if valid { self.launchWorkers(job: job) }
            }
            // 空出的 worker 立刻领新块，不等重试。
            launchWorkers(job: job)
        } else {
            lock.unlock()
            fallbackToSingle(job: job)
        }
    }

    private func startSingle(job: Job) {
        lock.lock()
        if job.cancelledByUser || job.finished {
            lock.unlock()
            return
        }
        job.chunkCount = 0
        job.chunkReceived = []
        job.chunkReceivedTotal = 0
        job.chunkDone = []
        job.retryReadyAt = [:]
        job.activeChunkTasks = 0
        job.singleReceived = 0
        let generation = job.generation
        let task = session.downloadTask(with: makeRequest(url: job.pending.effectiveURL))
        jobByTaskID[task.taskIdentifier] = (job, -1, generation)
        job.tasks = [task]
        lock.unlock()
        task.resume()
    }

    /// 分块重试耗尽后整单回退单连接（只回退一次；用户取消不回退）。
    nonisolated fileprivate func fallbackToSingle(job: Job) {
        lock.lock()
        guard !job.cancelledByUser, !job.finished, !job.didFallbackToSingle else {
            lock.unlock()
            return
        }
        job.didFallbackToSingle = true
        job.generation += 1
        let staleTasks = job.tasks
        job.tasks = []
        // 清理分块任务映射，后续旧回调按 generation 丢弃。
        jobByTaskID = jobByTaskID.filter { $0.value.job !== job }
        cleanupAssembled(job: job)
        lock.unlock()
        staleTasks.forEach { $0.cancel() }
        Task { @MainActor in
            DownloadManager.shared.startSingle(job: job)
        }
    }

    /// 调用前需持有 lock。
    nonisolated private func cleanupAssembled(job: Job) {
        for (_, handle) in job.chunkHandles {
            try? handle.close()
        }
        job.chunkHandles = [:]
        if let assembled = job.assembledURL {
            try? FileManager.default.removeItem(at: assembled)
            job.assembledURL = nil
        }
    }

    // MARK: - 进度发布（节流 + 速度）

    /// delegate 线程调用：先节流判断，通过才切主线程更新 @Published。
    nonisolated fileprivate func reportProgress(job: Job) {
        lock.lock()
        let received = job.receivedBytes
        let total = job.totalBytes
        let fraction = total > 0 ? min(max(Double(received) / Double(total), 0), 1) : 0
        let now = Date()
        let elapsed = now.timeIntervalSince(job.lastPublishDate)
        let fractionDelta = abs(fraction - job.lastPublishedFraction)
        guard elapsed >= 0.25 || fractionDelta >= 0.01 || fraction >= 1 else {
            lock.unlock()
            return
        }
        // 速度：两次发布间的字节差 / 时间差，指数平滑。
        let speedElapsed = now.timeIntervalSince(job.lastSpeedDate)
        if speedElapsed > 0.05 {
            let instant = Double(max(0, received - job.lastSpeedBytes)) / speedElapsed
            job.speedBytesPerSecond = job.speedBytesPerSecond == 0
                ? instant
                : job.speedBytesPerSecond * 0.7 + instant * 0.3
            job.lastSpeedDate = now
            job.lastSpeedBytes = received
        }
        job.lastPublishDate = now
        job.lastPublishedFraction = fraction
        let progress = Progress(
            assetName: job.pending.asset.name,
            fraction: fraction,
            receivedBytes: received,
            totalBytes: total,
            speedBytesPerSecond: job.speedBytesPerSecond
        )
        let url = job.pending.originalURL
        lock.unlock()
        Task { @MainActor in
            // 任务已结束/取消后不再回写进度。
            guard DownloadManager.shared.jobsByURL[url] === job else { return }
            DownloadManager.shared.progressByURL[url] = progress
        }
    }

    private func publishProgress(job: Job, force: Bool) {
        progressByURL[job.pending.originalURL] = Progress(
            assetName: job.pending.asset.name,
            fraction: 0,
            receivedBytes: 0,
            totalBytes: job.totalBytes,
            speedBytesPerSecond: 0
        )
    }

    // MARK: - 完成处理（主线程）

    fileprivate func handleFinished(job: Job, tempURL: URL) {
        lock.lock()
        if job.finished || job.cancelledByUser {
            lock.unlock()
            try? FileManager.default.removeItem(at: tempURL)
            return
        }
        job.finished = true
        lock.unlock()

        let pending = job.pending
        jobsByURL.removeValue(forKey: pending.originalURL)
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

    fileprivate func handleFailed(job: Job, error: Error) {
        lock.lock()
        if job.finished || job.cancelledByUser {
            lock.unlock()
            return
        }
        job.finished = true
        cleanupAssembled(job: job)
        lock.unlock()
        jobsByURL.removeValue(forKey: job.pending.originalURL)
        progressByURL.removeValue(forKey: job.pending.originalURL)
        if (error as NSError).code != NSURLErrorCancelled {
            errorMessage = "下载失败：\(error.localizedDescription)"
        }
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

// MARK: - URLSessionDelegate
// delegate 回调在串行后台队列。分块数据直接写临时文件对应偏移；
// 单连接下载文件必须在回调返回前移走。进度经节流后才切主线程。

extension DownloadManager: URLSessionDataDelegate, URLSessionDownloadDelegate {

    nonisolated private func lookup(_ task: URLSessionTask) -> (job: Job, chunk: Int, generation: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = jobByTaskID[task.taskIdentifier],
              entry.generation == entry.job.generation,
              !entry.job.cancelledByUser, !entry.job.finished else {
            return nil
        }
        return entry
    }

    // 分块响应校验：必须是 206 且 Content-Range 起点对得上，否则本块重试。
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive response: URLResponse,
                                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // Range 探测任务：只看响应头，立即取消，不下载正文。
        lock.lock()
        let isProbe = probeContinuations[dataTask.taskIdentifier] != nil
        lock.unlock()
        if isProbe {
            let http = response as? HTTPURLResponse
            var total: Int64?
            if http?.statusCode == 206,
               let contentRange = http?.value(forHTTPHeaderField: "Content-Range"),
               let totalPart = contentRange.split(separator: "/").last,
               let parsed = Int64(totalPart.trimmingCharacters(in: .whitespaces)),
               parsed > 0 {
                total = parsed
            }
            finishProbe(taskID: dataTask.taskIdentifier, total: total)
            completionHandler(.cancel)
            return
        }
        guard let entry = lookup(dataTask), entry.chunk >= 0 else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? -1
        // Content-Range 形如 "bytes 1048576-2097151/12345678"，起点必须与本块一致，
        // 防止镜像返回错位数据写坏文件（最终还有 SHA256 兜底）。
        var rangeOK = true
        if let contentRange = http?.value(forHTTPHeaderField: "Content-Range"),
           let bytesPart = contentRange.split(separator: " ").last,
           let startPart = bytesPart.split(separator: "-").first,
           let parsedStart = Int64(startPart) {
            lock.lock()
            rangeOK = parsedStart == entry.job.chunkRange(entry.chunk).start
            lock.unlock()
        }
        if status == 206 && rangeOK {
            completionHandler(.allow)
        } else {
            lock.lock()
            entry.job.chunkResponseFailed.insert(entry.chunk)
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    // 分块数据写入对应偏移。delegate 为串行队列且写入持 lock，
    // 多 worker 的 seek+write 不会竞态。
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive data: Data) {
        guard let entry = lookup(dataTask), entry.chunk >= 0 else { return }
        let job = entry.job
        lock.lock()
        guard let assembled = job.assembledURL,
              entry.chunk < job.chunkCount else {
            lock.unlock()
            return
        }
        // 服务器多发超过块长的数据会写坏相邻块，取消本块走重试。
        guard job.chunkReceived[entry.chunk] + Int64(data.count)
                <= job.chunkRange(entry.chunk).length else {
            job.chunkResponseFailed.insert(entry.chunk)
            lock.unlock()
            dataTask.cancel()
            return
        }
        let offset = job.chunkRange(entry.chunk).start + job.chunkReceived[entry.chunk]
        do {
            let handle: FileHandle
            if let existing = job.chunkHandles[entry.chunk] {
                handle = existing
            } else {
                handle = try FileHandle(forWritingTo: assembled)
                job.chunkHandles[entry.chunk] = handle
            }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            job.chunkReceived[entry.chunk] += Int64(data.count)
            job.chunkReceivedTotal += Int64(data.count)
        } catch {
            // 本地写失败（多半磁盘问题），重试无意义，整单回退单连接。
            lock.unlock()
            fallbackToSingle(job: job)
            return
        }
        lock.unlock()
        reportProgress(job: job)
    }

    // 单连接下载完成：先移走临时文件，再切主线程校验登记。
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let entry = lookup(downloadTask) else { return }
        let job = entry.job
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            Task { @MainActor in
                DownloadManager.shared.handleFailed(
                    job: job,
                    error: NSError(domain: "GetipaDownload", code: status,
                                   userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(status)"]))
            }
            return
        }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("getipa-\(UUID().uuidString).ipa")
        do {
            try FileManager.default.moveItem(at: location, to: staging)
        } catch {
            Task { @MainActor in
                DownloadManager.shared.handleFailed(job: job, error: error)
            }
            return
        }
        Task { @MainActor in
            DownloadManager.shared.handleFinished(job: job, tempURL: staging)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        finishProbe(taskID: task.taskIdentifier, total: nil)
        guard let entry = lookup(task) else { return }
        let job = entry.job

        if entry.chunk >= 0 {
            // 分块任务结束：先释放 worker 名额并摘除映射。
            lock.lock()
            jobByTaskID.removeValue(forKey: task.taskIdentifier)
            job.tasks.removeAll { $0.taskIdentifier == task.taskIdentifier }
            job.activeChunkTasks = max(0, job.activeChunkTasks - 1)
            let responseFailed = job.chunkResponseFailed.remove(entry.chunk) != nil
            let chunkComplete = entry.chunk < job.chunkCount
                && job.chunkReceived[entry.chunk] == job.chunkRange(entry.chunk).length
            lock.unlock()

            if responseFailed || error != nil || !chunkComplete {
                // 用户取消已在 lookup 处过滤（generation/取消标记），
                // 走到这里的 cancelled 是响应校验主动取消，按本块失败重试；
                // 其余错误与短读同样重试，重试耗尽才整单回退。
                handleChunkFailure(job: job, chunk: entry.chunk)
                return
            }
            lock.lock()
            job.chunkDone[entry.chunk] = true
            job.completedChunks += 1
            if let handle = job.chunkHandles.removeValue(forKey: entry.chunk) {
                try? handle.close()
            }
            let allDone = job.completedChunks >= job.chunkCount
            let assembled = job.assembledURL
            if allDone {
                job.assembledURL = nil
            }
            lock.unlock()
            if allDone, let assembled {
                Task { @MainActor in
                    DownloadManager.shared.handleFinished(job: job, tempURL: assembled)
                }
            } else {
                // 空出的 worker 立刻领取下一块。
                launchWorkers(job: job)
            }
            return
        }

        // 单连接任务结束（成功时已在 didFinishDownloadingTo 处理）
        if let error {
            Task { @MainActor in
                DownloadManager.shared.handleFailed(job: job, error: error)
            }
        }
    }

    // 单连接进度（节流后发布）。
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let entry = lookup(downloadTask) else { return }
        let job = entry.job
        lock.lock()
        job.singleReceived = totalBytesWritten
        if totalBytesExpectedToWrite > 0 {
            job.totalBytes = totalBytesExpectedToWrite
        }
        lock.unlock()
        reportProgress(job: job)
    }
}
