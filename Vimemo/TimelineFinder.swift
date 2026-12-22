import SwiftUI

/// A temporary playhead. Keep sub-frame motion between events so slow drags
/// are independent of the touch sampling frequency.
struct TimelineFinderState {
    private(set) var viewport: TimelineState
    private(set) var position = 0.0
    let rate: Double
    let limit: Double
    var time: Double {
        position >= limit ? limit : min(limit, TimelineThumbnailPlan.snap(position, rate: rate))
    }

    init(duration: Double, frameRate: Double, clip: Clip, start: Double) {
        rate = frameRate.isFinite ? min(240, max(1, frameRate)) : 30
        limit = max(0, duration - clip.duration)
        viewport = TimelineState(duration: duration, frameRate: rate)
        viewport.zoom(to: duration / min(30, max(6, clip.duration * 4)), anchorTime: start, anchorFraction: 0.5)
        seek(start)
    }

    mutating func seek(_ value: Double) {
        position = min(limit, max(0, value))
        viewport.center(on: position)
    }

    func offset(_ t: Double, width: CGFloat) -> CGFloat {
        width / 2 + (t - position) / viewport.secondsPerPoint(width: width)
    }

    mutating func drag(dx: CGFloat, width: CGFloat, gain: Double) {
        seek(position - dx * viewport.secondsPerPoint(width: width) * gain)
    }

    mutating func pinch(from initial: Self, scale: CGFloat, origin: CGFloat, x: CGFloat, width: CGFloat) {
        let anchor = initial.position + (origin - width / 2) * initial.viewport.secondsPerPoint(width: width)
        viewport.zoom(to: initial.viewport.zoomScale * scale, anchorTime: anchor, anchorFraction: 0.5)
        seek(anchor - (x - width / 2) * viewport.secondsPerPoint(width: width))
    }

    func moved(_ clip: Clip) -> Clip {
        var result = clip
        result.start = time
        result.end = min(viewport.videoDuration, time + clip.duration)
        result.cover = time + (clip.cover - clip.start)
        return result
    }
}

struct TimelineFinder: View {
    @State var cursor: TimelineFinderState
    let clip: Clip
    let source: URL
    @ObservedObject var thumbnails: TimelineThumbnailManager
    let preview: (Double, Bool) -> Void
    let cancel: () -> Void
    let apply: (Clip) -> Void
    @State private var previousX: CGFloat = 0
    @State private var pinchStart: (TimelineFinderState, CGFloat)?
    @State private var fine = false
    @State private var gain = 1.0

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                step(-1)
                Spacer()
                Text(cursor.time.timeLabel).accessibilityIdentifier("timelineFinderTime")
                    .foregroundStyle(StudioTheme.accent)
                Text("– " + cursor.moved(clip).end.timeLabel)
                Spacer()
                step(1)
            }.font(.subheadline.monospacedDigit().weight(.semibold))
            GeometryReader { proxy in
                film(width: max(1, proxy.size.width))
            }.frame(height: 64)
            Text(gain < 1 ? "精细定位 · \(Int(1 / gain)) 倍慢速" : "滑动找起点 · 下拉慢移 · 双指缩放")
                .font(.caption).foregroundStyle(StudioTheme.secondary)
            Slider(value: Binding(get: { cursor.position }, set: { seek($0, moving: true) }),
                   in: 0...cursor.limit) { editing in
                if !editing { preview(cursor.time, false) }
            }.accessibilityLabel("全片快速定位").accessibilityValue(cursor.time.timeLabel)
            HStack {
                Button(action: cancel) { Text("取消").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
                    .accessibilityIdentifier("timelineFinderCancel")
                Spacer()
                Button { apply(cursor.moved(clip)) } label: {
                    Text("截取这段").frame(minHeight: 44).contentShape(Rectangle())
                }
                    .fontWeight(.semibold).accessibilityIdentifier("timelineFinderApply")
            }.font(.subheadline).foregroundStyle(StudioTheme.accent).frame(minHeight: 44)
        }.onAppear { preview(cursor.time, false) }
    }

    private func step(_ direction: Double) -> some View {
        Button { seek(cursor.time + direction / cursor.rate, moving: false) } label: {
            Image(systemName: direction < 0 ? "backward.frame" : "forward.frame")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(direction < 0 ? "起点前移一帧" : "起点后移一帧")
    }

    private func seek(_ time: Double, moving: Bool) {
        cursor.seek(time)
        preview(cursor.time, moving)
    }

    private func film(width: CGFloat) -> some View {
        let plan = TimelineThumbnailPlan(state: cursor.viewport, frameRate: cursor.rate)
        return ZStack(alignment: .leading) {
            StudioTheme.raised
            ForEach(plan.times.indices, id: \.self) { index in
                let time = plan.times[index]
                // Adjacent snapped frame times can differ by a frame at fractional zoom.
                let next = index + 1 < plan.times.count ? plan.times[index + 1] : cursor.viewport.videoDuration
                let x = cursor.offset(time, width: width)
                let right = cursor.offset(next, width: width)
                if x < width, right > 0, let image = thumbnails.image(for: time, plan: plan) {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: min(width, max(0, right - x + 0.5)), height: 58).clipped().offset(x: x)
                }
            }
            Color.black.opacity(0.42).frame(width: width / 2)
            Rectangle().strokeBorder(StudioTheme.accent, lineWidth: 3)
                .frame(width: min(width, max(1, clip.duration / cursor.viewport.secondsPerPoint(width: width))), height: 58)
                .offset(x: width / 2)
            Capsule().fill(.white).frame(width: 3).shadow(radius: 2).offset(x: width / 2 - 1.5)
        }.frame(width: width, height: 64).clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay { gestures(width: width) }
            .accessibilityElement(children: .ignore).accessibilityLabel("滑动胶片选择起点")
            .accessibilityIdentifier("timelineFinderTrack")
            .accessibilityAdjustableAction { direction in
                seek(cursor.time + (direction == .increment ? 1 : -1) / cursor.rate, moving: false)
            }
            .task(id: plan) { await thumbnails.load(source: source, plan: plan) }
    }

    private func gestures(width: CGFloat) -> some View {
        TimelinePinchGesture(
            hitTest: { _ in .viewport },
            onBegin: { _, _ in previousX = 0 },
            onMove: { delta in
                gain = min(fine ? 0.25 : 1, FrameScrubSession.gain(for: delta.height))
                let before = cursor.time
                cursor.drag(dx: delta.width - previousX, width: width, gain: gain)
                previousX = delta.width
                if before != cursor.time { preview(cursor.time, true) }
            },
            onEnd: { gain = 1; preview(cursor.time, false) },
            onCancel: { gain = 1 },
            onPinchBegin: { pinchStart = (cursor, $0) },
            onPinch: { scale, x in
                guard let (initial, origin) = pinchStart else { return }
                cursor.pinch(from: initial, scale: scale, origin: origin, x: x, width: width)
                preview(cursor.time, true)
            },
            onPinchEnd: { pinchStart = nil; preview(cursor.time, false) },
            onReset: {
                cursor = TimelineFinderState(duration: cursor.viewport.videoDuration, frameRate: cursor.rate,
                                             clip: clip, start: cursor.time)
                preview(cursor.time, false)
            },
            onFine: { fine = $0 }, scrollRate: { 0 }, onAutoScroll: { _ in },
            onTap: { point in
                seek(cursor.position + (point.x - width / 2) * cursor.viewport.secondsPerPoint(width: width), moving: false)
            })
    }
}
