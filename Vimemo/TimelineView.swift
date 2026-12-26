import SwiftUI

struct TimelineView: View {
    @Binding var clip: Clip
    var duration: Double
    var speed: Double
    var maxOutputDuration: Double? = 3
    var sourceURL: URL
    var frameRate: Double = 30
    var onBrowse: (Double, Bool) -> Void
    var onSeek: (Double, Bool) -> Void
    @StateObject private var model = TimelineViewModel()
    @StateObject private var thumbnails = TimelineThumbnailManager()
    private let inset: CGFloat = 24
    /// The visible track sits between two touch/drawing gutters. Controls may overhang
    /// into these gutters so neither the round grips nor the cover scrubber gets detached.
    private let controlOverhang: CGFloat = 24
    private let stripHeight: CGFloat = 58

    @State private var finderStart: Double?
    @State private var browseOrigin: CGFloat?
    @State private var browseTime: Double?
    private var canFind: Bool { duration >= 30 && duration > clip.duration }

    var body: some View {
        if let finderStart {
            TimelineFinder(cursor: TimelineFinderState(duration: duration, frameRate: frameRate,
                                                       clip: clip, start: finderStart),
                           clip: clip, source: sourceURL, thumbnails: thumbnails,
                           preview: onBrowse, cancel: { closeFinder(clip) }) { moved in
                clip = moved
                model.focus(moved)
                closeFinder(moved)
            }
        } else { timeline }
    }

    private func closeFinder(_ value: Clip) {
        finderStart = nil
        onSeek(value.cover, false)
    }

    private var timeline: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                let width = max(1, geometry.size.width - 2 * inset)
                let state = model.state
                let selection = TimelineSelectionGeometry(state: state, clip: clip, width: width)
                let plan = TimelineThumbnailPlan(state: state, frameRate: frameRate)
                VStack(spacing: 0) {
                    strip(width: width, selection: selection, plan: plan)
                        .padding(.horizontal, inset - controlOverhang)
                        .overlay {
                            TimelinePinchGesture(
                                hitTest: { point in target(at: point, selection: selection, width: width) },
                                onBegin: { target, x in
                                    if target == .viewport && canFind && !state.canScroll {
                                        browseOrigin = x - inset
                                    } else { model.begin(target, clip: clip, width: width, at: x - inset) }
                                },
                                onMove: { translation in move(translation, width: width) },
                                onEnd: { finishDrag() },
                                onCancel: { finishDrag(cancelled: true) },
                                onPinchBegin: { x in model.beginPinch(x: x - inset, width: width) },
                                onPinch: { scale, x in model.pinch(scale: scale, x: x - inset, width: width) },
                                onPinchEnd: { model.endPinch() },
                                onReset: { withAnimation(.easeOut(duration: 0.3)) { model.reset() } },
                                onFine: { model.setFine($0) },
                                scrollRate: { model.autoScrollRate },
                                onAutoScroll: { seconds in autoScroll(seconds, width: width) },
                                onTap: { point in
                                    let x = point.x - inset
                                    guard canFind, point.y < 68, (0...width).contains(x) else { return }
                                    finderStart = state.time(at: x, width: width)
                                }
                            )
                        }
                    HStack {
                        Text(state.visibleStart.timeLabel).accessibilityIdentifier("timelineViewportStart")
                        Spacer()
                        Text(state.visibleEnd.timeLabel).accessibilityIdentifier("timelineViewportEnd")
                    }.font(.system(size: 10, design: .monospaced)).foregroundStyle(StudioTheme.secondary)
                        .padding(.horizontal, inset)
                }
                .onAppear { model.configure(duration: duration, clip: clip, width: width, frameRate: frameRate) }
                .onChange(of: clip) { _, current in
                    model.configure(duration: duration, clip: current, width: width, frameRate: frameRate)
                    model.selectionChanged(current)
                }
                .onChange(of: width) { _, _ in
                    model.configure(duration: duration, clip: clip, width: width, frameRate: frameRate)
                }
                .onChange(of: duration) { _, _ in
                    model.configure(duration: duration, clip: clip, width: width, frameRate: frameRate)
                }
                .task(id: ThumbnailRequest(source: sourceURL, plan: plan)) {
                    await thumbnails.load(source: sourceURL, plan: plan)
                }
            }.frame(height: 132)
            HStack(spacing: 12) {
                Button { withAnimation(.easeOut(duration: 0.3)) { model.zoom(by: 0.5) } } label: {
                    Image(systemName: "minus.magnifyingglass").frame(width: 32, height: 32)
                }.accessibilityLabel("缩小时间轴").accessibilityIdentifier("timelineZoomOut")
                Text(model.state.zoomScale < 10 ? String(format: "%.1f×", model.state.zoomScale) : String(format: "%.0f×", model.state.zoomScale))
                    .font(.system(size: 11, design: .monospaced))
                    .accessibilityIdentifier("timelineZoomScale")
                Button { withAnimation(.easeOut(duration: 0.3)) { model.zoom(by: 2) } } label: {
                    Image(systemName: "plus.magnifyingglass").frame(width: 32, height: 32)
                }.accessibilityLabel("放大时间轴").accessibilityIdentifier("timelineZoomIn")
                Spacer(minLength: 0)
                Button(model.selectionIsOffScreen(clip) ? "片段在视野外 · 定位" : "聚焦片段") {
                    withAnimation(.easeOut(duration: 0.3)) { model.focus(clip) }
                }.accessibilityIdentifier("timelineFocusSelection")
                Button("全片") { withAnimation(.easeOut(duration: 0.3)) { model.reset() } }
                    .accessibilityIdentifier("timelineOverview")
            }.font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(StudioTheme.accent)
            HStack {
                Text(clip.start.timeLabel).accessibilityIdentifier("timelineClipStart")
                Spacer()
                Text("封面 \(clip.cover.timeLabel)").foregroundStyle(StudioTheme.peach)
                Spacer()
                Text(clip.end.timeLabel).accessibilityIdentifier("timelineClipEnd")
            }.font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(StudioTheme.secondary)
            if canFind {
                Button { finderStart = clip.start } label: {
                    Label(model.state.canScroll ? "找片段 · 点按胶片定位" : "找片段 · 点按胶片或拖动选区外区域", systemImage: "scope")
                        .font(.caption).frame(minHeight: 44)
                }.foregroundStyle(StudioTheme.accent).accessibilityIdentifier("timelineFind")
            } else {
                Text(model.fineAdjustment ? "精细调整 · 松手锁定" : "双指缩放 · 双击全片 · 抓柄进精度 · 拖边缘自动滚动")
                    .font(.system(size: 11)).foregroundStyle(StudioTheme.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
        }.accessibilityElement(children: .contain).accessibilityLabel("片段裁剪时间轴")
            .onDisappear { finishDrag(cancelled: true); model.endPinch() }
    }

    private struct ThumbnailRequest: Equatable {
        let source: URL
        let plan: TimelineThumbnailPlan
    }

    private func strip(width: CGFloat, selection: TimelineSelectionGeometry, plan: TimelineThumbnailPlan) -> some View {
        let visibleLeft = max(0, selection.left)
        let visibleRight = min(width, selection.right)
        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .leading) {
                StudioTheme.raised
                ForEach(plan.times.indices, id: \.self) { index in
                    let cell = plan.cell(at: index, in: model.state, width: width)
                    if cell.upperBound > cell.lowerBound,
                       let image = thumbnails.image(for: plan.times[index], plan: plan) {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: min(width, cell.upperBound - cell.lowerBound + 0.5), height: stripHeight)
                            .clipped().offset(x: cell.lowerBound)
                    }
                }
            }
                .frame(width: width, height: stripHeight, alignment: .leading).clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10)).offset(y: 8)
                .allowsHitTesting(false)
            if selection.isVisible {
                Rectangle().fill(.black.opacity(0.55)).frame(width: visibleLeft, height: stripHeight).offset(y: 8)
                    .allowsHitTesting(false)
                Rectangle().fill(.black.opacity(0.55)).frame(width: max(0, width - visibleRight), height: stripHeight)
                    .offset(x: visibleRight, y: 8).allowsHitTesting(false)
                let drawnWidth = max(0.5, visibleRight - visibleLeft)
                RoundedRectangle(cornerRadius: 8).stroke(StudioTheme.accent, lineWidth: 3)
                    .frame(width: drawnWidth, height: 61)
                    .offset(x: visibleLeft, y: 6.5).allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("选区 \(clip.start.timeLabel) 至 \(clip.end.timeLabel)")
                    .accessibilityIdentifier("timelineSelectionFrame")
                if let body = selection.bodyZone(width: width) {
                    selectionBody(body, width: width)
                }
                if let start = selection.handleZone(isStart: true, width: width) {
                    trimHandle(isStart: true, zone: start, selection: selection, width: width)
                }
                if let end = selection.handleZone(isStart: false, width: width) {
                    trimHandle(isStart: false, zone: end, selection: selection, width: width)
                }
            }
            if !selection.isVisible { offScreenMarker(width: width) }
            if (0...width).contains(selection.coverX(for: clip)) { coverHandle(x: selection.coverX(for: clip), width: width) }
            if let time = model.feedbackTime {
                Text(time.timeLabel).font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(StudioTheme.background, in: Capsule())
                    .frame(width: width, alignment: .center).offset(y: 18)
                    .allowsHitTesting(false).accessibilityIdentifier("timelineDragTime")
            }
            if model.minimumDurationReached {
                Text("已经是最小了 0.1 秒")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(StudioTheme.background, in: Capsule())
                    .overlay(Capsule().stroke(StudioTheme.accent.opacity(0.8), lineWidth: 1))
                    .frame(width: width, alignment: .center).offset(y: 18)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("timelineMinimumDurationNotice")
            }
            if let browseTime {
                Capsule().fill(.white).frame(width: 3, height: 68).shadow(radius: 2)
                    .offset(x: model.state.x(for: browseTime, width: width) - 1.5, y: 3)
            }
        }.frame(width: width, height: 114, alignment: .topLeading)
            .padding(.horizontal, controlOverhang)
            .accessibilityElement(children: .contain).accessibilityIdentifier("timelineTrack")
    }

    private func selectionBody(_ zone: ClosedRange<CGFloat>, width: CGFloat) -> some View {
        Color.clear.frame(width: max(1, zone.upperBound - zone.lowerBound), height: stripHeight)
            .offset(x: zone.lowerBound, y: 8)
            .accessibilityElement(children: .ignore).accessibilityLabel("整体移动片段")
            .accessibilityValue("\(clip.start.timeLabel)–\(clip.end.timeLabel)")
            .accessibilityIdentifier("timelineSelectionBody")
            .accessibilityAdjustableAction { direction in adjust(.selection, direction: direction, width: width) }
    }

    /// Each round joystick sits outside and touches its true endpoint, without a connecting shaft.
    private func trimHandle(isStart: Bool, zone: ClosedRange<CGFloat>, selection: TimelineSelectionGeometry, width: CGFloat) -> some View {
        let color = isStart ? StudioTheme.accent : StudioTheme.peach
        let gripX = selection.handleGripX(isStart: isStart, width: width) ?? (zone.lowerBound + zone.upperBound) / 2
        return Color.clear
            .frame(width: max(1, zone.upperBound - zone.lowerBound), height: 70)
            .overlay {
                trimJoystick(isStart: isStart, color: color)
                    .position(x: gripX - zone.lowerBound, y: 35)
            }
            .offset(x: zone.lowerBound, y: 2)
            .accessibilityElement(children: .ignore).accessibilityLabel(isStart ? "裁剪入点" : "裁剪出点")
            .accessibilityValue((isStart ? clip.start : clip.end).timeLabel)
            .accessibilityIdentifier(isStart ? "trimStartHandle" : "trimEndHandle")
            .accessibilityAdjustableAction { direction in adjust(isStart ? .start : .end, direction: direction, width: width) }
    }

    private func trimJoystick(isStart: Bool, color: Color) -> some View {
        let ball = Circle().fill(StudioTheme.background)
            .frame(width: TimelineSelectionGeometry.joystickBallDiameter,
                   height: TimelineSelectionGeometry.joystickBallDiameter)
            .overlay(Circle().stroke(color, lineWidth: 3))
        let direction = Image(systemName: isStart ? "chevron.left" : "chevron.right")
            .font(.system(size: 8, weight: .black))
            .foregroundStyle(color)
        return ball.overlay(direction)
    }

    /// A pinch can legally walk the viewport away from the selection. The strip then says so
    /// instead of dragging the camera back behind the user's fingers; 聚焦片段 brings it back.
    private func offScreenMarker(width: CGFloat) -> some View {
        Text("\(clip.start.timeLabel)–\(clip.end.timeLabel) 在视野外")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(StudioTheme.raised, in: Capsule())
            .frame(width: width, alignment: .trailing).offset(y: 46)
            .allowsHitTesting(false)
            .accessibilityIdentifier("timelineSelectionOffscreen")
    }

    private func coverHandle(x: CGFloat, width: CGFloat) -> some View {
        let selection = TimelineSelectionGeometry(state: model.state, clip: clip, width: width)
        let gripX = selection.coverGripX(for: clip, stripWidth: width)
        return ZStack {
            Capsule().fill(StudioTheme.peach).frame(width: model.target == .cover ? 3 : 2, height: 76)
                .position(x: x, y: 46).allowsHitTesting(false).accessibilityHidden(true)
            Image(systemName: "arrow.left.and.right").font(.system(size: 10, weight: .bold))
                .foregroundStyle(StudioTheme.onAccent).frame(width: 30, height: 22)
                .background(StudioTheme.peach, in: Capsule())
                .frame(width: 44, height: 44)
                .accessibilityElement(children: .ignore).accessibilityLabel("拖动选择封面帧")
                .accessibilityValue("第 \(Int((clip.cover * max(1, frameRate)).rounded())) 帧")
                .accessibilityHint("左右拖动，向下拉可降低选帧速度")
                .accessibilityIdentifier("coverFrameHandle")
                .accessibilityAdjustableAction { direction in adjust(.cover, direction: direction, width: width) }
                .position(x: gripX, y: 90)
        }.frame(width: width, height: 114)
    }

    /// Only controls that are actually drawn may be grabbed, so a touch never edits a target
    /// the user cannot see.
    private func target(at point: CGPoint, selection: TimelineSelectionGeometry, width: CGFloat) -> TimelineViewModel.Target {
        let x = point.x - inset
        guard selection.isVisible else { return .viewport }
        let coverX = selection.coverX(for: clip)
        let coverGripX = selection.coverGripX(for: clip, stripWidth: width)
        if point.y >= 68, (0...width).contains(coverX),
           abs(x - coverGripX) <= 22 { return .cover }
        guard point.y <= 72 else { return .viewport }
        if let start = selection.handleZone(isStart: true, width: width), start.contains(x) { return .start }
        if let end = selection.handleZone(isStart: false, width: width), end.contains(x) { return .end }
        if let body = selection.bodyZone(width: width), body.contains(x) { return .selection }
        return .viewport
    }
    private func move(_ translation: CGSize, width: CGFloat) {
        if let browseOrigin {
            let x = browseOrigin + translation.width
            let time = min(duration - clip.duration, max(0, model.state.time(at: x, width: width)))
            browseTime = time
            onBrowse(time, true)
            return
        }
        apply(model.move(translation: translation, clip: clip, width: width, speed: speed, maxOutputDuration: maxOutputDuration))
    }
    private func autoScroll(_ deltaTime: Double, width: CGFloat) {
        guard let value = model.autoScroll(deltaTime: deltaTime, clip: clip) else { return }
        apply(value)
    }
    private func apply(_ value: Clip) {
        guard let target = model.target, target != .viewport else { return }
        clip = value
        let time = target == .start ? value.start : (target == .end ? max(value.start, value.end - 1 / max(1, frameRate)) : value.cover)
        onSeek(time, true)
    }
    private func finishDrag(cancelled: Bool = false) {
        if let browseTime {
            if cancelled { onSeek(clip.cover, false) } else { finderStart = browseTime }
        }
        browseOrigin = nil
        browseTime = nil
        let editing = model.target != nil && model.target != .viewport
        model.end()
        if editing { onSeek(clip.cover, false) }
    }
    private func adjust(_ target: TimelineViewModel.Target, direction: AccessibilityAdjustmentDirection, width: CGFloat) {
        let sign: CGFloat
        switch direction { case .increment: sign = 1; case .decrement: sign = -1; @unknown default: return }
        let selection = TimelineSelectionGeometry(state: model.state, clip: clip, width: width)
        let x: CGFloat
        switch target {
        case .start: x = selection.left
        case .end: x = selection.right
        case .cover: x = selection.coverX(for: clip)
        case .selection, .viewport: x = selection.midpoint
        }
        model.begin(target, clip: clip, width: width, at: x)
        // Ask the model for the same pixels-per-time it gave this drag, so a VoiceOver
        // step is exactly one frame whether the target is a handle or the selection body.
        let points = CGFloat(1 / max(1, frameRate) / model.dragSecondsPerPoint)
        apply(model.move(translation: CGSize(width: sign * points, height: 0), clip: clip, width: width,
                         speed: speed, maxOutputDuration: maxOutputDuration))
        finishDrag()
    }
}
