import CoreGraphics
import Foundation

/// Observes only input timing. A passive tap preserves event order. When Input Monitoring
/// is unavailable, the HID counters bound the first event that could have occurred.
@MainActor
public final class RestInputMonitor {
    public nonisolated static let maximumDeliveryDelay: TimeInterval = 0.25
    public nonisolated static let maximumVerdictDelay = maximumDeliveryDelay + RestInputRecognition.confirmationWindow
    private static let pollInterval: TimeInterval = 0.2
    private static let maximumPollGap: TimeInterval = 2
    private static let eventTypes: [CGEventType] = [
        .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]

    private var receive: ((RestInputEvent) -> Void)?
    private var timer: Timer?
    private var verdict: Timer?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var hid = HIDRestInput()
    private var lastPoll: Date?
    private var recognition = RestInputRecognition()
    private var nextTapCheck = Date.distantPast

    public init() {}

    public func availability(at now: Date) -> RestInputEvent? {
        guard receive != nil else { return nil }
        return lastPoll == nil ? .unavailable(at: now) : .available(at: now)
    }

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
        hid = HIDRestInput()
        lastPoll = nil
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
        hid.recordTap(type: type, at: at)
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

        let previous = hid.samples
        var samples = previous
        for type in Self.eventTypes {
            let sampledAt = Date()
            let count = CGEventSource.counterForEventType(.hidSystemState, eventType: type)
            if let old = previous[type], old.count == count {
                samples[type] = HIDRestInput.Sample(date: sampledAt, count: count, lastInput: old.lastInput)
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
            samples[type] = HIDRestInput.Sample(date: sampledAt, count: count, lastInput: range)
        }

        if lastPoll == nil { receive?(.available(at: now)) }
        lastPoll = now

        for measurement in hid.consume(samples, tapIsActive: tap != nil) {
            publish(earliest: measurement.bounds.lowerBound, latest: measurement.bounds.upperBound,
                    isIntentional: measurement.isIntentional)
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
