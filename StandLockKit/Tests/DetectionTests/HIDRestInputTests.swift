import CoreGraphics
import Foundation
import Testing
@testable import Detection

struct HIDRestInputTests {
    private let start = Date(timeIntervalSinceReferenceDate: 10_000)

    @Test(arguments: [299.99, 300.0, 300.01])
    func preservesFirstInputAcrossMultipleSampledTypes(seconds: TimeInterval) {
        let first = start + seconds
        let later = start + 300.25
        let polledAt = first - 0.05
        var hid = HIDRestInput()
        var recognition = RestInputRecognition()
        _ = hid.consume([
            .mouseMoved: sample(at: polledAt, count: UInt32.max, input: start...start),
            .keyDown: sample(at: polledAt, count: 10, input: start...start),
        ])

        let changes = hid.consume([
            .mouseMoved: sample(at: later, count: 0, input: first...first),
            .keyDown: sample(at: later, count: 11, input: later...later),
        ])
        let pending = replay(changes, through: &recognition)
        #expect(pending == [.candidate(at: first, expiresAt: first + RestInputRecognition.confirmationWindow)])
        #expect(recognition.flush(at: later + 1) == [.returned(at: first), .returned(at: later)])
    }

    @Test(arguments: [false, true])
    func skipsTapDuplicatesAndBoundsTheFirstOfMultipleEvents(keyTimestampLags: Bool) {
        let poll = start + 299.98
        let tappedAt = start + 300
        let latest = start + 300.02
        var hid = HIDRestInput()
        let initial = sample(at: poll, count: 10, input: start...start)
        _ = hid.consume([.keyDown: initial, .mouseMoved: initial])
        hid.recordTap(type: .keyDown, at: tappedAt)

        let keyTimestamp = keyTimestampLags ? start : tappedAt
        let changes = hid.consume([
            .keyDown: sample(at: latest, count: 11, input: keyTimestamp...keyTimestamp),
            .mouseMoved: sample(at: latest, count: 12, input: latest...latest),
        ], tapIsActive: true)
        var recognition = RestInputRecognition()
        let pending = replay(changes, through: &recognition)
        #expect(pending == [.candidate(at: poll, expiresAt: latest + RestInputRecognition.confirmationWindow)])
        #expect(recognition.flush(at: latest + 1) == [.estimatedReturn(earliest: poll, latest: latest)])
        #expect(hid.consume([
            .keyDown: sample(at: latest + 1, count: 11, input: tappedAt...tappedAt),
            .mouseMoved: sample(at: latest + 1, count: 12, input: latest...latest),
        ]).isEmpty)
    }

    @Test(arguments: [CGEventType.keyDown, .mouseMoved])
    func countsLocalInputWhenTheSystemTimestampLagsTheCounter(type: CGEventType) {
        let previousPoll = start + 900
        let currentPoll = previousPoll + 0.2
        let staleTimestamp = currentPoll - 0.6
        let count: UInt32 = type == .keyDown ? 11 : 30
        var hid = HIDRestInput()
        var recognition = RestInputRecognition()
        _ = hid.consume([type: sample(at: previousPoll, count: 10, input: start...start)])

        let changes = hid.consume([type: sample(at: currentPoll, count: count, input: staleTimestamp...staleTimestamp)])

        #expect(replay(changes, through: &recognition) == [
            .candidate(at: previousPoll, expiresAt: currentPoll + RestInputRecognition.confirmationWindow)
        ])
        #expect(recognition.flush(at: currentPoll + 1) == [
            .estimatedReturn(earliest: previousPoll, latest: currentPoll)
        ])
    }

    @Test(arguments: [CGEventType.keyDown, .mouseMoved])
    func anActiveTapKeepsItsPreciseVerdictWhenTheCounterTimestampLags(type: CGEventType) {
        let previousPoll = start + 900
        let currentPoll = previousPoll + 0.2
        let inputAt = previousPoll + 0.1
        let staleTimestamp = currentPoll - 0.6
        let isIntentional = type == .keyDown
        var hid = HIDRestInput()
        var recognition = RestInputRecognition()
        _ = hid.consume([type: sample(at: previousPoll, count: 10, input: start...start)], tapIsActive: true)

        let measurements = hid.consume([type: sample(at: currentPoll, count: 11, input: staleTimestamp...staleTimestamp)],
                                       tapIsActive: true)
        _ = replay(measurements, through: &recognition)
        hid.recordTap(type: type, at: inputAt)
        _ = recognition.observe(earliest: inputAt, latest: inputAt, isIntentional: isIntentional)

        let outcome: RestInputEvent = isIntentional ? .returned(at: inputAt) : .rejected(at: inputAt)
        #expect(recognition.flush(at: currentPoll + 1) == [outcome])
    }

    private func sample(at date: Date, count: UInt32, input: ClosedRange<Date>) -> HIDRestInput.Sample {
        .init(date: date, count: count, lastInput: input)
    }

    private func replay(_ samples: [HIDRestInput.Measurement], through recognition: inout RestInputRecognition) -> [RestInputEvent] {
        samples.flatMap {
            recognition.observe(earliest: $0.bounds.lowerBound, latest: $0.bounds.upperBound,
                                isIntentional: $0.isIntentional)
        }
    }
}
