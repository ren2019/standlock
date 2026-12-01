import StandLockCore
import SwiftUI

struct RestHistoryView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.locale) private var locale
    @State private var editing: RestInterval?
    let intervals: [RestInterval]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Rest History").font(.subheadline).fontWeight(.semibold)
                .accessibilityAddTraits(.isHeader)
            if intervals.isEmpty {
                Text("No recorded rest intervals.").foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(intervals) { interval in
                        if interval.id != intervals.first?.id { Divider() }
                        row(for: interval).padding(.vertical, 8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
        .sheet(item: $editing) { interval in
            RestIntervalEditor(interval: interval) { correction in
                coordinator.correctRestInterval(id: interval.id, with: correction)
            }
        }
    }

    private func row(for interval: RestInterval) -> some View {
        let bounds = interval.displayedBounds
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                    GridRow {
                        Text("Start").foregroundStyle(.secondary)
                        Text(formatted(bounds.start))
                    }
                    GridRow {
                        Text("End").foregroundStyle(.secondary)
                        Text(formatted(bounds.end))
                    }
                }
                evidence(for: interval)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                if interval.isReminderOnly == true && interval.correction == nil {
                    Text("Reminder only").foregroundStyle(.secondary)
                } else if interval.recordedRange == nil && interval.correction == nil && bounds.start < bounds.end {
                    Text("Rest duration unknown").foregroundStyle(.secondary)
                } else {
                    Text(StatisticsView.restTime(bounds.end.timeIntervalSince(bounds.start), locale: locale))
                        .monospacedDigit()
                }
                if let outcome = interval.outcome {
                    Text(outcome.label).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Edit") { editing = interval }
        }
    }

    private func formatted(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute().second().locale(locale))
    }

    @ViewBuilder
    private func evidence(for interval: RestInterval) -> some View {
        switch interval.correction {
        case .excluded:
            Text("Excluded from totals")
        case .bounds:
            Text("Manually corrected")
        case nil:
            if interval.startEvidence == interval.endEvidence {
                Text(interval.startEvidence.label)
            } else {
                HStack(spacing: 4) {
                    Text(interval.startEvidence.label)
                    Image(systemName: "arrow.right").accessibilityHidden(true)
                    Text(interval.endEvidence.label)
                }
            }
        }
    }
}

struct RestIntervalEditor: View {
    private enum Source: Hashable {
        case original, corrected, excluded
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let interval: RestInterval
    let onSave: (RestInterval.Correction?) -> Void
    @State private var source: Source
    @State private var start: Date
    @State private var end: Date

    init(interval: RestInterval, onSave: @escaping (RestInterval.Correction?) -> Void) {
        self.interval = interval
        self.onSave = onSave
        let bounds = interval.displayedBounds
        _start = State(initialValue: bounds.start)
        _end = State(initialValue: bounds.end)
        switch interval.correction {
        case .excluded: _source = State(initialValue: .excluded)
        case .bounds: _source = State(initialValue: .corrected)
        case nil: _source = State(initialValue: .original)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit rest interval").font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                Text("Original evidence").font(.subheadline).fontWeight(.semibold)
                originalBoundary("Start", date: interval.start, evidence: interval.startEvidence)
                originalBoundary("End", date: interval.end, evidence: interval.endEvidence)
                if let from = interval.observedFrom, let until = interval.observedUntil {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("Observed fullscreen")
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(formatted(from))
                            Text(formatted(until))
                            Text(StatisticsView.restTime(until.timeIntervalSince(from), locale: locale))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Divider()
            Picker("History entry", selection: $source) {
                Text("Use original evidence").tag(Source.original)
                Text("Set rest times").tag(Source.corrected)
                Text("Exclude from totals").tag(Source.excluded)
            }
            if source == .corrected {
                DatePicker("Start", selection: $start)
                DatePicker("End", selection: $end)
                if !validCorrection {
                    Text("End must follow start and cannot be in the future.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(correction)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!validCorrection)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var validCorrection: Bool {
        correction?.isValid() != false
    }

    private var correction: RestInterval.Correction? {
        switch source {
        case .original: nil
        case .corrected: .bounds(start: start, end: end)
        case .excluded: .excluded
        }
    }

    private func originalBoundary(_ label: LocalizedStringKey, date: Date, evidence: RestInterval.Evidence) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 4) {
                Text(formatted(date))
                Text(evidence.label).foregroundStyle(.secondary)
            }
        }
    }

    private func formatted(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().locale(locale))
    }
}

extension RestInterval.Evidence {
    var label: LocalizedStringKey {
        switch self {
        case .inputEstimate: "Estimated from input"
        case .fullscreen: "Fullscreen observed"
        case .screenLocked: "Screen locked"
        case .screenUnlocked: "Screen unlocked"
        case .pomodoroBoundary: "Pomodoro boundary during screen lock"
        case .explicitAction: "Confirmed by action"
        case .interruption: "Observation interrupted"
        case .unknown: "Boundary unknown"
        }
    }
}

private extension RestInterval.Outcome {
    var label: LocalizedStringKey {
        switch self {
        case .completed: "Completed"
        case .skipped: "Skipped"
        case .escaped: "Emergency exit"
        case .deferred: "Postponed"
        }
    }
}
