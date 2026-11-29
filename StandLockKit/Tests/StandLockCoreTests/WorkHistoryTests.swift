import Foundation
import StandLockCore
import Testing

@Suite("Work history")
struct WorkHistoryTests {
    @Test func launchClosesWorkAtTheSavedCheckpointAndPreservesItsIdentity() throws {
        let id = UUID()
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let checkpoint = start + 240
        let reopen = start + 1800
        let saved = """
        {
          "records": {},
          "bestStreak": 0,
          "workIntervals": ["\(id.uuidString)", {
            "id": "\(id.uuidString)",
            "start": \(start.timeIntervalSinceReferenceDate),
            "knownThrough": \(checkpoint.timeIntervalSinceReferenceDate),
            "isOpen": true
          }]
        }
        """
        var history = try JSONDecoder().decode(BreakHistory.self, from: Data(saved.utf8))
        let statistics = history.restoreAtLaunch(at: reopen, savedStatistics: nil,
                                                hasActiveSchedule: true, averageBreakDuration: 300)
        history.restoreAtLaunch(at: reopen + 1, savedStatistics: statistics,
                                hasActiveSchedule: true, averageBreakDuration: 300)

        let encoded = try JSONEncoder().encode(history)
        let snapshot = try JSONDecoder().decode(RecoverySnapshot.self, from: encoded)
        #expect(snapshot.workIntervals == [id: SavedWork(start: start, knownThrough: checkpoint, isOpen: false)])
    }

    @Test func replayingACheckpointCannotReopenClosedWork() throws {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let opened = WorkInterval(start: start, knownThrough: start, isOpen: true)
        let checkpoint = WorkInterval(id: opened.id, start: start, knownThrough: start + 60, isOpen: true)
        let closed = WorkInterval(id: opened.id, start: start, knownThrough: start + 95, isOpen: false)
        var history = BreakHistory()
        history.recordWorkInterval(opened)
        history.recordWorkInterval(checkpoint)
        history.recordWorkInterval(closed)

        history = try JSONDecoder().decode(BreakHistory.self, from: JSONEncoder().encode(history))
        let acceptedReplay = history.recordWorkInterval(checkpoint)
        #expect(!acceptedReplay)
        #expect(history.timelineWorkIntervals == [closed])
    }

    @Test func retainsOvernightObservationsWhichReachTheRetentionBoundary() {
        let cutoff = Calendar.current.startOfDay(for: Date(timeIntervalSinceReferenceDate: 800_000_000))
        let oldWork = WorkInterval(start: cutoff - 120, knownThrough: cutoff - 60, isOpen: false)
        let overnightWork = WorkInterval(start: cutoff - 60, knownThrough: cutoff + 60, isOpen: false)
        let oldGap = InputObservationGap(start: cutoff - 120, end: cutoff - 60)
        let overnightGap = InputObservationGap(start: cutoff - 60, end: cutoff + 60)
        var history = BreakHistory()
        history.recordWorkInterval(oldWork)
        history.recordWorkInterval(overnightWork)
        history.recordInputObservationGap(oldGap)
        history.recordInputObservationGap(overnightGap)

        let pruned = history.pruneOlderThan(DailyBreakRecord.dateKey(from: cutoff))
        #expect(pruned)
        #expect(history.timelineWorkIntervals == [overnightWork])
        #expect(history.timelineInputObservationGaps == [overnightGap])
    }

    private struct RecoverySnapshot: Decodable {
        var workIntervals: [UUID: SavedWork]?
    }

    private struct SavedWork: Decodable, Equatable {
        let start: Date
        let knownThrough: Date
        let isOpen: Bool
    }
}
