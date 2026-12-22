import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
@testable import Vimemo

final class GIFPlaybackTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GIFPlaybackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }

    func testDelayNormalizationPrefersUnclampedThenClampedThenDefault() {
        XCTAssertEqual(GIFPlaybackTiming.normalizedDelay(unclamped: 0.07, clamped: 0.2), 0.07, accuracy: 0.0001)
        XCTAssertEqual(GIFPlaybackTiming.normalizedDelay(unclamped: nil, clamped: 0.12), 0.12, accuracy: 0.0001)
        XCTAssertEqual(GIFPlaybackTiming.normalizedDelay(unclamped: 0.0, clamped: 0.2), 0.01, accuracy: 0.0001)
        XCTAssertEqual(GIFPlaybackTiming.normalizedDelay(unclamped: Double.nan, clamped: 0.2), 0.2, accuracy: 0.0001)
        XCTAssertEqual(GIFPlaybackTiming.normalizedDelay(unclamped: nil, clamped: nil), 1.0 / 12.0, accuracy: 0.0001)
    }

    func testImageIOReadsEncodedDelaysAndDecodesFrames() async throws {
        let url = try makeGIF(delays: [0.05, 0.12, 0.2], in: directory)
        let decoder = GIFSerialDecoder()
        let prepared = await withCheckedContinuation { (continuation: CheckedContinuation<GIFPreparedSource?, Never>) in
            decoder.prepare(url: url, token: GIFCancellationToken()) { continuation.resume(returning: $0) }
        }
        let source = try XCTUnwrap(prepared)
        XCTAssertEqual(source.delays.count, 3)
        for (actual, expected) in zip(source.delays, [0.05, 0.12, 0.2]) {
            XCTAssertEqual(actual, expected, accuracy: 0.011)
        }
        for index in source.delays.indices {
            let image = await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                decoder.decodeFrame(source: source, index: index, token: GIFCancellationToken()) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertEqual(try XCTUnwrap(image).width, 8)
        }
    }

    @MainActor func testMetadataAndFramesRunSeriallyOffMainThread() async throws {
        let probe = SerialProbe()
        let source = GIFPreparedSource(delays: [0.05, 0.05])
        let decoder = GIFSerialDecoder(
            loader: { url, isCancelled in
                probe.begin("load:\(url.lastPathComponent)")
                Thread.sleep(forTimeInterval: 0.03)
                defer { probe.end("load:\(url.lastPathComponent)") }
                return isCancelled() ? nil : source
            },
            frameDecoder: { _, index, isCancelled in
                probe.begin("frame:\(index)")
                Thread.sleep(forTimeInterval: 0.02)
                defer { probe.end("frame:\(index)") }
                return isCancelled() ? nil : makeTestImage(width: index + 1)
            }
        )
        let loadDone = expectation(description: "metadata loaded")
        let frameZero = expectation(description: "frame 0 decoded")
        let frameOne = expectation(description: "frame 1 decoded")
        decoder.prepare(url: URL(fileURLWithPath: "/tmp/a.gif"), token: GIFCancellationToken()) { _ in
            loadDone.fulfill()
        }
        decoder.decodeFrame(source: source, index: 0, token: GIFCancellationToken()) { _ in frameZero.fulfill() }
        decoder.decodeFrame(source: source, index: 1, token: GIFCancellationToken()) { _ in frameOne.fulfill() }
        await fulfillment(of: [loadDone, frameZero, frameOne], timeout: 3)
        let snapshot = probe.snapshot()
        XCTAssertEqual(snapshot.maxActive, 1)
        XCTAssertFalse(snapshot.ranOnMain)
        XCTAssertEqual(snapshot.events, [
            "start:load:a.gif", "end:load:a.gif",
            "start:frame:0", "end:frame:0",
            "start:frame:1", "end:frame:1"
        ])
    }

    @MainActor func testPrefetchWindowIsBoundedAndSlidesWithDelays() async throws {
        let delays = [0.05, 0.10, 0.15, 0.20, 0.05, 0.05]
        let requested = RequestLog()
        let decoder = GIFSerialDecoder(
            loader: { _, _ in GIFPreparedSource(delays: delays) },
            frameDecoder: { _, index, isCancelled in
                requested.append(index)
                return isCancelled() ? nil : makeTestImage(width: index + 1)
            }
        )
        let controller = GIFPlaybackController(
            decoder: decoder,
            configuration: .init(prefetchCount: 2, maxCachedBytes: 1_000_000)
        )
        var displayed: [Int] = []
        controller.onFrame = { displayed.append($0.width - 1) }
        controller.load(url: URL(fileURLWithPath: "/tmp/prefetch.gif"))
        await waitUntil { controller.cachedFrameCount == 2 && controller.inFlightFrameCount == 0 }
        XCTAssertEqual(displayed, [0])
        XCTAssertEqual(requested.values, [0, 1, 2])
        XCTAssertEqual(controller.remaining, 0.05, accuracy: 0.0001)

        controller.advance(by: 0.04)
        XCTAssertEqual(controller.index, 0)
        XCTAssertEqual(controller.remaining, 0.01, accuracy: 0.0001)
        controller.advance(by: 0.02)
        XCTAssertEqual(controller.index, 1)
        XCTAssertEqual(controller.remaining, 0.09, accuracy: 0.0001)
        XCTAssertEqual(displayed, [0, 1])
        await waitUntil {
            controller.cachedFrameCount == 2
                && controller.inFlightFrameCount == 0
                && requested.values.contains(3)
        }
        XCTAssertEqual(requested.values, [0, 1, 2, 3])
        XCTAssertLessThanOrEqual(controller.cachedFrameCount, 2)

        controller.advance(by: 0.08)
        XCTAssertEqual(controller.index, 1)
        controller.advance(by: 0.02)
        XCTAssertEqual(controller.index, 2)
        XCTAssertEqual(controller.remaining, 0.14, accuracy: 0.0001)
        XCTAssertEqual(displayed, [0, 1, 2])
    }

    @MainActor func testPrefetchCacheRespectsPixelByteLimit() async throws {
        let sample = makeTestImage(width: 64, height: 64)
        let frameBytes = sample.bytesPerRow * sample.height
        let delays = Array(repeating: 0.05, count: 5)
        let requested = RequestLog()
        let decoder = GIFSerialDecoder(
            loader: { _, _ in GIFPreparedSource(delays: delays) },
            frameDecoder: { _, index, isCancelled in
                requested.append(index)
                return isCancelled() ? nil : makeTestImage(width: 64, height: 64)
            }
        )
        let controller = GIFPlaybackController(
            decoder: decoder,
            configuration: .init(prefetchCount: 3, maxCachedBytes: frameBytes * 2)
        )
        var displayedCount = 0
        controller.onFrame = { _ in displayedCount += 1 }
        controller.load(url: URL(fileURLWithPath: "/tmp/bytes.gif"))
        await waitUntil {
            controller.cachedFrameCount == 2
                && controller.inFlightFrameCount == 0
                && displayedCount == 1
        }
        XCTAssertEqual(requested.values, [0, 1, 2, 3])
        XCTAssertEqual(controller.cachedFrameCount, 2)
        XCTAssertLessThanOrEqual(controller.cachedPixelBytes, frameBytes * 2)
    }

    @MainActor func testAdvancingPastBlockedFrameCancelsStaleDecodes() async throws {
        let delays = Array(repeating: 0.05, count: 10)
        let requested = RequestLog()
        let cancellationSeen = LockedFlag(false)
        let frameOneStarted = expectation(description: "frame 1 started")
        let releaseFrameOne = DispatchSemaphore(value: 0)
        let decoder = GIFSerialDecoder(
            loader: { _, _ in GIFPreparedSource(delays: delays) },
            frameDecoder: { _, index, isCancelled in
                requested.append(index)
                if index == 1 {
                    frameOneStarted.fulfill()
                    _ = releaseFrameOne.wait(timeout: .now() + 3)
                    cancellationSeen.set(isCancelled())
                    return isCancelled() ? nil : makeTestImage(width: 2)
                }
                return isCancelled() ? nil : makeTestImage(width: index + 1)
            }
        )
        let controller = GIFPlaybackController(
            decoder: decoder,
            configuration: .init(prefetchCount: 3, maxCachedBytes: 1_000_000)
        )
        var displayed: [Int] = []
        controller.onFrame = { displayed.append($0.width - 1) }
        controller.load(url: URL(fileURLWithPath: "/tmp/cancel.gif"))
        await waitUntil { displayed == [0] }
        await fulfillment(of: [frameOneStarted], timeout: 2)

        controller.advance(by: 0.21)
        XCTAssertEqual(controller.index, 4)
        releaseFrameOne.signal()
        await waitUntil { displayed.contains(4) }
        XCTAssertEqual(displayed, [0, 4])
        XCTAssertFalse(requested.values.dropFirst(2).contains(2))
        XCTAssertFalse(requested.values.dropFirst(2).contains(3))
        XCTAssertTrue(cancellationSeen.get())
    }

    @MainActor func testPauseCancelsWorkAndResumeReusesPreparedMetadata() async throws {
        let delays = [0.05, 0.05, 0.05, 0.05]
        let loadCount = LockedCounter()
        let requested = RequestLog()
        let blockFirstFrameOne = LockedFlag(true)
        let frameOneStarted = expectation(description: "frame 1 started")
        let frameOneFinished = expectation(description: "frame 1 returned")
        let releaseFrameOne = DispatchSemaphore(value: 0)
        let decoder = GIFSerialDecoder(
            loader: { _, _ in
                loadCount.increment()
                return GIFPreparedSource(delays: delays)
            },
            frameDecoder: { _, index, isCancelled in
                requested.append(index)
                if index == 1, blockFirstFrameOne.take() {
                    frameOneStarted.fulfill()
                    _ = releaseFrameOne.wait(timeout: .now() + 3)
                    frameOneFinished.fulfill()
                }
                return isCancelled() ? nil : makeTestImage(width: index + 1)
            }
        )
        let controller = GIFPlaybackController(
            decoder: decoder,
            configuration: .init(prefetchCount: 3, maxCachedBytes: 1_000_000)
        )
        var displayed: [Int] = []
        controller.onFrame = { displayed.append($0.width - 1) }
        controller.load(url: URL(fileURLWithPath: "/tmp/lifecycle.gif"))
        await fulfillment(of: [frameOneStarted], timeout: 2)
        XCTAssertEqual(displayed, [0])

        controller.pause()
        XCTAssertEqual(controller.inFlightFrameCount, 0)
        XCTAssertEqual(controller.cachedFrameCount, 0)
        releaseFrameOne.signal()
        await fulfillment(of: [frameOneFinished], timeout: 2)
        await Task.yield()
        XCTAssertEqual(displayed, [0])

        controller.resume()
        await waitUntil { controller.cachedFrameCount == 3 && controller.inFlightFrameCount == 0 }
        XCTAssertEqual(loadCount.value, 1)
        XCTAssertEqual(displayed, [0])
        controller.advance(by: 0.06)
        XCTAssertEqual(controller.index, 1)
        XCTAssertEqual(displayed, [0, 1])
    }

    @MainActor func testPauseDuringMetadataCancelsLoadAndResumeStartsFreshLoad() async throws {
        let delays = [0.05, 0.05]
        let loadCount = LockedCounter()
        let firstLoad = LockedFlag(true)
        let loadStarted = expectation(description: "first metadata load started")
        let firstLoadReturned = expectation(description: "first metadata load returned")
        let secondLoad = expectation(description: "second metadata load")
        let releaseFirstLoad = DispatchSemaphore(value: 0)
        let decoder = GIFSerialDecoder(
            loader: { _, _ in
                loadCount.increment()
                if firstLoad.take() {
                    loadStarted.fulfill()
                    _ = releaseFirstLoad.wait(timeout: .now() + 3)
                    firstLoadReturned.fulfill()
                    return GIFPreparedSource(delays: delays)
                }
                secondLoad.fulfill()
                return GIFPreparedSource(delays: delays)
            },
            frameDecoder: { _, index, isCancelled in
                isCancelled() ? nil : makeTestImage(width: index + 1)
            }
        )
        let controller = GIFPlaybackController(
            decoder: decoder,
            configuration: .init(prefetchCount: 0, maxCachedBytes: 0)
        )
        var displayed: [Int] = []
        controller.onFrame = { displayed.append($0.width - 1) }
        controller.load(url: URL(fileURLWithPath: "/tmp/metadata-cancel.gif"))
        await fulfillment(of: [loadStarted], timeout: 2)
        controller.pause()
        releaseFirstLoad.signal()
        await fulfillment(of: [firstLoadReturned], timeout: 2)
        await Task.yield()
        XCTAssertTrue(displayed.isEmpty)

        controller.resume()
        await fulfillment(of: [secondLoad], timeout: 2)
        await waitUntil { displayed == [0] }
        XCTAssertEqual(loadCount.value, 2)
    }

    @MainActor func testViewStopCancelsPendingFrameAndLeavesImageEmpty() async throws {
        let frameStarted = expectation(description: "frame started")
        let frameFinished = expectation(description: "frame returned")
        let releaseFrame = DispatchSemaphore(value: 0)
        let decoder = GIFSerialDecoder(
            loader: { _, _ in GIFPreparedSource(delays: [0.05, 0.05]) },
            frameDecoder: { _, index, isCancelled in
                if index == 0 {
                    frameStarted.fulfill()
                    _ = releaseFrame.wait(timeout: .now() + 3)
                    frameFinished.fulfill()
                }
                return isCancelled() ? nil : makeTestImage(width: index + 1)
            }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        let view = GIFPlaybackView(decoder: decoder)
        window.addSubview(view)
        XCTAssertNotNil(view.window)
        view.load(URL(fileURLWithPath: "/tmp/view-lifecycle.gif"))
        await fulfillment(of: [frameStarted], timeout: 2)
        view.stop()
        releaseFrame.signal()
        await fulfillment(of: [frameFinished], timeout: 2)
        await Task.yield()
        XCTAssertNil(view.image)
        view.removeFromSuperview()
        window.isHidden = true
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Timed out waiting for GIF playback state")
    }
}

private final class SerialProbe {
    private let lock = NSLock()
    private var active = 0
    private var maxActive = 0
    private var events: [String] = []
    private var ranOnMain = false

    func begin(_ event: String) {
        let isMain = Thread.isMainThread
        lock.lock()
        active += 1
        maxActive = max(maxActive, active)
        events.append("start:\(event)")
        ranOnMain = ranOnMain || isMain
        lock.unlock()
    }

    func end(_ event: String) {
        lock.lock()
        active -= 1
        events.append("end:\(event)")
        lock.unlock()
    }

    func snapshot() -> (maxActive: Int, events: [String], ranOnMain: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (maxActive, events, ranOnMain)
    }
}

private final class RequestLog {
    private let lock = NSLock()
    private var storage: [Int] = []

    func append(_ index: Int) {
        lock.lock()
        storage.append(index)
        lock.unlock()
    }

    var values: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class LockedFlag {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) { self.value = value }

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value = false
        return current
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedCounter {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private func makeTestImage(width: Int, height: Int = 1, shade: CGFloat = 0.5) -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(red: shade, green: 0.25, blue: 0.75, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

private func makeGIF(delays: [Double], in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent("\(UUID().uuidString).gif")
    let destination = try XCTUnwrap(
        CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, delays.count, nil)
    )
    let loopProperties: [CFString: Any] = [kCGImagePropertyGIFLoopCount: 0]
    CGImageDestinationSetProperties(
        destination,
        [kCGImagePropertyGIFDictionary: loopProperties] as CFDictionary
    )
    for (index, delay) in delays.enumerated() {
        let shade = CGFloat(index + 1) / CGFloat(delays.count + 1)
        let frame = makeTestImage(width: 8, height: 8, shade: shade)
        let gifProperties: [CFString: Any] = [kCGImagePropertyGIFDelayTime: delay]
        CGImageDestinationAddImage(
            destination,
            frame,
            [kCGImagePropertyGIFDictionary: gifProperties] as CFDictionary
        )
    }
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return url
}
