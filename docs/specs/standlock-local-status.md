# StandLock local status schema

StandLock publishes its ordinary schedule to `LocalStatus/status.json` inside the app's Application Support directory. Enable **Settings › General › Share Local Status** to publish the file. Sharing is off by default. Quitting StandLock or disabling sharing removes the file.

StandLock replaces the file atomically about every five seconds. It also posts `<bundle identifier>.localStatusDidChange` when the plan state, next reminder, postpone count, or continuous work anchor changes. The notification carries no data. Readers must reopen the file.

## Schema version 2

```json
{
  "schemaVersion": 2,
  "updatedAt": "2026-12-14T01:45:00Z",
  "planState": "work",
  "nextBreakAt": "2026-12-14T02:30:00Z",
  "postponeCount": 0,
  "inputIdleSeconds": 0.936,
  "continuousWorkStartedAt": "2026-12-14T00:45:00Z"
}
```

| Field | Meaning |
| --- | --- |
| `schemaVersion` | The snapshot format version. This document defines version `2`. |
| `updatedAt` | UTC ISO 8601 write time. Treat the snapshot as stale after 15 seconds. |
| `planState` | `work`, `break`, `postponed`, `deferred`, `paused`, or `inactive`. A Pomodoro session or flexible work waiting to start makes the ordinary schedule inactive. |
| `nextBreakAt` | UTC ISO 8601 time of the next reminder, or `null` when unknown. A postponed return time can change while `planState` stays `postponed`. |
| `postponeCount` | Manual postpones of the current scheduled break. Automatic deferrals leave the count at `0`. |
| `inputIdleSeconds` | Seconds since recent Mac input when StandLock wrote the snapshot, or `null` when unavailable. |
| `continuousWorkStartedAt` | UTC ISO 8601 start of the current continuous work episode, or `null` when no episode is active. |

Version 1 snapshots can omit `postponeCount`. Version 2 readers can support version 1 explicitly. A reader that supports only version 1 must not interpret a version 2 snapshot as version 1.

## Continuous work episodes

A continuous work episode contains ordinary work rounds that no completed rest has interrupted. A new work round does not necessarily start a new episode.

The anchor has these rules:

- Set the anchor when ordinary work starts after no episode is active.
- Keep the same value across heartbeats, deferrals, postpones, active skips, immediate or insufficient-rest skips, menu skips, and escapes.
- Keep the same value across consecutive skips, coordinator rebuilds, app relaunches, and day rollovers while the episode remains recoverable.
- Clear the episode when StandLock settles a rest as completed. Start a new anchor when ordinary work next starts.
- Publish `null` while the ordinary plan is inactive. A Pomodoro session does not publish an ordinary work anchor.

Scheduling fields retain their existing meanings. In particular, a skip can change `nextBreakAt` and start another work round without changing `continuousWorkStartedAt`. Recorded rest, completion counts, skip counts, enforcement, and `resetIntervalOnSkip` do not affect the anchor beyond completed-rest settlement.

## Coordinated reader update

Version 1 readers that reject unknown schema versions will discard version 2 snapshots. Ship and accept the version 2 reader with this StandLock change. The reader must clear stale integration state when it finds an unsupported schema or an expired snapshot.
