import XCTest
@testable import Vimemo

final class TimelineFinderTests: XCTestCase {
    func testTwoHourJumpAndSubframeDrag() {
        var state = TimelineFinderState(duration: 7200, frameRate: 30, clip: Clip(), start: 5400)
        XCTAssertEqual(state.time, 5400)
        XCTAssertEqual(state.viewport.visibleDuration, 12)
        for _ in 0..<100 { state.drag(dx: -0.1, width: 360, gain: 0.1) }
        XCTAssertEqual(state.time, 5400 + 1.0 / 30, accuracy: 0.00001)
        state.drag(dx: 1, width: 360, gain: 1)
        XCTAssertEqual(state.time, 5400)
    }

    func testPinchKeepsFrameUnderMovingFingers() {
        let original = TimelineFinderState(duration: 7200, frameRate: 24, clip: Clip(), start: 3600)
        var cursor = original
        cursor.pinch(from: original, scale: 3, origin: 270, x: 225, width: 360)
        XCTAssertEqual(cursor.viewport.visibleDuration, 4)
        XCTAssertEqual(cursor.offset(3603, width: 360), 225, accuracy: 0.001)
        XCTAssertEqual(original.time, 3600)
    }

    func testTailPreservesIdentityPhotoAndRelativeCover() {
        let clip = Clip(start: 40, end: 44.25, cover: 41.75, coverPhotoFilename: "cover.jpg")
        var cursor = TimelineFinderState(duration: 180.01, frameRate: 30, clip: clip, start: 180)
        let moved = cursor.moved(clip)
        XCTAssertEqual(moved.id, clip.id)
        XCTAssertEqual(moved.coverPhotoFilename, clip.coverPhotoFilename)
        XCTAssertEqual(moved.duration, clip.duration, accuracy: 0.00001)
        XCTAssertEqual(moved.cover - moved.start, 1.75, accuracy: 0.00001)
        XCTAssertEqual(moved.end, 180.01, accuracy: 0.00001)
        cursor.seek(-100)
        XCTAssertEqual(cursor.time, 0)
        XCTAssertEqual(clip.start, 40)
    }
}
