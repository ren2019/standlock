import CoreGraphics
import Foundation

struct HIDRestInput {
    struct Sample {
        let date: Date
        let count: UInt32
        let lastInput: ClosedRange<Date>
    }

    struct Measurement {
        let bounds: ClosedRange<Date>
        let isIntentional: Bool
    }

    private struct TappedInput {
        var count: UInt32
        var latest: Date
    }

    private struct Change {
        let type: CGEventType
        let bounds: ClosedRange<Date>
        let count: UInt32
    }

    private static let timestampTolerance: TimeInterval = 0.001
    private(set) var samples: [CGEventType: Sample] = [:]
    private var tappedInputs: [CGEventType: TappedInput] = [:]

    mutating func recordTap(type: CGEventType, at date: Date) {
        var tapped = tappedInputs[type, default: TappedInput(count: 0, latest: date)]
        tapped.count &+= 1
        tapped.latest = max(tapped.latest, date)
        tappedInputs[type] = tapped
    }

    mutating func consume(_ next: [CGEventType: Sample], tapIsActive: Bool = false) -> [Measurement] {
        let previous = samples
        samples = next
        let changes = next.compactMap { type, current -> Change? in
            guard let old = previous[type], current.count != old.count, old.date <= current.date else { return nil }
            let count = current.count &- old.count
            let inputBounds: ClosedRange<Date>
            if current.lastInput.upperBound >= old.date {
                inputBounds = current.lastInput
            } else {
                guard !tapIsActive else { return nil }
                inputBounds = old.date...current.date
            }
            let tapped = tappedInputs.removeValue(forKey: type)
            if let tapped, count <= tapped.count,
               inputBounds.lowerBound.addingTimeInterval(-Self.timestampTolerance) <= tapped.latest,
               tapped.latest <= inputBounds.upperBound.addingTimeInterval(Self.timestampTolerance) {
                return nil
            }
            let earliest = count == 1 ? max(old.date, inputBounds.lowerBound) : old.date
            return Change(type: type, bounds: earliest...inputBounds.upperBound, count: count)
        }
        guard let earliest = changes.map(\.bounds.lowerBound).min(),
              let latest = changes.map(\.bounds.upperBound).min() else { return [] }
        let intentional = changes.contains { $0.type != .mouseMoved || $0.count > 1 } || changes.count > 1
        var measurements = [Measurement(bounds: earliest...latest, isIntentional: intentional)]
        if let last = changes.map(\.bounds.upperBound).max(), last > latest {
            measurements.append(Measurement(bounds: last...last, isIntentional: intentional))
        }
        return measurements
    }
}
