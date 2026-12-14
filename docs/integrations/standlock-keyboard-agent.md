# NuPhy keyboard agent integration

The NuPhy keyboard agent reads the StandLock local status file described in [StandLock local status schema](../specs/standlock-local-status.md). StandLock reports work and rest facts. The keyboard agent and firmware own light behavior and escalation.

## Required schema version

Use a reader that supports `schemaVersion` 2. Release the StandLock and reader updates together. Existing readers that accept only version 1 will reject version 2 and clear their prompts.

Read the file at startup and after each distributed change notification. Keep polling and expiration handling so a missed notification or a quit cannot leave stale keyboard state. Clear integration state for an unsupported schema, an expired snapshot, or a missing file.

## Continuous work duration

For a non-null `continuousWorkStartedAt`, calculate continuous work time from the timestamp:

```text
work_ms = now - continuousWorkStartedAt
```

Do not calculate this duration from `nextBreakAt` or from `planState` transitions. A skipped break can produce the same `break` to `work` transition as a completed break.

The anchor stays unchanged after an active skip, an immediate or insufficient-rest skip, a menu skip, a postponed skip, or an escape. The keyboard agent can therefore retain its current reminder and continue the existing 45-minute threshold and 2, 5, and 10-minute escalation rules.

Completed rest ends the episode. The next ordinary work round publishes a new anchor, and the keyboard agent applies its existing rest and clear behavior. A null anchor means that StandLock has no active ordinary work episode to report. Pomodoro sessions remain inactive in this interface.

StandLock does not publish a light stage and does not implement the keyboard's thresholds, animation, or high-water mark. Those behaviors remain in the keyboard agent and firmware.
