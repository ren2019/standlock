import Foundation
import Testing
@testable import Detection

struct RestInputRecognitionTests {
    private let start = Date(timeIntervalSinceReferenceDate: 10_000)

    @Test(arguments: [299.99, 300.0, 300.01])
    func confirmationPreservesFirstSample(first: TimeInterval) {
        var input = RestInputRecognition()
        let firstAt = start.addingTimeInterval(first)
        let keyAt = start.addingTimeInterval(300.25)
        let deadline = firstAt.addingTimeInterval(RestInputRecognition.confirmationWindow)

        #expect(input.observe(earliest: firstAt, latest: firstAt, isIntentional: false) ==
                [.candidate(at: firstAt, expiresAt: deadline)])
        #expect(input.observe(earliest: keyAt, latest: keyAt, isIntentional: true).isEmpty)
        #expect(input.flush(at: keyAt).isEmpty)
        #expect(input.flush(at: deadline) == [.returned(at: firstAt), .returned(at: keyAt)])
    }

    @Test
    func isolatedMouseMotionExpiresWithoutReturn() {
        var input = RestInputRecognition()
        _ = input.observe(earliest: start, latest: start, isIntentional: false)
        #expect(input.flush(at: start.addingTimeInterval(1)) == [.rejected(at: start)])
        #expect(input.flush(at: start.addingTimeInterval(2)).isEmpty)
    }

    @Test
    func multipleEventsBetweenPollsKeepTheirTimeBounds() {
        var input = RestInputRecognition()
        let latest = start.addingTimeInterval(0.2)
        let deadline = latest.addingTimeInterval(RestInputRecognition.confirmationWindow)
        #expect(input.observe(earliest: start, latest: latest, isIntentional: true) ==
                [.candidate(at: start, expiresAt: deadline)])
        #expect(input.flush(at: deadline) == [.estimatedReturn(earliest: start, latest: latest)])
    }

    @Test
    func fallbackCanFindAnEarlierCandidateBeforeVerdict() {
        var input = RestInputRecognition()
        let firstTap = start.addingTimeInterval(0.2)
        let deadline = firstTap.addingTimeInterval(RestInputRecognition.confirmationWindow)
        _ = input.observe(earliest: firstTap, latest: firstTap, isIntentional: true)

        let latestHIDTime = start.addingTimeInterval(0.1)
        #expect(input.observe(earliest: start, latest: latestHIDTime, isIntentional: true) ==
                [.candidate(at: start, expiresAt: deadline)])
        #expect(input.flush(at: deadline) ==
                [.estimatedReturn(earliest: start, latest: latestHIDTime), .returned(at: firstTap)])
    }
}
