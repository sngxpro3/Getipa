import SwiftUI

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var library = LibraryStore.shared
    @State private var tokenInput = ""
    @State private var showClearConfirm = false
    @State private var message: String?

    static var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(version) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("GitHub Token（可选）") {
                    if settings.hasToken {
                        Label("已设置 Token，API 额度为每小时 5000 次", systemImage: "checkmark.shield.fill")
                            .foregroundStyle(.green)
                        Button("删除 Token", role: .destructive) {
                            settings.deleteToken()
                            message = "Token 已删除。"
                        }
                    } else {
                        Text("未登录时 GitHub API 每小时只有 60 次，商店筛选和更新检查容易受限。填入你自己的 GitHub Token（只需公开仓库只读权限）可提高到每小时 5000 次。Token 只存在本机钥匙串，不会上传。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("粘贴 GitHub Token", text: $tokenInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("保存 Token") {
                            settings.saveToken(tokenInput)
                            tokenInput = ""
                            message = settings.hasToken ? "Token 已保存到钥匙串。" : "Token 为空，未保存。"
                        }
                        .disabled(tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                Section("下载镜像") {
                    Toggle("启用下载镜像", isOn: $settings.mirrorEnabled)
                    if settings.mirrorEnabled {
                        TextField("镜像前缀，如 https://gh-proxy.example.com/", text: $settings.mirrorPrefix)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Text("格式：镜像前缀 + 原始完整下载链接。开启后，本地下载和一键转入 LCSign 的链接都会套镜像。安全提示：镜像服务器能看到并可能篡改下载内容，请只使用你信任的镜像；Getipa 与 LCSign 都会用 SHA256 校验，校验不符时会警告或拒绝导入。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text("默认关闭。国内直连 GitHub 下载慢或失败时，可开启并填入你信任的镜像前缀。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("更新监控") {
                    Toggle("包含预发布版本", isOn: $settings.includePrerelease)
                    Text("开启后，商店筛选与更新检查会把 Pre-release 也算作最新版本；关闭时只认正式 Release。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await library.checkForUpdates() }
                    } label: {
                        if library.isCheckingUpdates {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("正在检查…")
                            }
                        } else {
                            Text("立即检查全部更新")
                        }
                    }
                    .disabled(library.isCheckingUpdates)
                    if let last = library.lastCheckMessage {
                        Text(last).font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section("存储") {
                    HStack {
                        Text("本地下载")
                        Spacer()
                        Text("\(library.downloads.count) 个文件 · \(Format.fileSize(library.totalDownloadSize))")
                            .foregroundStyle(.secondary)
                    }
                    Button("清空本地下载", role: .destructive) {
                        showClearConfirm = true
                    }
                    .disabled(library.downloads.isEmpty)
                }

                Section("使用说明") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("1. 商店分「热门精选」（按 GitHub 热度自动筛选带 IPA 的项目）与「少年歌行pro推荐」（人工推荐）两条链路。")
                        Text("2. 点进项目后，「一键转入 LCSign」会把下载直链交给 LCSign，由 LCSign 下载并导入为项目；签名与安装在 LCSign 中用你自己的证书完成。")
                        Text("3. 「下载到本地」把 IPA 保存在 Getipa 内并做 SHA256 校验，之后可在「已下载」通过分享面板转入 LCSign。")
                        Text("4. 下载、收藏或转入过的项目会自动监控更新，有新版发本地通知，也可在「更新」页一键转入新版。")
                        Text("5. 本 App 发布的是未签名 IPA，需用 LCSign 等工具以自己的开发者证书签名后安装。")
                    }
                    .font(.subheadline)
                }

                Section("关于") {
                    HStack {
                        Text("Getipa")
                        Spacer()
                        Text(Self.versionText).foregroundStyle(.secondary)
                    }
                    Text("轻量版 IPA 商店客户端：浏览 GitHub Release 中带 IPA 的开源项目，下载并一键转入 LCSign。灵感参考 Komi Store，感谢其商店化浏览与资产筛选的思路。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("与 GitHub、Komi Store、LCSign 无隶属关系。所有 IPA 均来自第三方开发者在 GitHub 的公开发布，下载与安装风险自担，请只安装你信任的项目。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    VStack(spacing: 4) {
                        Text("开发者：公众号少年歌行pro")
                            .font(.subheadline.weight(.semibold))
                        Text("Getipa \(Self.versionText) · Apache-2.0 开源")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("设置")
            .confirmationDialog("清空全部本地下载？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    library.clearAllDownloads()
                    message = "本地下载已清空，更新监控记录保留。"
                }
                Button("取消", role: .cancel) {}
            }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("知道了", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }
}
