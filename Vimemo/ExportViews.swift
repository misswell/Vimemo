import SwiftUI
import PhotosUI
import AVKit
import ImageIO

enum ExportMetadataChoice: String, CaseIterable {
    case perProject = "沿用各草稿"
    case keep = "全部保留"
    case remove = "全部移除"

    func resolve(_ original: Bool) -> Bool {
        self == .perProject ? original : self == .keep
    }
}

extension EditSettings {
    mutating func applyExportMetadata(date: ExportMetadataChoice, location: ExportMetadataChoice) {
        preserveDate = date.resolve(preserveDate)
        preserveLocation = location.resolve(preserveLocation)
    }
}

/// The input media stays fixed for the sheet's lifetime. Each accepted export
/// becomes the baseline for per-draft privacy and hidden format preferences.
struct ExportSession {
    private(set) var projects: [VideoProject]

    func configured(format: OutputFormat, quality: ExportQuality, videoFrameRate: VideoFrameRate,
                    gifSize: GIFSize, gifFrameRate: GIFFrameRate, date: ExportMetadataChoice,
                    location: ExportMetadataChoice) -> [VideoProject] {
        projects.map { source in
            var project = source
            project.settings.format = format
            if format == .gif {
                project.settings.gifSize = gifSize
                project.settings.gifFrameRate = gifFrameRate
            } else {
                project.settings.quality = quality
                if format == .video { project.settings.videoFrameRate = videoFrameRate }
            }
            project.settings.applyExportMetadata(date: date, location: location)
            return project
        }
    }

    @MainActor mutating func commit(_ batch: [VideoProject], to store: ProjectStore) {
        projects = batch
        store.updateExportSettings(batch)
    }
}

struct ExportSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var coordinator: ExportCoordinator
    @EnvironmentObject private var purchases: PurchaseStore
    @Environment(\.dismiss) private var dismiss
    @State private var session: ExportSession
    private var projects: [VideoProject] { session.projects }
    @State private var format: OutputFormat
    @State private var videoFrameRate: VideoFrameRate
    @State private var gifSize: GIFSize
    @State private var gifFrameRate: GIFFrameRate
    @State private var quality: ExportQuality
    @State private var preserveDate: ExportMetadataChoice
    @State private var preserveLocation: ExportMetadataChoice
    @State private var saveToPhotos = true
    @State private var started = false
    @State private var sharing = false
    @State private var showPurchase = false
    @State private var activePreviewID: String?
    @State private var enlargedPreview: ClipPreviewSelection?
    @State private var enlargedRecord: ExportRecord?

    init(projects: [VideoProject]) {
        _session = State(initialValue: ExportSession(projects: projects))
        let settings = projects.first?.settings ?? EditSettings()
        _format = State(initialValue: settings.format)
        _quality = State(initialValue: settings.quality)
        _videoFrameRate = State(initialValue: settings.videoFrameRate ?? .thirty)
        _gifSize = State(initialValue: settings.effectiveGIFSize)
        _gifFrameRate = State(initialValue: settings.effectiveGIFFrameRate)
        _preserveDate = State(initialValue: projects.count > 1 ? .perProject : (settings.preserveDate ? .keep : .remove))
        _preserveLocation = State(initialValue: projects.count > 1 ? .perProject : (settings.preserveLocation ? .keep : .remove))
    }
    private var count: Int { projects.reduce(0) { $0 + $1.clips.count } }
    private var configuredProjects: [VideoProject] {
        session.configured(format: format, quality: quality, videoFrameRate: videoFrameRate,
                           gifSize: gifSize, gifFrameRate: gifFrameRate,
                           date: preserveDate, location: preserveLocation)
    }

    private var previewSelections: [ClipPreviewSelection] {
        configuredProjects.flatMap { project in
            project.clips.map { ClipPreviewSelection(project: project, clip: $0) }
        }
    }

    private var exportSummary: some View {
        HStack(spacing: 8) {
            Text(format == .gif ? "GIF · \(gifSize.title)" : "\(format.title) · \(quality.title)")
            if format == .gif || format == .video {
                Menu {
                    if format == .gif {
                        Picker("GIF 帧率", selection: $gifFrameRate) {
                            ForEach(GIFFrameRate.allCases) { Text($0.title).tag($0) }
                        }
                    } else {
                        Picker("视频帧率", selection: $videoFrameRate) {
                            ForEach(VideoFrameRate.allCases) { Text($0.title).tag($0) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(format == .gif ? gifFrameRate.title : videoFrameRate.title)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }.foregroundStyle(StudioTheme.accent).frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityIdentifier("exportFrameRateMenu")
            } else if format == .livePhoto {
                Text("· 30 帧/秒")
            }
        }.font(.caption.monospacedDigit()).foregroundStyle(StudioTheme.secondary)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 20) {
                        if started { resultView } else { optionsView }
                    }.frame(maxWidth: 680).frame(maxWidth: .infinity).padding(20)
                }.scrollIndicators(.hidden).accessibilityIdentifier("exportOptionsScroll")
            }
            .navigationTitle(started ? "制作进度" : "制作与导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !coordinator.running { Button("完成") { dismiss() } }
                }
            }
            .interactiveDismissDisabled(coordinator.running)
            .safeAreaInset(edge: .bottom) {
                if !started {
                    VStack(spacing: 9) {
                        exportSummary
                        PrimaryButton(title: "\(saveToPhotos ? "制作并保存" : "制作文件") · \(count) 个作品", symbol: format.symbol) { start() }
                            .disabled(count == 0 || coordinator.running)
                    }.padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
                }
            }
            .sheet(isPresented: $sharing) {
                ShareSheet(urls: coordinator.completed.flatMap { $0.files.map { store.url(for: $0) } })
            }
            .sheet(isPresented: $showPurchase) { UnlimitedPurchaseView { start() } }
            .fullScreenCover(item: $enlargedPreview) { EnlargedClipPreview(selection: $0) }
            .fullScreenCover(item: $enlargedRecord) { record in
                NavigationStack {
                    MediaPreview(record: record, autoplay: true).padding(16).background(StudioTheme.background)
                        .navigationTitle("作品预览").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { enlargedRecord = nil } } }
                }
            }
        }
    }

    private var optionsView: some View {
        VStack(spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(projects.count) 个视频 · \(count) 个片段").font(.headline)
                    Text("选择格式，带走这一刻。").font(.caption).foregroundStyle(StudioTheme.secondary)
                }
                Spacer()
            }.padding(.vertical, 5)
            previewCards
            if ExportAccess.requiresUnlimited(projects, format: format) {
                Label(purchases.hasUnlimited ? "不限制时长 · 已解锁" : "超过 3 秒的导出需一次性解锁", systemImage: purchases.hasUnlimited ? "checkmark.circle" : "lock")
                    .font(.caption).foregroundStyle(StudioTheme.peach).accessibilityIdentifier("longExportNotice")
            }
            StudioCard {
                VStack(alignment: .leading, spacing: 16) {
                    SectionLabel(title: "输出格式")
                    StudioGlassGroup(spacing: 10) {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            ForEach(OutputFormat.allCases) { item in
                                Button { format = item } label: {
                                    HStack {
                                        Image(systemName: item.symbol)
                                        Text(item.title).font(.system(size: 13, weight: .medium))
                                        Spacer(minLength: 0)
                                        if format == item { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) }
                                    }.padding(.horizontal, 13).frame(minHeight: 50).foregroundStyle(format == item ? StudioTheme.accent : StudioTheme.ink)
                                        .contentShape(RoundedRectangle(cornerRadius: 12))
                                        .studioGlass(in: RoundedRectangle(cornerRadius: 12), interactive: true, tint: format == item ? StudioTheme.accent.opacity(0.18) : nil)
                                }.buttonStyle(.plain).accessibilityValue(format == item ? "已选择" : "未选择")
                            }
                        }
                    }
                    Text(format == .livePhoto ? "保存到相册后长按播放。分享文件包含 JPG 与 MOV 配对原件。" : format == .gif ? "GIF 循环播放，不含声音。尺寸和帧率可自由选择。" : format == .photo ? "导出所选封面帧，保留裁剪与调色。" : "导出裁剪后的 MOV 视频，声音沿用作品预览右下角的设置。")
                        .font(.system(size: 11)).foregroundStyle(StudioTheme.secondary)
                }
            }
            StudioCard {
                VStack(alignment: .leading, spacing: 16) {
                    SectionLabel(title: "保存到")
                    Picker("保存位置", selection: $saveToPhotos) { Text("照片图库").tag(true); Text("本机作品 / 分享文件").tag(false) }.pickerStyle(.segmented)
                    Label("本机始终保留一份，可在「作品」中再次分享。", systemImage: "internaldrive").font(.system(size: 11)).foregroundStyle(StudioTheme.secondary)
                }
            }
            if format == .gif {
                StudioCard {
                    VStack(alignment: .leading, spacing: 16) {
                        SectionLabel(title: "GIF 尺寸", detail: "最大边长 · 不放大原片")
                        StudioGlassGroup(spacing: 8) {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                                ForEach(GIFSize.allCases) { item in
                                    PillButton(title: item.title, selected: gifSize == item) { gifSize = item }
                                        .accessibilityIdentifier("gifSize\(item.rawValue)")
                                        .accessibilityValue(gifSize == item ? "已选择" : "未选择")
                                }
                            }
                        }
                        SectionLabel(title: "GIF 帧率", detail: gifFrameRate.title)
                        StudioGlassGroup(spacing: 8) {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                                ForEach(GIFFrameRate.allCases) { item in
                                    PillButton(title: item.title, selected: gifFrameRate == item) { gifFrameRate = item }
                                        .accessibilityIdentifier("gifFPS\(item.rawValue)")
                                        .accessibilityValue(gifFrameRate == item ? "已选择" : "未选择")
                                }
                            }
                        }
                        Text("帧率越高，文件通常越大。GIF 以百分之一秒记录每帧时长，播放速度可能因播放器而异。")
                            .font(.system(size: 11)).foregroundStyle(StudioTheme.secondary)
                    }
                }
            } else {
                StudioCard {
                    VStack(alignment: .leading, spacing: 17) {
                        SectionLabel(title: "输出尺寸", detail: "不放大小尺寸原片")
                        StudioGlassGroup(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(ExportQuality.allCases) { item in PillButton(title: item.title, selected: quality == item) { quality = item } }
                            }
                        }
                        Text("原始尺寸最长边为 4096 像素，1080p 和 720p 分别为 1920 和 1280 像素。").font(.caption2).foregroundStyle(StudioTheme.secondary)
                        if format == .video {
                            SectionLabel(title: "视频帧率", detail: videoFrameRate.title)
                            StudioGlassGroup(spacing: 8) {
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                                    ForEach(VideoFrameRate.allCases) { item in
                                        PillButton(title: item.title, selected: videoFrameRate == item) { videoFrameRate = item }
                                            .accessibilityIdentifier("videoFPS\(item.rawValue)")
                                    }
                                }
                            }
                            Text("高于原片帧率时会重复画面，不会生成新的动作细节。").font(.caption2).foregroundStyle(StudioTheme.secondary)
                        }
                    }
                }
            }
            StudioCard {
                DisclosureGroup("拍摄信息与隐私") {
                    VStack(alignment: .leading, spacing: 15) {
                        metadataControl("保留原始拍摄时间", choice: $preserveDate)
                        Divider()
                        metadataControl("保留原始位置", choice: $preserveLocation)
                        Text(projects.count > 1 ? "默认沿用各草稿的选择。统一修改会应用到所选草稿，仅保留原片中已有的信息。" : "仅保留导入文件中已有的信息。缺少拍摄时间时，相册使用导出时间。位置默认关闭。").font(.system(size: 11)).foregroundStyle(StudioTheme.secondary)
                    }.padding(.top, 16)
                }.font(.subheadline.weight(.medium))
            }

        }
    }

    @ViewBuilder private func metadataControl(_ title: String, choice: Binding<ExportMetadataChoice>) -> some View {
        if projects.count > 1 {
            Picker(title, selection: choice) {
                ForEach(ExportMetadataChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        } else {
            Toggle(title, isOn: Binding(get: { choice.wrappedValue == .keep },
                                        set: { choice.wrappedValue = $0 ? .keep : .remove }))
                .font(.system(size: 14))
        }
    }

    private var previewCards: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(title: "片段预览", detail: format == .photo ? "长按放大封面" : "轻点播放 · 长按放大")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(previewSelections) { selection in
                        let dimensions = MediaProcessor.dimensions(CGSize(width: selection.project.width, height: selection.project.height), settings: selection.project.settings)
                        let scale = min(160 / dimensions.width, 180 / dimensions.height)
                        VStack(spacing: 8) {
                            ClipPlaybackPreview(project: selection.project, clip: selection.clip,
                                                isActive: activePreviewID == selection.id,
                                                identifier: "exportClipPreview-\(selection.id)",
                                                onPlay: { activePreviewID = selection.id },
                                                onEnlarge: { activePreviewID = nil; enlargedPreview = selection })
                                .frame(width: dimensions.width * scale, height: dimensions.height * scale)
                                .clipShape(RoundedRectangle(cornerRadius: 12)).frame(height: 180)
                            Text(selection.project.title).font(.caption).lineLimit(1)
                            Text("\(String(format: "%.2f", selection.clip.duration / selection.project.settings.speed)) s · \(selection.project.settings.speed.formatted())×")
                                .font(.caption2.monospaced()).foregroundStyle(StudioTheme.secondary)
                        }.frame(width: 160)
                    }
                }.padding(.vertical, 2)
            }.scrollIndicators(.hidden)
                .accessibilityIdentifier("exportPreviewStrip")
        }
    }
    @ViewBuilder private var resultView: some View {
        VStack(spacing: 20) {
            if coordinator.running {
                StudioCard {
                    VStack(spacing: 22) {
                        Image(systemName: format.symbol).font(.system(size: 45, weight: .ultraLight)).foregroundStyle(StudioTheme.accent)
                        Text("正在制作\(format.title)").font(.title3.bold())
                        ProgressView(value: coordinator.progress).tint(StudioTheme.accent)
                        Text("\(Int(coordinator.progress * 100))%").font(.system(size: 28, weight: .light, design: .monospaced))
                        Text(coordinator.status).font(.caption).foregroundStyle(StudioTheme.secondary)
                        Button("取消剩余制作", role: .destructive) { coordinator.cancel() }.font(.subheadline)
                    }.padding(.vertical, 24)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: coordinator.errorMessage != nil || coordinator.cancelled ? "exclamationmark.circle" : "checkmark.circle")
                        .font(.system(size: 48, weight: .ultraLight)).foregroundStyle(StudioTheme.accent)
                    Text(coordinator.status).font(.title3.bold())
                }.padding(.vertical, 18)
                if let first = coordinator.completed.first {
                    MediaPreview(record: first).frame(height: 270).clipShape(RoundedRectangle(cornerRadius: 20))
                        .onLongPressGesture { enlargedRecord = first }
                        .accessibilityAction(named: Text("放大预览")) { enlargedRecord = first }
                }
                if let error = coordinator.errorMessage {
                    Text(error).font(.subheadline).foregroundStyle(StudioTheme.peach).frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(coordinator.completed) { record in
                    HStack {
                        Image(systemName: record.format.symbol).foregroundStyle(StudioTheme.accent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(record.projectTitle).font(.system(size: 13, weight: .medium))
                            if let details = record.details {
                                Text(details.summary).font(.caption.monospacedDigit())
                                    .accessibilityIdentifier("exportDetails")
                            }
                            Text(record.savedToPhotos ? "已保存到照片图库及本机" : "已保存到本机作品").font(.caption).foregroundStyle(StudioTheme.secondary)
                        }
                        Spacer()
                        Image(systemName: "checkmark").foregroundStyle(StudioTheme.accent)
                    }.padding(16).background(StudioTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                }
                if !coordinator.completed.isEmpty {
                    PrimaryButton(title: "分享 / 存储到文件", symbol: "square.and.arrow.up") { sharing = true }
                }
                Button("返回导出设置") { started = false }.font(.subheadline).padding(8)
            }
        }
    }
    private func start() {
        activePreviewID = nil
        guard !ExportAccess.requiresUnlimited(projects, format: format) || purchases.hasUnlimited else {
            showPurchase = true; return
        }
        let projects = configuredProjects
        started = coordinator.start(projects: projects, store: store, saveToPhotos: saveToPhotos, purchases: purchases)
        if started { session.commit(projects, to: store) }
        else if ExportAccess.requiresUnlimited(projects) { showPurchase = true }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: urls, applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct MediaPreview: View {
    @EnvironmentObject private var store: ProjectStore
    let record: ExportRecord
    var autoplay = false
    @State private var player: AVPlayer?
    @State private var cover: UIImage?
    var body: some View {
        GeometryReader { geometry in
            // Bound every native surface to the exported cover's aspect ratio.
            // UIKit's intrinsic image size must not expand beyond the result card
            // and then be cropped by its rounded clipping mask.
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let fitted = cover.map { AVMakeRect(aspectRatio: $0.size, insideRect: bounds) } ?? bounds
            ZStack {
                Color.black
                Group {
                    if record.format == .livePhoto { LivePhotoPreview(urls: record.files.map { store.url(for: $0) }) }
                    else if record.format == .video {
                        if let player { VideoPlayer(player: player) } else { ProgressView().tint(.white) }
                    } else if record.format == .gif, let file = record.files.first {
                        AnimatedGIF(url: store.url(for: file))
                    } else if let cover {
                        Image(uiImage: cover).resizable().scaledToFit()
                            .accessibilityIdentifier("completedMediaImage")
                    } else { ProgressView().tint(.white) }
                }
                .frame(width: fitted.width, height: fitted.height)
                .position(x: bounds.midX, y: bounds.midY)
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("completedMediaCanvas")
            .task(id: record.id) {
                let loadedCover = await ThumbnailLoader.shared.image(for: store.url(for: record.thumbnailFilename), maxPixelSize: 1600)
                guard !Task.isCancelled else { return }
                cover = loadedCover
                if record.format == .video, let file = record.files.first {
                    player = AVPlayer(url: store.url(for: file))
                    if autoplay { player?.play() }
                }
            }
            .onDisappear { player?.pause() }
    }
}

struct LivePhotoPreview: View {
    let urls: [URL]
    @State private var photo: PHLivePhoto?
    @State private var request: PHLivePhotoRequestID?
    @State private var error: String?
    @State private var playback = 0
    var body: some View {
        ZStack(alignment: .bottom) {
            if let photo { LivePhotoSurface(photo: photo, playback: playback) }
            else if let error { Text(error).font(.caption).padding().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity) }
            if photo != nil {
                Button { playback += 1 } label: {
                    Label("长按画面，或点此播放实况", systemImage: "livephoto").font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 14).padding(.vertical, 9).background(.black.opacity(0.65), in: Capsule())
                }.padding(12).foregroundStyle(.white)
            }
        }.foregroundStyle(.white).onAppear {
            request = PHLivePhoto.request(withResourceFileURLs: urls, placeholderImage: nil, targetSize: CGSize(width: 1200, height: 1200), contentMode: .aspectFit) { result, info in
                guard !(info[PHLivePhotoInfoIsDegradedKey] as? Bool ?? false) else { return }
                DispatchQueue.main.async {
                    photo = result
                    if result == nil { error = "系统无法载入这张实况照片。原始配对文件仍可分享。" }
                }
            }
        }.onDisappear {
            if let request { PHLivePhoto.cancelRequest(withRequestID: request) }
        }
    }
}

struct LivePhotoSurface: UIViewRepresentable {
    let photo: PHLivePhoto
    var playback: Int
    final class Coordinator { var token = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.accessibilityIdentifier = "completedLivePhotoSurface"
        view.livePhoto = photo
        return view
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PHLivePhotoView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        uiView.livePhoto = photo
        if playback != context.coordinator.token { context.coordinator.token = playback; uiView.startPlayback(with: .full) }
    }
    static func dismantleUIView(_ uiView: PHLivePhotoView, coordinator: Coordinator) { uiView.stopPlayback() }
}
