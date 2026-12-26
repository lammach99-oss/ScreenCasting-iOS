import UIKit
import XCTest
@testable import iPadCasting

final class IPhoneDirectTouchTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)

    func testPortraitIgnoresOutsideStartAndIncludesExactEdges() {
        var touch = IPhoneTouch()
        let video = CGSize(width: 100, height: 200)
        let rect = IPhoneTouch.visibleRect(video: video, bounds: bounds)
        XCTAssertEqual(rect, CGRect(x: 100, y: 0, width: 200, height: 400))
        XCTAssertNil(touch.event(.down, at: CGPoint(x: 99, y: 0), in: bounds, video: video))
        XCTAssertNil(touch.event(.move, at: CGPoint(x: 110, y: 0), in: bounds, video: video))
        XCTAssertNil(touch.event(.up, at: CGPoint(x: 110, y: 0), in: bounds, video: video))
        XCTAssertEqual(touch.event(.down, at: CGPoint(x: 100, y: 0), in: bounds, video: video),
                       .init(phase: .down, x: 0, y: 0))
        XCTAssertEqual(touch.event(.up, at: CGPoint(x: 300, y: 400), in: bounds, video: video),
                       .init(phase: .up, x: 65535, y: 65535))
    }

    func testWidePictureUsesDirectCoordinates() {
        let video = CGSize(width: 200, height: 100)
        XCTAssertEqual(IPhoneTouch.mapped(.down, at: CGPoint(x: 40, y: 260), in: bounds,
                                          quarterTurns: 0, video: video),
                       .init(phase: .down, x: 6554, y: 52428))
    }

    @MainActor func testAsymmetricCornersFollowAllFourClockwiseTurns() throws {
        let area = CGRect(x: 10, y: 20, width: 600, height: 400)
        let video = CGSize(width: 100, height: 200)
        let window = UIWindow(frame: area)
        let display = try IPhoneTestVideo.display(in: window)
        defer { display.reset(); display.removeFromSuperview() }
        display.bounds = area
        display.setNeedsLayout()
        display.layoutIfNeeded()
        let picture = try XCTUnwrap(display.subviews.first)
        var events: [IPhoneTouch.Event] = []
        display.onTouch = { events.append($0) }
        let nearTopLeft = [CGPoint(x: 230, y: 100), CGPoint(x: 490, y: 100),
                           CGPoint(x: 390, y: 340), CGPoint(x: 130, y: 340)]
        let nearBottomRight = [CGPoint(x: 370, y: 400), CGPoint(x: 40, y: 310),
                               CGPoint(x: 250, y: 40), CGPoint(x: 580, y: 130)]
        for turn in 0..<4 {
            XCTAssertEqual(IPhoneTouch.mapped(.down, at: nearTopLeft[turn], in: area,
                                              quarterTurns: turn, video: video),
                           .init(phase: .down, x: 6554, y: 13107))
            XCTAssertEqual(IPhoneTouch.mapped(.down, at: nearBottomRight[turn], in: area,
                                              quarterTurns: turn, video: video),
                           .init(phase: .down, x: 52428, y: 62258))
            XCTAssertNil(IPhoneTouch.mapped(.down, at: area.origin, in: area,
                                            quarterTurns: turn, video: video))

            // Exercise the UIKit conversion used by UITouch as well as the pure inverse.
            events.removeAll()
            display.send(.down, at: picture.convert(nearTopLeft[turn], from: display), video: video)
            display.send(.up, at: picture.convert(nearBottomRight[turn], from: display), video: video)
            XCTAssertEqual(events, [.init(phase: .down, x: 6554, y: 13107),
                                    .init(phase: .up, x: 52428, y: 62258)])
            display.rotate(reduceMotion: true)
        }
        XCTAssertEqual(display.quarterTurns, 0)
    }

    @MainActor func testRotationCancelsHeldTouchOnceAndResetRestoresOriginalLayout() throws {
        let window = UIWindow(frame: bounds)
        let display = try IPhoneTestVideo.display(in: window)
        defer { display.removeFromSuperview() }
        var events: [IPhoneTouch.Event] = []
        display.onTouch = { events.append($0) }
        display.send(.down, at: CGPoint(x: 40, y: 320), video: bounds.size)
        display.rotate(reduceMotion: true)
        XCTAssertEqual(display.quarterTurns, 1)
        display.rotate(reduceMotion: true)
        XCTAssertEqual(events, [.init(phase: .down, x: 6554, y: 52428),
                                .init(phase: .cancel, x: 6554, y: 52428)])
        display.reset()
        XCTAssertEqual(display.quarterTurns, 0)
    }

    func testPortraitClampsDragAndCancelsOnlyOnce() {
        var touch = IPhoneTouch()
        let video = CGSize(width: 100, height: 200)
        XCTAssertEqual(touch.event(.down, at: CGPoint(x: 200, y: 200), in: bounds, video: video),
                       .init(phase: .down, x: 32768, y: 32768))
        XCTAssertNil(touch.event(.down, at: CGPoint(x: 1, y: 110), in: bounds, video: video))
        XCTAssertEqual(touch.event(.move, at: CGPoint(x: -30, y: 450), in: bounds, video: video),
                       .init(phase: .move, x: 0, y: 65535))
        XCTAssertEqual(touch.cancel(), .init(phase: .cancel, x: 0, y: 65535))
        XCTAssertNil(touch.cancel())
        XCTAssertNil(touch.event(.up, at: .zero, in: bounds, video: video))
    }
}
