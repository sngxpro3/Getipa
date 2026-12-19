import SwiftUI
import UIKit

// MARK: - 桌宠（v1.3.7 修复命中层）
// 素材不内置 IPA：远程清单 pets.json + preview 免下载预览，
// 选择才下载素材包解压到 Application Support/pets/<id>/。
// 新增形象只加清单条目，不用发 App 新版。

struct PetManifestEntry: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var persona: String?
    var description: String?
    var version: String
    var size: Int64?
    var preview: String
    var download: String
    var credit: String?

    var previewURL: String { PetManager.baseURL + preview }
    var downloadURL: String { PetManager.baseURL + download }
}

private struct PetManifest: Decodable {
    var version: Int?
    var pets: [PetManifestEntry]
}

private struct PetPackMeta: Decodable {
    struct Action: Decodable {
        var frames: Int
        var fps: Double
    }
    var id: String
    var name: String?
    var version: String?
    var actions: [String: Action]
    var tempo: Double?
}

@MainActor
final class PetManager: ObservableObject {
    static let shared = PetManager()
    nonisolated static let baseURL =
        "https://raw.githubusercontent.com/sngxpro3/Getipa/main/pets/"
    nonisolated static let defaultPetID = "pink-dragon"

    /// 人设 tempo（归档定版，pet.json 未带时按 id 兜底）。
    private nonisolated static let tempos: [String: Double] = [
        "pink-dragon": 1.0, "red-dragon": 1.5, "green-dragon": 0.7,
        "purple-dragon": 0.55, "whale-chan": 0.9,
    ]

    @Published private(set) var manifest: [PetManifestEntry] = []
    @Published private(set) var manifestError: String?
    @Published private(set) var installedVersions: [String: String] = [:]
    @Published private(set) var downloadingID: String?
    @Published private(set) var downloadError: String?
    /// 当前形象当前动作帧（只预解码当前动作，≤16 帧）。
    @Published private(set) var frames: [UIImage] = []
    @Published private(set) var currentAction = "idle"
    @Published private(set) var currentFPS: Double = 6
    @Published var bubbleText: String?

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: "petEnabled") }
    }
    @Published var selectedID: String {
        didSet { UserDefaults.standard.set(selectedID, forKey: "petSelectedID") }
    }
    private var bubbleShown: Bool {
        get { UserDefaults.standard.bool(forKey: "petBubbleShown") }
        set { UserDefaults.standard.set(newValue, forKey: "petBubbleShown") }
    }
    private var userDisabled: Bool {
        get { UserDefaults.standard.bool(forKey: "petUserDisabled") }
        set { UserDefaults.standard.set(newValue, forKey: "petUserDisabled") }
    }

    private var meta: PetPackMeta?
    private var retryTask: Task<Void, Never>?
    private var started = false

    private init() {
        isEnabled = UserDefaults.standard.object(forKey: "petEnabled") as? Bool ?? true
        selectedID = UserDefaults.standard.string(forKey: "petSelectedID")
            ?? Self.defaultPetID
        refreshInstalled()
    }

    var selectedEntry: PetManifestEntry? {
        manifest.first { $0.id == selectedID }
    }

    var selectedName: String {
        selectedEntry?.name ?? meta?.name ?? "桃桃"
    }

    var isSelectedInstalled: Bool {
        installedVersions[selectedID] != nil
    }

    nonisolated static var petsDirectory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("pets", isDirectory: true)
    }

    nonisolated static func directory(for id: String) -> URL {
        petsDirectory.appendingPathComponent(id, isDirectory: true)
    }

    func installedSize(_ id: String) -> Int64 {
        let dir = Self.directory(for: id)
        guard let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// 首启：默认开启桃桃并自动下载（失败静默退避重试）；
    /// 用户关闭过则永不自动开启。
    func startIfNeeded() {
        guard !started else { return }
        started = true
        if userDisabled { isEnabled = false }
        Task {
            await loadManifest()
            guard isEnabled else { return }
            if isSelectedInstalled {
                loadMetaAndFrames(action: "idle")
                showBubbleIfNeeded()
            } else if let entry = selectedEntry
                        ?? manifest.first(where: { $0.id == Self.defaultPetID }) {
                await download(entry, silent: true)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        userDisabled = !enabled
        if enabled {
            Task {
                await loadManifest()
                if isSelectedInstalled {
                    loadMetaAndFrames(action: "idle")
                } else if let entry = selectedEntry {
                    await download(entry, silent: false)
                }
            }
        }
    }

    func loadManifest() async {
        do {
            let data = try await DisplayMirror.data(
                from: Self.baseURL + "pets.json", timeout: 15, cacheBust: true)
            manifest = try JSONDecoder().decode(PetManifest.self, from: data).pets
            manifestError = nil
        } catch {
            if manifest.isEmpty {
                manifestError = "桌宠清单加载失败，下拉重试。"
            }
        }
        refreshInstalled()
    }

    func refreshInstalled() {
        var result: [String: String] = [:]
        let fm = FileManager.default
        let ids = (try? fm.contentsOfDirectory(
            atPath: Self.petsDirectory.path)) ?? []
        for id in ids {
            let metaURL = Self.directory(for: id)
                .appendingPathComponent("pet.json")
            if let data = try? Data(contentsOf: metaURL),
               let decoded = try? JSONDecoder().decode(
                   PetPackMeta.self, from: data) {
                result[id] = decoded.version ?? "1.0.0"
            }
        }
        installedVersions = result
    }

    /// 选择形象：已下载直接切换；未下载先下载再切换。
    func select(_ entry: PetManifestEntry) async {
        selectedID = entry.id
        if installedVersions[entry.id] != nil {
            loadMetaAndFrames(action: "idle")
        } else {
            await download(entry, silent: false)
        }
    }

    func download(_ entry: PetManifestEntry, silent: Bool) async {
        guard downloadingID == nil else { return }
        downloadingID = entry.id
        downloadError = nil
        defer { downloadingID = nil }
        do {
            // 素材包走展示镜像候选（镜像优先、直连兜底），不占下载模块。
            var zipData: Data?
            var lastError: Error = URLError(.badServerResponse)
            for candidate in DisplayMirror.candidates(for: entry.downloadURL) {
                guard let url = URL(string: candidate) else { continue }
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                request.cachePolicy = .reloadIgnoringLocalCacheData
                do {
                    let (data, response) = try await URLSession.shared
                        .data(for: request)
                    if let http = response as? HTTPURLResponse,
                       http.statusCode == 200, data.count > 10_000 {
                        zipData = data
                        break
                    }
                    lastError = URLError(.badServerResponse)
                } catch {
                    lastError = error
                }
            }
            guard let zipData else { throw lastError }
            try await Self.install(zipData: zipData, id: entry.id)
            refreshInstalled()
            if selectedID == entry.id {
                loadMetaAndFrames(action: "idle")
                showBubbleIfNeeded()
            }
        } catch {
            if silent {
                scheduleSilentRetry(entry)
            } else {
                downloadError = "「\(entry.name)」下载失败，请检查网络后重试。"
            }
        }
    }

    /// 默认形象首启下载失败：1/5/15 分钟静默退避，不弹窗。
    private func scheduleSilentRetry(_ entry: PetManifestEntry) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            for minutes in [1.0, 5.0, 15.0] {
                try? await Task.sleep(
                    nanoseconds: UInt64(minutes * 60 * 1_000_000_000))
                guard let self, !Task.isCancelled, self.isEnabled,
                      !self.isSelectedInstalled else { return }
                await self.download(entry, silent: false)
                if self.isSelectedInstalled { return }
            }
        }
    }

    /// 解压素材包（复用 IPA 的 ZipEntryReader），防路径穿越。
    private nonisolated static func install(zipData: Data, id: String) async throws {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let tmpZip = fm.temporaryDirectory
                .appendingPathComponent("pet-\(id)-\(UUID().uuidString).zip")
            try zipData.write(to: tmpZip, options: [.atomic])
            defer { try? fm.removeItem(at: tmpZip) }
            guard let reader = ZipEntryReader(fileURL: tmpZip),
                  let entries = reader.entries(), !entries.isEmpty else {
                throw URLError(.cannotDecodeContentData)
            }
            let dest = directory(for: id)
            let staging = petsDirectory.appendingPathComponent(
                ".\(id)-staging", isDirectory: true)
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for entry in entries where !entry.name.hasSuffix("/") {
                // 只接受 pet.json / preview.png / frames/<动作>/<帧>.png
                let parts = entry.name.split(separator: "/").map(String.init)
                let valid = entry.name == "pet.json"
                    || entry.name == "preview.png"
                    || (parts.count == 3 && parts[0] == "frames"
                        && parts[2].hasSuffix(".png"))
                guard valid, !entry.name.contains("..") else { continue }
                guard let data = reader.data(
                    for: entry, maxUncompressedBytes: 4 * 1024 * 1024) else {
                    throw URLError(.cannotDecodeContentData)
                }
                let target = staging.appendingPathComponent(entry.name)
                try fm.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try data.write(to: target, options: [.atomic])
            }
            guard fm.fileExists(atPath: staging
                .appendingPathComponent("pet.json").path) else {
                throw URLError(.cannotDecodeContentData)
            }
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: staging, to: dest)
        }.value
    }

    func deleteInstalled(_ entry: PetManifestEntry) {
        try? FileManager.default.removeItem(
            at: Self.directory(for: entry.id))
        refreshInstalled()
        if selectedID == entry.id {
            frames = []
            meta = nil
        }
    }

    func hasUpdate(_ entry: PetManifestEntry) -> Bool {
        guard let installed = installedVersions[entry.id] else { return false }
        return installed != entry.version
    }

    private func showBubbleIfNeeded() {
        guard !bubbleShown, isEnabled, isSelectedInstalled else { return }
        bubbleShown = true
        bubbleText = "我是桃桃～不喜欢可以在设置里换形象或关闭我哦"
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if bubbleText != nil { bubbleText = nil }
        }
    }

    /// 切换动作并预解码该动作帧；动作不存在回退 idle。
    func setAction(_ action: String) {
        guard action != currentAction || frames.isEmpty else { return }
        loadMetaAndFrames(action: action)
    }

    private func loadMetaAndFrames(action: String) {
        let dir = Self.directory(for: selectedID)
        if meta?.id != selectedID {
            let metaURL = dir.appendingPathComponent("pet.json")
            meta = (try? Data(contentsOf: metaURL)).flatMap {
                try? JSONDecoder().decode(PetPackMeta.self, from: $0)
            }
        }
        guard let meta else {
            frames = []
            return
        }
        let resolved = meta.actions[action] != nil ? action : "idle"
        guard let spec = meta.actions[resolved] else { return }
        currentAction = resolved
        let tempo = meta.tempo ?? Self.tempos[selectedID] ?? 1.0
        currentFPS = max(1, spec.fps * tempo)
        var loaded: [UIImage] = []
        for index in 0..<spec.frames {
            let name = String(format: "%03d.png", index)
            let url = dir.appendingPathComponent("frames/\(resolved)/\(name)")
            if let image = UIImage(contentsOfFile: url.path) {
                loaded.append(image)
            }
        }
        frames = loaded
    }
}

// MARK: - 悬浮层

struct PetOverlayView: View {
    @ObservedObject private var pet = PetManager.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("petPosX") private var posX: Double = 0.86
    @AppStorage("petPosY") private var posY: Double = 0.72
    @AppStorage("petDockEdge") private var dockEdge: Int = 0 // 0 无 1 左 2 右

    @State private var frameIndex = 0
    @State private var dragOffset: CGSize = .zero
    @State private var isDragging = false
    @State private var tapUntil: Date = .distantPast
    @State private var doneUntil: Date = .distantPast
    @State private var lastInteraction = Date()
    @State private var lastPeek = Date()
    @State private var peeking = false
    @State private var keyboardHeight: CGFloat = 0
    @State private var previousFrame: UIImage?
    @State private var fadeOpacity: Double = 1

    private var isWide: Bool {
        AdaptiveLayout.isWide(horizontal: horizontalSizeClass,
                              vertical: verticalSizeClass)
    }
    private var petSize: CGFloat { isWide ? 264 : 208 } // v1.3.7 放大一倍
    /// 容器尺寸只读窗口 bounds（不创建全屏图层）；旋转/折叠时随窗口变化。
    private var containerSize: CGSize {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .keyWindow?.bounds.size ?? UIScreen.main.bounds.size
    }

    var body: some View {
        // v1.3.7 根因修复：禁止全屏 GeometryReader/.position 容器——
        // .position 会把宠物视图的布局 frame 撑满全屏，contentShape
        // 随之全屏拦截所有点击。改为宠物视图自身只有 petSize 大小，
        // 用 offset 定位（不扩大布局 frame），命中区严格等于宠物图矩形，
        // 层外点击自然穿透到下层 UI。容器尺寸只读窗口 bounds，不占图层。
        ZStack {
            if pet.isEnabled, !pet.frames.isEmpty {
                petBody(in: containerSize)
            }
        }
        .frame(width: petSize, height: petSize)
        .allowsHitTesting(pet.isEnabled && !pet.frames.isEmpty)
        .task { pet.startIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { note in
            if let frame = note.userInfo?[
                UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                keyboardHeight = frame.height
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardHeight = 0
        }
        .onChange(of: downloads.lastCompletedMessage) { message in
            if message != nil {
                doneUntil = Date().addingTimeInterval(2.4)
            }
        }
    }

    @ViewBuilder
    private func petBody(in size: CGSize) -> some View {
        let center = centerPoint(in: size)
        ZStack {
            if let previousFrame, fadeOpacity < 1 {
                Image(uiImage: previousFrame)
                    .resizable().scaledToFit()
                    .frame(width: petSize, height: petSize)
                    .opacity(1 - fadeOpacity)
            }
            if let image = currentImage {
                Image(uiImage: image)
                    .resizable().scaledToFit()
                    .frame(width: petSize, height: petSize)
                    .opacity(fadeOpacity)
            }
            if let bubble = pet.bubbleText {
                Text(bubble)
                    .font(.caption)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color(.systemBackground).opacity(0.95),
                                in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                    .frame(width: 220)
                    .offset(y: -petSize * 0.72)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: petSize, height: petSize)
        .scaleEffect(isDragging ? 1.05 : 1)
        .rotationEffect(.degrees(isDragging
                                 ? Double(dragOffset.width) * 0.04 : 0))
        .opacity(dockEdge != 0 && !peeking && !isDragging ? 0.85 : 1)
        .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
        // offset 相对父 ZStack 中心定位，布局 frame 仍只有 petSize。
        .offset(x: center.x - size.width / 2,
                y: center.y - size.height / 2)
        .contentShape(Rectangle())
        .gesture(dragGesture(in: size))
        .onTapGesture { handleTap() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("桌宠\(pet.selectedName)，双击打开桌宠设置")
        .accessibilityAddTraits(.isButton)
        .task(id: pet.currentAction + pet.selectedID) { await animate() }
        .task { await stateLoop() }
    }

    private var currentImage: UIImage? {
        guard !pet.frames.isEmpty else { return nil }
        return pet.frames[frameIndex % pet.frames.count]
    }

    private func centerPoint(in size: CGSize) -> CGPoint {
        let half = petSize / 2
        var x = CGFloat(posX) * size.width + dragOffset.width
        var y = CGFloat(posY) * size.height + dragOffset.height
        // 吸边只留 40% 可见；探头时滑回全显。
        if dockEdge != 0, !isDragging, !peeking, !reduceMotion {
            x = dockEdge == 1 ? -half + petSize * 0.4
                              : size.width + half - petSize * 0.4
        }
        // 钳位：旋转/折叠/分屏不越界；避底部 TabBar 中央与键盘。
        let minY = half + 8
        let maxY = size.height - half - (isWide ? 16 : 64) - keyboardHeight
        y = min(max(y, minY), max(minY, maxY))
        if dockEdge == 0 || isDragging || peeking {
            let minX = isWide ? half + 280 : half + 4 // regular 避侧栏
            x = min(max(x, min(minX, size.width - half)), size.width - half - 4)
        }
        return CGPoint(x: x, y: y)
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                isDragging = true
                dockEdge = 0
                dragOffset = value.translation
                lastInteraction = Date()
            }
            .onEnded { value in
                let endX = CGFloat(posX) * size.width + value.translation.width
                let endY = CGFloat(posY) * size.height + value.translation.height
                posX = Double(min(max(endX / size.width, 0.05), 0.95))
                posY = Double(min(max(endY / size.height, 0.08), 0.92))
                dragOffset = .zero
                isDragging = false
                lastInteraction = Date()
                // 松手吸边：靠左右边缘 18% 内吸附。
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    if posX < 0.18 {
                        dockEdge = 1
                    } else if posX > 0.82 {
                        dockEdge = 2
                    } else {
                        dockEdge = 0
                    }
                }
                lastPeek = Date()
            }
    }

    private func handleTap() {
        lastInteraction = Date()
        if pet.bubbleText != nil {
            pet.bubbleText = nil
            return
        }
        if dockEdge != 0, !peeking {
            // 点探头先恢复全显，再点才触发动作/跳转，防误触。
            peeking = true
            lastPeek = Date()
            return
        }
        if !library.updatesAvailable.isEmpty {
            settings.selectedTab = 3
            return
        }
        tapUntil = Date().addingTimeInterval(1.0)
    }

    /// 帧动画：按动作 fps 推进；后台停、减弱动态效果静态。
    private func animate() async {
        frameIndex = 0
        guard !reduceMotion else { return }
        while !Task.isCancelled {
            let interval = 1.0 / max(1, pet.currentFPS)
            try? await Task.sleep(
                nanoseconds: UInt64(interval * 1_000_000_000))
            guard scenePhase == .active else { continue }
            if !pet.frames.isEmpty {
                frameIndex = (frameIndex + 1) % pet.frames.count
            }
        }
    }

    /// 状态优先级：drag > done > downloading > update > tap > sleep > idle；
    /// 吸边每 8 秒探头一次。
    private func stateLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard pet.isEnabled, scenePhase == .active else { continue }
            let now = Date()
            if dockEdge != 0, !isDragging, !reduceMotion {
                if peeking, now.timeIntervalSince(lastPeek) > 2.4 {
                    peeking = false
                    lastPeek = now
                } else if !peeking, now.timeIntervalSince(lastPeek) > 8 {
                    peeking = true
                    lastPeek = now
                }
            }
            let action: String
            if isDragging {
                action = "drag"
            } else if now < doneUntil {
                action = "done"
            } else if !downloads.progressByURL.isEmpty {
                action = "downloading"
            } else if !library.updatesAvailable.isEmpty {
                action = "update"
            } else if now < tapUntil {
                action = "tap"
            } else if dockEdge != 0, peeking {
                action = "dock"
            } else if now.timeIntervalSince(lastInteraction) > 180 {
                action = "sleep"
            } else {
                action = "idle"
            }
            if action != pet.currentAction {
                previousFrame = currentImage
                fadeOpacity = 0
                pet.setAction(action)
                frameIndex = 0
                withAnimation(.easeInOut(duration: 0.12)) {
                    fadeOpacity = 1
                }
            }
        }
    }
}

// MARK: - 设置页

struct PetSettingsView: View {
    @ObservedObject private var pet = PetManager.shared
    @State private var isLoading = false

    var body: some View {
        List {
            Section {
                Toggle("开启桌宠", isOn: Binding(
                    get: { pet.isEnabled },
                    set: { pet.setEnabled($0) }))
                Text("桌宠在 App 内悬浮陪伴：可拖拽、吸边探头；有更新会举牌提醒（点按跳更新页），下载时忙碌、完成举对勾。素材按需下载，不占用 App 本体体积；关闭后不会自动开启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = pet.downloadError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            Section("选择形象（预览免下载，点选才下载素材包）") {
                if pet.manifest.isEmpty {
                    if let error = pet.manifestError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("重试") { Task { await reload() } }
                    } else {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在加载桌宠清单…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(pet.manifest) { entry in
                    petRow(entry)
                }
            }
        }
        .navigationTitle("桌宠")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        guard !isLoading else { return }
        isLoading = true
        await pet.loadManifest()
        isLoading = false
    }

    @ViewBuilder
    private func petRow(_ entry: PetManifestEntry) -> some View {
        let installed = pet.installedVersions[entry.id] != nil
        let isCurrent = pet.selectedID == entry.id && pet.isEnabled
        HStack(spacing: 12) {
            PetPreviewImage(urlString: entry.previewURL)
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.headline)
                    if isCurrent {
                        Badge(text: "使用中", color: .green)
                    } else if installed {
                        Badge(text: "已下载", color: .blue)
                    }
                    if pet.hasUpdate(entry) {
                        Badge(text: "素材可更新", color: .orange)
                    }
                }
                if let persona = entry.persona {
                    Text(persona).font(.caption).foregroundStyle(.secondary)
                }
                if let description = entry.description {
                    Text(description)
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(sizeText(entry))
                    .font(.caption2).foregroundStyle(.secondary)
                if let credit = entry.credit {
                    Text(credit).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            VStack(spacing: 8) {
                if pet.downloadingID == entry.id {
                    ProgressView().controlSize(.small)
                } else {
                    Button(isCurrent ? "使用中" : (installed ? "使用" : "下载使用")) {
                        pet.setEnabled(true)
                        Task { await pet.select(entry) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isCurrent)
                    if pet.hasUpdate(entry) {
                        Button("更新素材") {
                            Task { await pet.download(entry, silent: false) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if installed {
                        Button("删除", role: .destructive) {
                            if pet.selectedID == entry.id {
                                pet.setEnabled(false)
                            }
                            pet.deleteInstalled(entry)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func sizeText(_ entry: PetManifestEntry) -> String {
        var parts = ["素材包 \(Format.fileSize(entry.size ?? 0))",
                     "版本 \(entry.version)"]
        if pet.installedVersions[entry.id] != nil {
            parts.append("本地占用 \(Format.fileSize(pet.installedSize(entry.id)))")
        }
        return parts.joined(separator: " · ")
    }
}

/// 预览图：远程清单免下载获取，走展示加速镜像 + URLCache 缓存。
private struct PetPreviewImage: View {
    let urlString: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.secondary.opacity(0.12))
                    .overlay {
                        Image(systemName: "pawprint.fill")
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .task(id: urlString) {
            for candidate in DisplayMirror.candidates(for: urlString) {
                guard let url = URL(string: candidate) else { continue }
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                request.cachePolicy = .returnCacheDataElseLoad
                if let (data, response) = try? await URLSession.shared
                    .data(for: request),
                   let http = response as? HTTPURLResponse,
                   http.statusCode == 200,
                   let loaded = UIImage(data: data) {
                    image = loaded
                    return
                }
            }
        }
    }
}
