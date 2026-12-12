import XCTest
@testable import Lenotch

final class AssistantPauseDetectorTests: XCTestCase {
    private let sampleRate = 16_000
    private let frame = 4_096

    func testSilenceAndAmbiguousAudioBeforeSpeechNeverAutoSend() {
        var detector = AssistantPauseDetector(duration: 2, sampleRate: sampleRate)
        detector.observe(probability: 0.4, sampleCount: frame)
        for _ in 0..<40 { detector.observe(probability: 0, sampleCount: frame) }
        XCTAssertFalse(detector.hasElapsed)
    }

    func testPauseEndsOnlyAfterConfiguredAudioDuration() {
        for (duration, frames) in [(1.0, 4), (2.0, 8), (3.5, 14), (5.0, 20)] {
            var detector = AssistantPauseDetector(duration: duration, sampleRate: sampleRate)
            detector.observe(probability: 0.9, sampleCount: frame)
            for _ in 0..<(frames - 1) { detector.observe(probability: 0.1, sampleCount: frame) }
            XCTAssertFalse(detector.hasElapsed, "Should not send before \(duration) seconds")
            detector.observe(probability: 0.1, sampleCount: frame)
            XCTAssertTrue(detector.hasElapsed, "Should send after \(duration) seconds")
        }
    }

    func testSpeechResumingDuringAShortPauseRestartsTheClock() {
        var detector = AssistantPauseDetector(duration: 2, sampleRate: sampleRate)
        detector.observe(probability: 0.9, sampleCount: frame)
        for _ in 0..<7 { detector.observe(probability: 0.1, sampleCount: frame) }
        XCTAssertFalse(detector.hasElapsed)
        detector.observe(probability: 0.8, sampleCount: frame)
        for _ in 0..<7 { detector.observe(probability: 0.1, sampleCount: frame) }
        XCTAssertFalse(detector.hasElapsed)
        detector.observe(probability: 0.1, sampleCount: frame)
        XCTAssertTrue(detector.hasElapsed)
    }

    func testQueuedSpeechClearsAnElapsedPauseBeforeAutoSend() {
        var detector = AssistantPauseDetector(duration: 1, sampleRate: sampleRate)
        detector.observe(probability: 0.9, sampleCount: frame)
        for _ in 0..<4 { detector.observe(probability: 0.1, sampleCount: frame) }
        XCTAssertTrue(detector.hasElapsed)
        detector.observe(probability: 0.4, sampleCount: frame)
        XCTAssertFalse(detector.hasElapsed)
    }
}
