import CoreGraphics
import Foundation

/// Observes only input timing. A passive tap preserves event order. When Input Monitoring
/// is unavailable, the HID counters bound the first event that could have occurred.
@MainActor
public final class RestInputMonitor {
    public nonisolated static let maximumDeliveryDelay: TimeInterval = 0.25
    private static let pollInterval: TimeInterval = 0.2
    private static let maximumPollGap: TimeInterval = 2
    private static let timestampTolerance: TimeInterval = 0.001
    private static let eventTypes: [CGEventType] = [
        .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]

    private struct Sample {
        let date: Date
        let count: UInt32
        let lastInput: ClosedRange<Date>
    }

    private struct TappedInput {
        var count: UInt32
        var latest: Date
    }

    private var receive: ((RestInputEvent) -> Void)?
    private var timer: Timer?
    private var verdict: Timer?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var samples: [CGEventType: Sample] = [:]
    private var lastPoll: Date?
    private var tappedInputs: [CGEventType: TappedInput] = [:]
    private var recognition = RestInputRecognition()
    private var nextTapCheck = Date.distantPast

    public init() {}

    public func start(_ receive: @escaping (RestInputEvent) -> Void) {
        stop()
        self.receive = receive
        poll()
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func flushBoundary() {
        guard receive != nil else { return }
        poll()
        flushVerdict(at: Date())
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        receive = nil
        resetObservation()
        removeTap()
        nextTapCheck = .distantPast
    }

    private func resetObservation() {
        verdict?.invalidate()
        verdict = nil
        recognition = RestInputRecognition()
        samples = [:]
        lastPoll = nil
        tappedInputs = [:]
    }

    private func installTap() {
        guard CGPreflightListenEventAccess() else { return }
        let mask = Self.eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: restInputTapCallback, userInfo: context
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else { return }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func removeTap() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        source = nil
        tap = nil
    }

    fileprivate func handle(type: CGEventType, timestamp: UInt64, sourceProcess: Int64, isIntentional: Bool) {
        let now = Date()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            receive?(.unavailable(at: lastPoll ?? now))
            resetObservation()
            removeTap()
            return
        }
        guard lastPoll != nil, sourceProcess == 0 else { return }
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard timestamp > 0, uptime >= timestamp else { return }
        let at = now.addingTimeInterval(-Double(uptime - timestamp) / 1_000_000_000)
        var tapped = tappedInputs[type, default: TappedInput(count: 0, latest: at)]
        tapped.count &+= 1
        tapped.latest = max(tapped.latest, at)
        tappedInputs[type] = tapped
        publish(earliest: at, latest: at, isIntentional: isIntentional)
    }

    private func poll() {
        let now = Date()
        if let lastPoll, !(0...Self.maximumPollGap).contains(now.timeIntervalSince(lastPoll)) {
            receive?(.unavailable(at: lastPoll))
            resetObservation()
        }
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            receive?(.unavailable(at: lastPoll ?? now))
            resetObservation()
            removeTap()
        }
        if now >= nextTapCheck {
            nextTapCheck = now.addingTimeInterval(10)
            if tap == nil { installTap() }
        }

        let previous = samples
        for type in Self.eventTypes {
            let sampledAt = Date()
            let count = CGEventSource.counterForEventType(.hidSystemState, eventType: type)
            if let old = previous[type], old.count == count {
                samples[type] = Sample(date: sampledAt, count: count, lastInput: old.lastInput)
                continue
            }
            let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
            let finishedAt = max(sampledAt, Date())
            guard idle.isFinite, idle >= 0 else {
                if let lastPoll { receive?(.unavailable(at: lastPoll)) }
                resetObservation()
                return
            }
            guard count == CGEventSource.counterForEventType(.hidSystemState, eventType: type) else { continue }
            let range = sampledAt.addingTimeInterval(-idle)...finishedAt.addingTimeInterval(-idle)
            samples[type] = Sample(date: sampledAt, count: count, lastInput: range)
        }

        if lastPoll == nil { receive?(.available(at: now)) }
        lastPoll = now

        let changed = samples.compactMap { type, current -> (CGEventType, Date, Date, UInt32)? in
            guard let old = previous[type], current.count != old.count,
                  current.lastInput.upperBound >= old.date else { return nil }
            let count = current.count &- old.count
            let tapped = tappedInputs.removeValue(forKey: type)
            if let tapped, count <= tapped.count,
               current.lastInput.lowerBound.addingTimeInterval(-Self.timestampTolerance) <= tapped.latest,
               tapped.latest <= current.lastInput.upperBound.addingTimeInterval(Self.timestampTolerance) {
                return nil
            }
            let earliest = count == 1 ? max(old.date, current.lastInput.lowerBound) : old.date
            return (type, earliest, current.lastInput.upperBound, count)
        }
        guard let earliest = changed.map({ $0.1 }).min(),
              let latest = changed.map({ $0.2 }).min() else { return }
        let intentional = changed.contains { $0.0 != .mouseMoved || $0.3 > 1 } || changed.count > 1
        publish(earliest: min(earliest, latest), latest: latest, isIntentional: intentional)
        if let last = changed.map({ $0.2 }).max(), last > latest {
            publish(earliest: last, latest: last, isIntentional: intentional)
        }
    }

    private func publish(earliest: Date, latest: Date, isIntentional: Bool) {
        for event in recognition.observe(earliest: earliest, latest: latest, isIntentional: isIntentional) {
            receive?(event)
        }
        guard let deadline = recognition.deadline, verdict?.fireDate != deadline else { return }
        verdict?.invalidate()
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushVerdict(at: max(Date(), deadline)) }
        }
        RunLoop.main.add(timer, forMode: .common)
        verdict = timer
    }

    private func flushVerdict(at now: Date) {
        let events = recognition.flush(at: now)
        guard !events.isEmpty else { return }
        verdict?.invalidate()
        verdict = nil
        for event in events { receive?(event) }
    }
}

private func restInputTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if let userInfo {
        let monitor = Unmanaged<RestInputMonitor>.fromOpaque(userInfo).takeUnretainedValue()
        let timestamp = event.timestamp
        let sourceProcess = event.getIntegerValueField(.eventSourceUnixProcessID)
        let intentional = type != .mouseMoved
            || event.getIntegerValueField(.mouseEventDeltaX).magnitude >= 8
            || event.getIntegerValueField(.mouseEventDeltaY).magnitude >= 8
        MainActor.assumeIsolated {
            monitor.handle(type: type, timestamp: timestamp, sourceProcess: sourceProcess, isIntentional: intentional)
        }
    }
    return Unmanaged.passUnretained(event)
}
