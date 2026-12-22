import XCTest
@testable import ClippyMac

final class QuickWinTests: XCTestCase {
    func testUpdateVersionComparison() {
        XCTAssertTrue(UpdateCheck.isNewer("v0.4.0", than: "0.3.0"))
        XCTAssertTrue(UpdateCheck.isNewer("0.10.0", than: "0.9.9"))
        XCTAssertTrue(UpdateCheck.isNewer("0.3.0.1", than: "0.3"))
        XCTAssertFalse(UpdateCheck.isNewer("v0.3.0", than: "0.3.0"))
        XCTAssertFalse(UpdateCheck.isNewer("0.3", than: "0.3.0"))
        XCTAssertFalse(UpdateCheck.isNewer("0.2.9", than: "0.3.0"))
        XCTAssertFalse(UpdateCheck.isNewer("nightly", than: "0.3.0"))
    }

    func testWhisperModelFollowsLanguage() {
        XCTAssertEqual(SpeechLanguage.whisperCode(""), "en")
        XCTAssertEqual(SpeechLanguage.whisperVariant(""), "base.en")
        XCTAssertEqual(SpeechLanguage.whisperVariant("en-GB"), "base.en")
        XCTAssertEqual(SpeechLanguage.whisperCode("pt-BR"), "pt")
        XCTAssertEqual(SpeechLanguage.whisperVariant("pt-BR"), "base")
    }

    func testReportLeavesOutWhatTheUserSaidOrDid() {
        let log = """
        {"appName":"Bank","detail":"typed hunter2","durationMs":12,"kind":"action","status":"ok","summary":"type hunter2","timestamp":"2026-12-22T10:00:00Z"}
        not json hunter2
        """
        XCTAssertEqual(
            DiagnosticReport.recentActivity(fromLog: log),
            ["2026-12-22T10:00:00Z action ok 12 ms"]
        )
    }

    func testMissingMicrophoneFallsBackToDefault() {
        XCTAssertNil(MicrophoneInput.deviceID(forUID: "no-such-microphone"))
    }
}
