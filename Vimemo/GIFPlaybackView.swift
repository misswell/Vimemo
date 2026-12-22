import SwiftUI
import UIKit
import ImageIO

struct AnimatedGIF: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> GIFPlaybackView {
        let view = GIFPlaybackView()
        view.isAccessibilityElement = true
        view.accessibilityLabel = "GIF预览"
        view.accessibilityIdentifier = "completedGIFSurface"
        return view
    }
    func updateUIView(_ uiView: GIFPlaybackView, context: Context) { uiView.load(url) }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: GIFPlaybackView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
    static func dismantleUIView(_ uiView: GIFPlaybackView, coordinator: ()) { uiView.stop() }
}

final class GIFPlaybackView: UIImageView {
    private let controller: GIFPlaybackController
    private var loadedURL: URL?
    private var previousTimestamp: CFTimeInterval?
    private var displayLink: CADisplayLink?

    init(decoder: GIFSerialDecoder = GIFSerialDecoder(),
         configuration: GIFPlaybackController.Configuration = .init()) {
        controller = GIFPlaybackController(decoder: decoder, configuration: configuration, startPaused: true)
        super.init(frame: .zero)
        controller.onFrame = { [weak self] frame in
            guard let self else { return }
            self.image = UIImage(cgImage: frame)
            self.start()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
        controller.cancel()
    }

    func load(_ url: URL) {
        guard loadedURL != url else { return }
        displayLink?.invalidate()
        displayLink = nil
        previousTimestamp = nil
        loadedURL = url
        image = nil
        contentMode = .scaleAspectFit
        controller.load(url: url, active: window != nil)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stop()
        } else {
            controller.resume()
            start()
        }
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        previousTimestamp = nil
        controller.pause()
    }

    private func start() {
        guard window != nil, controller.canAnimate, displayLink == nil else { return }
        let link = CADisplayLink(target: GIFDisplayLinkTarget(self), selector: #selector(GIFDisplayLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    fileprivate func advance(_ link: CADisplayLink) {
        defer { previousTimestamp = link.timestamp }
        guard let previousTimestamp else { return }
        controller.advance(by: link.timestamp - previousTimestamp)
    }
}

private final class GIFDisplayLinkTarget: NSObject {
    weak var view: GIFPlaybackView?
    init(_ view: GIFPlaybackView) { self.view = view }
    @objc func tick(_ link: CADisplayLink) { view?.advance(link) }
}

enum GIFPlaybackTiming {
    static let defaultFrameDelay = 1.0 / 12.0
    static let minimumFrameDelay = 0.01

    static func frameDelay(from gif: [String: Any]?) -> Double {
        normalizedDelay(
            unclamped: gif?[kCGImagePropertyGIFUnclampedDelayTime as String],
            clamped: gif?[kCGImagePropertyGIFDelayTime as String]
        )
    }

    static func normalizedDelay(unclamped: Any?, clamped: Any?) -> Double {
        if let value = numericValue(unclamped) {
            return max(minimumFrameDelay, value)
        }
        if let value = numericValue(clamped) {
            return max(minimumFrameDelay, value)
        }
        return defaultFrameDelay
    }

    private static func numericValue(_ value: Any?) -> Double? {
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite else { return nil }
        return number
    }
}

final class GIFPreparedSource {
    let imageSource: CGImageSource?
    let delays: [Double]

    init(imageSource: CGImageSource? = nil, delays: [Double]) {
        self.imageSource = imageSource
        self.delays = delays.map { delay in
            delay.isFinite ? max(GIFPlaybackTiming.minimumFrameDelay, delay) : GIFPlaybackTiming.defaultFrameDelay
        }
    }
}

enum GIFImageIO {
    static func load(url: URL, isCancelled: () -> Bool) -> GIFPreparedSource? {
        guard !isCancelled() else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let count = CGImageSourceGetCount(imageSource)
        guard count > 0 else { return nil }
        var delays: [Double] = []
        delays.reserveCapacity(count)
        for frameIndex in 0..<count {
            guard !isCancelled() else { return nil }
            delays.append(autoreleasepool {
                let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, frameIndex, sourceOptions) as? [String: Any]
                let gif = properties?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
                return GIFPlaybackTiming.frameDelay(from: gif)
            })
        }
        guard !isCancelled() else { return nil }
        return GIFPreparedSource(imageSource: imageSource, delays: delays)
    }

    static func decodeFrame(source: GIFPreparedSource, index: Int, isCancelled: () -> Bool) -> CGImage? {
        guard !isCancelled(),
              let imageSource = source.imageSource,
              source.delays.indices.contains(index) else { return nil }
        let options = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary
        guard let frame = CGImageSourceCreateImageAtIndex(imageSource, index, options) else { return nil }
        return isCancelled() ? nil : frame
    }
}

final class GIFCancellationToken {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

final class GIFSerialDecoder {
    typealias Loader = (URL, () -> Bool) -> GIFPreparedSource?
    typealias FrameDecoder = (GIFPreparedSource, Int, () -> Bool) -> CGImage?

    private let queue: DispatchQueue
    private let loader: Loader
    private let frameDecoder: FrameDecoder

    init(label: String = "com.vimemo.gif-playback.decode",
         qos: DispatchQoS = .userInitiated,
         loader: @escaping Loader = { url, isCancelled in
             GIFImageIO.load(url: url, isCancelled: isCancelled)
         },
         frameDecoder: @escaping FrameDecoder = { source, index, isCancelled in
             GIFImageIO.decodeFrame(source: source, index: index, isCancelled: isCancelled)
         }) {
        queue = DispatchQueue(label: label, qos: qos)
        self.loader = loader
        self.frameDecoder = frameDecoder
    }

    func prepare(url: URL, token: GIFCancellationToken, completion: @escaping (GIFPreparedSource?) -> Void) {
        queue.async {
            guard !token.isCancelled else { return }
            let source = self.loader(url, { token.isCancelled })
            DispatchQueue.main.async {
                guard !token.isCancelled else { return }
                completion(source)
            }
        }
    }

    func decodeFrame(source: GIFPreparedSource,
                     index: Int,
                     token: GIFCancellationToken,
                     completion: @escaping (CGImage?) -> Void) {
        queue.async {
            guard !token.isCancelled else { return }
            let frame = self.frameDecoder(source, index, { token.isCancelled })
            DispatchQueue.main.async {
                guard !token.isCancelled else { return }
                completion(frame)
            }
        }
    }
}

final class GIFPlaybackController {
    struct Configuration {
        var prefetchCount: Int
        var maxCachedBytes: Int

        init(prefetchCount: Int = 3, maxCachedBytes: Int = 32 * 1024 * 1024) {
            self.prefetchCount = max(0, prefetchCount)
            self.maxCachedBytes = max(0, maxCachedBytes)
        }
    }

    private struct CachedFrame {
        let image: CGImage
        let byteCount: Int
    }

    var onFrame: ((CGImage) -> Void)?

    private let decoder: GIFSerialDecoder
    private let configuration: Configuration
    private var sessionID = UUID()
    private var url: URL?
    private var metadataToken: GIFCancellationToken?
    private var source: GIFPreparedSource?
    private(set) var delays: [Double] = []
    private(set) var index = 0
    private(set) var remaining = 0.0
    private(set) var displayedIndex: Int?
    private var isPaused: Bool
    private var cache: [Int: CachedFrame] = [:]
    private var cachedBytes = 0
    private var inFlight: [Int: GIFCancellationToken] = [:]
    private var skipped: Set<Int> = []

    init(decoder: GIFSerialDecoder = GIFSerialDecoder(),
         configuration: Configuration = .init(),
         startPaused: Bool = false) {
        self.decoder = decoder
        self.configuration = configuration
        self.isPaused = startPaused
    }

    deinit {
        metadataToken?.cancel()
        inFlight.values.forEach { $0.cancel() }
    }

    var canAnimate: Bool { delays.count > 1 && displayedIndex != nil }
    var cachedFrameCount: Int { cache.count }
    var cachedPixelBytes: Int { cachedBytes }
    var inFlightFrameCount: Int { inFlight.count }

    func load(url: URL, active: Bool = true) {
        cancelSession()
        self.url = url
        isPaused = !active
        if active { startMetadataLoad() }
    }

    func pause() {
        isPaused = true
        metadataToken?.cancel()
        metadataToken = nil
        cancelFrameRequests()
        clearCache()
        skipped.removeAll()
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        guard url != nil else { return }
        if source == nil {
            startMetadataLoad()
        } else {
            skipped.removeAll()
            scheduleRequests()
        }
    }

    func cancel() {
        isPaused = true
        cancelSession()
        url = nil
    }

    func advance(by delta: TimeInterval) {
        guard !isPaused, canAnimate else { return }
        let step = delta.isFinite ? min(max(delta, 0), 0.25) : 0
        remaining -= step
        let previousIndex = index
        while remaining <= 0 {
            index = (index + 1) % delays.count
            remaining += delays[index]
        }
        if previousIndex != index {
            skipped.removeAll()
            scheduleRequests()
        }
    }

    private func startMetadataLoad() {
        guard !isPaused, let url else { return }
        metadataToken?.cancel()
        let token = GIFCancellationToken()
        metadataToken = token
        let session = sessionID
        decoder.prepare(url: url, token: token) { [weak self] source in
            guard let self, self.sessionID == session, self.metadataToken === token, !self.isPaused else { return }
            self.metadataToken = nil
            guard let source, !source.delays.isEmpty else { return }
            self.source = source
            self.delays = source.delays
            self.index = 0
            self.remaining = source.delays[0]
            self.displayedIndex = nil
            self.skipped.removeAll()
            self.scheduleRequests()
        }
    }

    private func scheduleRequests() {
        guard !isPaused, let source, !delays.isEmpty else { return }

        if displayedIndex != index, let cached = cache.removeValue(forKey: index) {
            cachedBytes -= cached.byteCount
            displayedIndex = index
            onFrame?(cached.image)
        }

        var desiredOrder: [Int] = []
        var desired = Set<Int>()
        if displayedIndex != index {
            desiredOrder.append(index)
            desired.insert(index)
        }
        let ahead = min(configuration.prefetchCount, max(delays.count - 1, 0))
        if ahead > 0 {
            for offset in 1...ahead {
                let frameIndex = (index + offset) % delays.count
                if desired.insert(frameIndex).inserted {
                    desiredOrder.append(frameIndex)
                }
            }
        }

        let staleRequests = inFlight.keys.filter { !desired.contains($0) }
        for frameIndex in staleRequests {
            inFlight[frameIndex]?.cancel()
            inFlight.removeValue(forKey: frameIndex)
        }
        let staleCache = cache.keys.filter { !desired.contains($0) }
        for frameIndex in staleCache {
            if let removed = cache.removeValue(forKey: frameIndex) {
                cachedBytes -= removed.byteCount
            }
        }
        skipped.formIntersection(desired)

        for frameIndex in desiredOrder {
            guard cache[frameIndex] == nil,
                  inFlight[frameIndex] == nil,
                  !skipped.contains(frameIndex) else { continue }
            let token = GIFCancellationToken()
            inFlight[frameIndex] = token
            let session = sessionID
            decoder.decodeFrame(source: source, index: frameIndex, token: token) { [weak self] image in
                self?.handleDecodedFrame(image, at: frameIndex, token: token, session: session)
            }
        }
    }

    private func handleDecodedFrame(_ image: CGImage?,
                                    at frameIndex: Int,
                                    token: GIFCancellationToken,
                                    session: UUID) {
        guard sessionID == session, !isPaused, inFlight[frameIndex] === token else { return }
        inFlight.removeValue(forKey: frameIndex)
        guard let image else {
            skipped.insert(frameIndex)
            return
        }
        if frameIndex == index, displayedIndex != index {
            displayedIndex = index
            onFrame?(image)
            scheduleRequests()
            return
        }
        guard isInPrefetchWindow(frameIndex) else { return }
        if !storeCachedFrame(image, at: frameIndex) {
            skipped.insert(frameIndex)
        }
    }

    private func isInPrefetchWindow(_ frameIndex: Int) -> Bool {
        guard delays.count > 1 else { return false }
        let ahead = min(configuration.prefetchCount, delays.count - 1)
        guard ahead > 0 else { return false }
        let distance = (frameIndex - index + delays.count) % delays.count
        return distance >= 1 && distance <= ahead
    }

    private func storeCachedFrame(_ image: CGImage, at frameIndex: Int) -> Bool {
        let (product, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        let byteCount = overflow ? Int.max : product
        guard configuration.prefetchCount > 0, byteCount <= configuration.maxCachedBytes else { return false }
        if cache[frameIndex] != nil { return true }
        cache[frameIndex] = CachedFrame(image: image, byteCount: byteCount)
        cachedBytes += byteCount
        while cachedBytes > configuration.maxCachedBytes || cache.count > configuration.prefetchCount {
            guard let victim = cache.keys.max(by: { distanceAhead($0) < distanceAhead($1) }),
                  let removed = cache.removeValue(forKey: victim) else { break }
            cachedBytes -= removed.byteCount
        }
        return cache[frameIndex] != nil
    }

    private func distanceAhead(_ frameIndex: Int) -> Int {
        guard !delays.isEmpty else { return 0 }
        return (frameIndex - index + delays.count) % delays.count
    }

    private func cancelSession() {
        sessionID = UUID()
        metadataToken?.cancel()
        metadataToken = nil
        cancelFrameRequests()
        clearCache()
        source = nil
        delays = []
        index = 0
        remaining = 0
        displayedIndex = nil
        skipped.removeAll()
    }

    private func cancelFrameRequests() {
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
    }

    private func clearCache() {
        cache.removeAll()
        cachedBytes = 0
    }
}
