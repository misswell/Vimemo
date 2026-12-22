import AVFoundation
import SwiftUI

@MainActor final class TimelineThumbnailManager: ObservableObject {
    /// Keyed by the source frame, so every viewport that asks for the same frame reuses the
    /// decode instead of asking for it again at a new pixel position.
    @Published private(set) var images: [Int: UIImage] = [:]
    private let cache = NSCache<NSNumber, UIImage>()
    private let maximumSize = CGSize(width: 160, height: 160)
    private let maximumImageCount = 60
    private var source: URL?
    private var asset: AVURLAsset?
    private var transform: CGAffineTransform?
    private var generation = UUID()

    init() {
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 120
    }

    func image(for time: Double, plan: TimelineThumbnailPlan) -> UIImage? {
        let key = plan.key(for: time)
        if let exact = images[key] ?? cache.object(forKey: NSNumber(value: key)) { return exact }
        // Scan only the small published window. Avoid touching the entire NSCache
        // for each missing cell on every gesture update.
        let radius = plan.interval * plan.frameRate * 1.5
        let frame = time * plan.frameRate
        var nearest: UIImage?
        var distance = Double.infinity
        for (candidate, image) in images {
            let delta = abs(Double(candidate) - frame)
            if delta <= radius, delta < distance {
                distance = delta
                nearest = image
            }
        }
        return nearest
    }

    func load(source: URL, plan: TimelineThumbnailPlan) async {
        guard !Task.isCancelled else { return }
        let request = UUID(); generation = request
        if self.source != source {
            self.source = source
            // One asset per clip: a two-hour file re-opens its moov atom on every instance.
            asset = AVURLAsset(url: source); transform = nil
            cache.removeAllObjects()
            if !images.isEmpty { images = [:] }
        }
        let keep = Set(plan.times.map { plan.key(for: $0) })
        var loaded = images
        var publishedChange = false
        for key in keep where loaded[key] == nil {
            if let image = cache.object(forKey: NSNumber(value: key)) {
                loaded[key] = image
                publishedChange = true
            }
        }
        if loaded.count > maximumImageCount {
            let trimmed = loaded.filter { keep.contains($0.key) }
            if trimmed.count != loaded.count {
                loaded = trimmed
                publishedChange = true
            }
        }
        // A pinch rewrites the request every frame. Cells the new viewport no longer asks for
        // stay until the strip is full again, so the row never blinks mid-gesture.
        if publishedChange { images = loaded }
        guard keep.contains(where: { loaded[$0] == nil }) else { return }
        do {
            guard let asset else { return }
            if transform == nil {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                try Task.checkCancellation()
                guard generation == request else { return }
                let preferred = try await tracks.first?.load(.preferredTransform) ?? .identity
                try Task.checkCancellation()
                guard generation == request else { return }
                transform = preferred
            }
            let generator = AVAssetImageGenerator(asset: asset)
            // Stored pixels plus a Core Image orientation: iOS 27's composited decoder can fail.
            generator.appliesPreferredTrackTransform = false
            generator.maximumSize = maximumSize
            let tolerance = CMTime(seconds: min(0.5, plan.interval / 4), preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            let upright = transform ?? .identity
            let center = plan.times[plan.times.count / 2]
            let orderedTimes = plan.times.sorted {
                let left = abs($0 - center)
                let right = abs($1 - center)
                return left == right ? $0 < $1 : left < right
            }
            try await withTaskCancellationHandler {
                for time in orderedTimes {
                    let key = plan.key(for: time)
                    if loaded[key] != nil { continue }
                    try Task.checkCancellation()
                    guard generation == request else { return }
                    let requested = CMTime(seconds: time, preferredTimescale: 600)
                    var frame: CGImage?
                    do {
                        let decoded = try await MediaProcessor.decodedFrame(generator, at: requested)
                        try Task.checkCancellation()
                        guard generation == request else { return }
                        frame = try? MediaProcessor.oriented(decoded, transform: upright)
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled, generation == request else { return }
                    }
                    if frame == nil {
                        try Task.checkCancellation()
                        guard generation == request else { return }
                        if let recovered = try? await MediaProcessor.composedFrame(
                            source: source, time: time, settings: EditSettings(), outputSize: maximumSize) {
                            try Task.checkCancellation()
                            guard generation == request else { return }
                            frame = recovered
                        }
                    }
                    guard let frame else { continue }
                    try Task.checkCancellation()
                    guard generation == request else { return }
                    let image = UIImage(cgImage: frame)
                    cache.setObject(image, forKey: NSNumber(value: key), cost: frame.bytesPerRow * frame.height)
                    loaded[key] = image
                    if loaded.count > maximumImageCount {
                        loaded = loaded.filter { keep.contains($0.key) }
                    }
                    images = loaded
                }
            } onCancel: { generator.cancelAllCGImageGeneration() }
        } catch { /* A stale viewport or unreadable thumbnail must not interrupt editing. */ }
    }
}
