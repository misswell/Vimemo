import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var purchases: PurchaseStore
    @AppStorage("appearance", store: AppAppearance.preferences) private var appearance = AppAppearance.system.rawValue
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("defaultFormat", store: AppAppearance.preferences) private var format = OutputFormat.livePhoto.rawValue
    @AppStorage("defaultGIFSize", store: AppAppearance.preferences) private var gifSize = GIFSize.standard.rawValue
    @AppStorage("defaultGIFFrameRate", store: AppAppearance.preferences) private var gifFPS = GIFFrameRate.twelve.rawValue
    @AppStorage("defaultVideoFrameRate", store: AppAppearance.preferences) private var videoFPS = VideoFrameRate.thirty.rawValue
    @AppStorage("defaultQuality", store: AppAppearance.preferences) private var quality = ExportQuality.high.rawValue
    @AppStorage("defaultPreserveDate") private var preserveDate = true
    @AppStorage("defaultPreserveLocation") private var preserveLocation = false
    @AppStorage("unlimitedDuration", store: AppAppearance.preferences) private var unlimitedDuration = false
    @State private var storageRevision = 0
    @State private var usage = "计算中…"
    @State private var storageDetail = ""
    @State private var showCacheResult = false
    @State private var showPurchase = false
    @State private var showRestoreResult = false
    @State private var diagnosticShare: DiagnosticShare?
    @State private var preparingDiagnostics = false
    @State private var diagnosticError: String?
    private struct DiagnosticShare: Identifiable { let id = UUID(); let url: URL }
    var body: some View {
        Form {
            Section("外观") {
                HStack(spacing: 8) {
                    ForEach(AppAppearance.allCases) { option in
                        Button { appearance = option.rawValue } label: {
                            Text(option.title).font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity).frame(minHeight: 44)
                                .foregroundStyle(appearance == option.rawValue ? StudioTheme.accent : StudioTheme.ink)
                                .background(appearance == option.rawValue ? StudioTheme.accent.opacity(0.1) : .clear, in: Capsule())
                                .contentShape(Capsule())
                        }.buttonStyle(.plain).accessibilityIdentifier("appearance-\(option.rawValue)")
                            .accessibilityValue(appearance == option.rawValue ? "已选择" : "未选择")
                    }
                }
                Text(colorScheme == .dark ? "当前深色" : "当前浅色").font(.caption)
                    .foregroundStyle(StudioTheme.secondary).accessibilityIdentifier("appearanceStatus")
            }
            Section {
                Toggle("不限制时长", isOn: Binding(get: { unlimitedDuration }, set: { enabled in
                    if enabled && !purchases.hasUnlimited { showPurchase = true }
                    else { unlimitedDuration = enabled }
                })).accessibilityIdentifier("unlimitedDuration")
                if !purchases.hasUnlimited {
                    Button("解锁不限制时长") { showPurchase = true }.accessibilityIdentifier("unlockUnlimited")
                }
                Button(purchases.busy ? "正在恢复…" : "恢复购买") {
                    Task { await purchases.restore(); showRestoreResult = true }
                }.disabled(purchases.busy).accessibilityIdentifier("settingsRestorePurchase")
            } header: {
                Text(purchases.hasUnlimited ? "片段时长 · 已解锁" : "片段时长 · 一次性购买")
            } footer: {
                Text("仅超过 3 秒的动态导出需要购买。3 秒内导出、静态照片和全部编辑功能免费。开启后可选择整段视频；关闭后超过 3 秒的片段缩短到 3 秒。系统实况播放与动态壁纸效果由 iOS 决定。")
            }
            Section("新视频的默认设置") {
                NavigationLink {
                    Form {
                        Section("新视频的输出格式") {
                            Picker("默认格式", selection: $format) {
                                ForEach(OutputFormat.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                        }
                        Section("GIF 动图") {
                            Picker("最大边长", selection: $gifSize) {
                                ForEach(GIFSize.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                            Picker("GIF 帧率", selection: $gifFPS) {
                                ForEach(GIFFrameRate.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                        }
                        Section {
                            Picker("视频帧率", selection: $videoFPS) {
                                ForEach(VideoFrameRate.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                        } header: { Text("MOV 视频") } footer: {
                            Text("实况照片固定为 30 帧/秒。修改默认值只影响新导入的视频，已有草稿保留各自的设置。")
                        }
                    }.navigationTitle("格式与帧率").navigationBarTitleDisplayMode(.inline)
                } label: {
                    LabeledContent("格式与帧率", value: (OutputFormat(rawValue: format) ?? .livePhoto).title)
                }
                Picker("输出尺寸", selection: $quality) {
                    ForEach(ExportQuality.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Toggle("保留拍摄时间", isOn: $preserveDate)
                Toggle("保留位置", isOn: $preserveLocation)
            }
            Section {
                Toggle("保存草稿", isOn: Binding(get: { store.savesDrafts }, set: { store.setSavesDrafts($0); storageRevision += 1 }))
                    .accessibilityIdentifier("saveDrafts")
                LabeledContent("本机空间", value: usage)
                Text("\(store.savedDraftCount) 个草稿 · \(store.exports.count) 个作品").font(.subheadline)
                Text(storageDetail).font(.caption).foregroundStyle(StudioTheme.secondary)
                Button("清理临时缓存") { store.clearTemporaryCache(); storageRevision += 1; showCacheResult = true }
                    .accessibilityIdentifier("clearTemporaryCache")
            } header: { Text("本机存储") } footer: {
                Text("保存草稿默认开启。关闭后，本次编辑文件在返回时清理；已有草稿及导出作品保留，修改不自动保存。长按草稿或作品可删除本机文件，相册中的原视频与已保存作品不受影响。")
            }
            Section {
                Button(preparingDiagnostics ? "正在准备日志…" : "导出诊断日志") {
                    preparingDiagnostics = true
                    Task {
                        defer { preparingDiagnostics = false }
                        do { diagnosticShare = DiagnosticShare(url: try await DiagnosticLog.shared.snapshot()) }
                        catch { diagnosticError = "日志导出失败，请重试。" }
                    }
                }.disabled(preparingDiagnostics).accessibilityIdentifier("exportDiagnostics")
            } header: { Text("问题诊断") } footer: {
                Text("遇到预览或导出问题后，可分享本机日志用于排查。日志只记录处理阶段、系统错误码和编码参数，不包含视频、文件名、路径或拍摄信息，不会自动上传。")
            }
            Section("关于实况") {
                tip("怎样播放？", "保存到照片 App 后，打开实况照片并长按。应用内也可以在作品预览中播放。")
                tip("怎样制作长片段？", "默认输出最长 3 秒。开启「不限制时长」后，在编辑器选择「使用整段视频」或拖动裁剪两端，自行决定长度。")
                tip("怎样选封面？", "在编辑器点击「选择封面」，逐帧挑选视频画面，或从相册选择一张照片。自选照片会按视频输出比例裁切。")
                tip("分享为什么有两个文件？", "实况照片由照片和视频配对组成。要保留实况，优先从照片 App 通过 AirDrop 或 iCloud 分享。普通聊天软件可能只发送静态照片。")
                tip("能设置动态壁纸吗？", "能否作为动态锁屏由 iOS 版本和系统对素材的判断决定，保存为实况照片不保证锁屏动画可用。")
            }
            Section {
                VStack(spacing: 8) {
                    Text("离线处理 · 无账号 · 无水印").font(.caption)
                    Text("Vimemo 实刻 · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")").font(.caption2)
                }.foregroundStyle(StudioTheme.secondary).frame(maxWidth: .infinity)
            }.listRowBackground(Color.clear)
        }.navigationTitle("偏好设置").navigationBarTitleDisplayMode(.large)
            .tint(StudioTheme.accent)
            .task(id: storageRevision) {
                do {
                    let result = try await store.storageUsage()
                    try Task.checkCancellation()
                    usage = result.summary
                    storageDetail = result.detail
                } catch {
                    guard !Task.isCancelled else { return }
                    usage = "暂时无法计算"
                    storageDetail = ""
                }
            }
            .onChange(of: store.exports.count) { _, _ in storageRevision += 1 }
            .alert("临时缓存已检查", isPresented: $showCacheResult) { Button("好", role: .cancel) {} } message: { Text("已清理可移除的临时文件。正在编辑或导出的文件、草稿及作品会保留。") }
            .onChange(of: unlimitedDuration) { _, enabled in store.setUnlimitedDuration(enabled) }
            .sheet(isPresented: $showPurchase) { UnlimitedPurchaseView { unlimitedDuration = true } }
            .sheet(item: $diagnosticShare) { share in
                ShareSheet(urls: [share.url]).onDisappear {
                    try? FileManager.default.removeItem(at: share.url.deletingLastPathComponent())
                }
            }
            .alert("诊断日志", isPresented: Binding(get: { diagnosticError != nil }, set: { if !$0 { diagnosticError = nil } })) {
                Button("好", role: .cancel) { diagnosticError = nil }
            } message: { Text(diagnosticError ?? "") }
            .alert("恢复购买", isPresented: $showRestoreResult) {
                Button("好", role: .cancel) {}
            } message: { Text(purchases.message ?? "已恢复不限制时长。") }
    }
    private func tip(_ title: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: 7) { Text(title).font(.system(size: 13, weight: .medium)); Text(content).font(.system(size: 12)).foregroundStyle(StudioTheme.secondary).lineSpacing(3) }
    }
}
