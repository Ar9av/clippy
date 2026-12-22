import ClippyCore
import XCTest
@testable import ClippyMac

final class InterruptionTests: XCTestCase {
    func testOnlyABareStopStops() {
        for said in ["Stop.", "stop, stop, stop!", "Hey Clippy, stop", "Rocky stop please", "Never mind.", "Arrête !", "停止"] {
            XCTAssertTrue(StopPhrase.matches(said, characterName: "Rocky"), said)
        }
        for said in ["stop the music", "scroll down", "don't stop", "cancel my meeting", "", "Clippy"] {
            XCTAssertFalse(StopPhrase.matches(said, characterName: "Rocky"), said)
        }
    }

    func testBargeInIgnoresClippysOwnVoice() {
        var detector = BargeInDetector()
        // Speech: loud syllables, quiet gaps, for ten seconds.
        for i in 0..<250 {
            XCTAssertFalse(detector.feed(i % 8 < 5 ? -28 + Double(i % 3) : -60))
        }
        XCTAssertFalse(detector.feed(-15))
        XCTAssertFalse(detector.feed(-15))
        XCTAssertTrue(detector.feed(-15))
    }

    func testBargeInWithHeadphonesIgnoresAQuietRoom() {
        var detector = BargeInDetector()
        for _ in 0..<100 { XCTAssertFalse(detector.feed(-65)) }
        for _ in 0..<10 { XCTAssertFalse(detector.feed(-50)) }
    }

    func testASoftLastWordIsNotQuiet() {
        func frame(_ db: Double) -> [Float] { [Float](repeating: Float(pow(10, db / 20)), count: 640) }
        let vad = EnergyVAD()
        for _ in 0..<20 { _ = vad.feed(frame(-60)) }
        for _ in 0..<10 { _ = vad.feed(frame(-20)) }
        XCTAssertEqual(vad.quietFrames, 0)
        for _ in 0..<6 { _ = vad.feed(frame(-60)) }
        XCTAssertEqual(vad.quietFrames, 6)
        _ = vad.feed(frame(-50)) // below the speech threshold, but not the room
        XCTAssertEqual(vad.quietFrames, 0)
        for _ in 0..<5 { _ = vad.feed(frame(-60)) }
        guard case .utteranceComplete = vad.feed(frame(-60)) else { return XCTFail("still open") }
        XCTAssertTrue(vad.endedQuietly)
    }

    func testCachedFrameIsOnlyReusedForItsOwnScope() {
        func frame(_ scope: String?) -> ContinuousScreenStream.CapturedFrame {
            .init(jpegData: Data(), pixelSize: .zero, displayFrame: .zero, timestamp: 100, changedRect: nil, scope: scope)
        }
        XCTAssertTrue(ContinuousScreenStream.canReuse(frame(nil), scope: nil, now: 101))
        XCTAssertTrue(ContinuousScreenStream.canReuse(frame("a"), scope: "a", now: 101))
        XCTAssertFalse(ContinuousScreenStream.canReuse(frame(nil), scope: "a", now: 101))
        XCTAssertFalse(ContinuousScreenStream.canReuse(frame("b"), scope: "a", now: 101))
        XCTAssertFalse(ContinuousScreenStream.canReuse(frame("a"), scope: "a", now: 104))
    }

    func testActionPanelNeverCoversItsTarget() {
        let screen = CGRect(x: -1000, y: 200, width: 1000, height: 700)
        let size = CGSize(width: 270, height: 130)
        for x in stride(from: -1000.0, through: -40, by: 40) {
            for y in stride(from: 200.0, through: 860, by: 40) {
                let target = CGRect(x: x, y: y, width: 40, height: 40)
                let panel = ActionPanelController.placement(size: size, beside: target, in: screen)
                XCTAssertFalse(panel.intersects(target), "\(target)")
                XCTAssertTrue(screen.contains(panel), "\(target)")
            }
        }
        XCTAssertTrue(screen.contains(ActionPanelController.placement(size: size, beside: nil, in: screen)))
    }

    func testTargetRectScalesToTheDisplay() {
        let rect = FastCommandExecutor.targetRect(
            for: .click(x: 100, y: 50, button: .left, count: 1),
            table: nil,
            frameSize: CGSize(width: 500, height: 250),
            displayFrame: CGRect(x: 1000, y: -300, width: 1000, height: 500)
        )
        XCTAssertEqual(rect.map { CGPoint(x: $0.midX, y: $0.midY) }, CGPoint(x: 1200, y: -200))
        XCTAssertNil(FastCommandExecutor.targetRect(
            for: .press(chord: "cmd+w"), table: nil, frameSize: .zero, displayFrame: .zero
        ))
    }
}
