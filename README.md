<div align="center">

<img src="assets/icon.png" width="180" alt="StandLock">

# StandLock

**A macOS menu bar app that locks your screen until you stand up.**

[![Version](https://img.shields.io/github/v/release/yagizdo/standlock?label=version&color=blue)](https://github.com/yagizdo/StandLock/releases)
[![Downloads](https://img.shields.io/endpoint?url=https%3A%2F%2Fstandlock.app%2Fapi%2Fbadge%2Fdownloads)](https://github.com/yagizdo/StandLock/releases)
[![Release](https://github.com/yagizdo/standlock/actions/workflows/release.yml/badge.svg)](https://github.com/yagizdo/standlock/actions/workflows/release.yml)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-brightgreen)](https://github.com/yagizdo/StandLock/releases/latest)
[![Homebrew](https://img.shields.io/badge/brew-yagizdo%2Ftap%2Fstandlock-orange)](https://github.com/yagizdo/homebrew-tap)
[![License: MIT](https://img.shields.io/badge/license-MIT-purple)](LICENSE)
[![Website](https://img.shields.io/badge/website-standlock.app-blue)](https://standlock.app?ref=github-readme)
[![BuyMeACoffee](https://raw.githubusercontent.com/pachadotdev/buymeacoffee-badges/main/bmc-donate-yellow.svg)](https://buymeacoffee.com/yagizdo)

<img src="assets/break-gentle.png" width="820" alt="StandLock break overlay with a countdown and an exercise suggestion">

</div>

You know you should stand up. You've also dismissed every reminder that told you so.

StandLock doesn't ask. When a break is due, it covers every display with a countdown and an exercise, and you choose beforehand how hard it is to get out of. It's free and open source, written in Swift. There's no account to make and no analytics.

```bash
brew install --cask yagizdo/tap/standlock
```

Or [download the DMG](https://github.com/yagizdo/StandLock/releases/latest) and drag StandLock to Applications. Requires macOS 13 or later. Start on Gentle, where one click gets you out, and get stricter when you're ready.

The Homebrew cask and DMG install the official upstream release. [Build this fork](#build-from-source) to use its work schedule modes, manual break controls, and local status sharing.

## Features

### Hard to ignore

| Level | How you get out |
|-------|-----------------|
| Gentle | Click skip |
| Firm | Wait, then type a phrase |
| Strict | Input is blocked. Hold Ctrl+Option+Command to exit |

- Set a level per schedule and change it anytime
- Turn on escalation and each skip makes the next break harder: a button that runs from your cursor, mini-games, sentences you'd rather not type
- Complete a break and escalation resets
- Daily skip limits for Gentle and Firm

<p align="center">
  <img src="assets/break-firm.png" height="230" alt="Firm break screen asking you to type a phrase to dismiss">
  <img src="assets/escalation.gif" height="230" alt="The skip button moving away from the cursor">
</p>

### Fits your day

- Several schedules, each with its own days, hours and level
- Templates for 20-20-20, Pomodoro and 52/17
- Alternating intervals, like 58 minutes sitting and 28 standing
- Preview a fixed schedule's break times before saving
- Breaks wait for meetings, screen recordings, screen sharing and calendar events
- If you were already away from your desk, the break counts as done
- Start a Pomodoro session from the menu bar: 25 min focus, 5 min breaks, a 15 min long break after four rounds, all adjustable in Settings › Pomodoro. It can cover the screen during focus instead, for work away from the Mac

<p align="center"><img src="assets/schedules.png" width="460" alt="Schedule form with days, hours, alternating intervals and the day's break times"></p>

### Work schedule modes in this fork

In **Settings › General › Work schedule mode**, choose **Fixed work hours** to use the calendar schedules in the sidebar. With **Flexible work**, the work timer starts after one minute of sustained activity or immediately when you choose **Start work** in the menu bar. Flexible work has its own rhythm and daily break limit. Edits save automatically, and each mode keeps its settings when you switch.

- After a flexible-work break, choose **I'm back** to start the next work interval. For fixed schedules, enable **Settings › Break Screen › Wait for me to return** to get the same confirmation.
- Choose **Break now** in the menu bar to bring the next scheduled break forward during a work interval. The default delay is five seconds. Adjust it under **Settings › Break Screen › Break now delay**.
- **Postpone** brings back the same scheduled break after the camera and microphone have both been free for the delay set in **Settings › Detection**. You can postpone it again after it returns.

### A scene in your menu bar

- Pick one of 20 scenes, from an hourglass or a calico cat to a capybara in a hot spring, or turn it off
- The scene changes with your break: alert in the last minute, resting when you pause
- Countdown, today's stats, Pomodoro, Skip and Pause in one panel

<p align="center"><img src="assets/scenes.webp" width="640" alt="The hourglass, penguin, calico cat and desk scenes, animated"></p>

<p align="center"><img src="assets/menubar.png" width="760" alt="Four menu bar panels, each in a different break state"></p>

### Streaks, colours and the rest

- Completions, skips, Pomodoro rounds, streaks and a year heatmap
- Your own break screen colours and message
- Pauses your media during a break, with optional sounds before and after
- System, Light or Dark, in English, Turkish or Simplified Chinese
- Launch at login, and updates through Sparkle (automatic checks off by default) or Homebrew (hourly check, one click)
- Export your settings and schedules to a file and import them on another Mac, or reset StandLock to start over
- A Troubleshooting page in Settings for when breaks stop coming or a break will not close

<p align="center">
  <img src="assets/statistics.png" height="330" alt="Statistics page with six metric cards and a year heatmap">
  <img src="assets/settings-break-screen.png" height="330" alt="Break Screen settings with a live preview, custom colours and a message">
</p>

<div align="center">

**[Download StandLock](https://github.com/yagizdo/StandLock/releases/latest)**

</div>

## Permissions

StandLock asks only when you use a feature that needs a permission. If you revoke one, Strict schedules run as Firm and calendar integration is skipped until you grant it again.

| Permission | Used for |
|------------|----------|
| Accessibility | Strict mode: blocks keyboard and mouse during breaks |
| Input Monitoring | Strict mode: the emergency key combo |
| Calendar | Optional: reads events to defer breaks, never changes them |

StandLock does not open your camera or microphone. It only checks whether another app is using them.

## Local status

Enable **Settings › General › Share Local Status** to let a local app read StandLock's ordinary schedule and the Mac's input idle time. The switch is off by default and applies to this Mac.

In Release builds of this fork, read `~/Library/Application Support/com.yagizdokumaci.standlock/LocalStatus/status.json` at startup. StandLock replaces the snapshot atomically and posts the distributed notification `com.yagizdokumaci.standlock.localStatusDidChange` when the plan, reminder time, postpone count, or continuous work anchor changes. The notification tells readers to reopen the file and carries no data.

| Field | Meaning |
|-------|---------|
| `schemaVersion` | The snapshot format version, currently `2`. |
| `updatedAt` | UTC ISO 8601 time the snapshot was written. Treat it as stale after 15 seconds. |
| `planState` | `work`, `break`, `postponed`, `deferred`, `paused`, or `inactive`. A Pomodoro session or flexible work waiting to start makes the ordinary schedule inactive. |
| `nextBreakAt` | UTC ISO 8601 time of the next reminder, or `null` when unknown. During a postpone, the return time can change while the state stays `postponed`. |
| `postponeCount` | Manual postpones of the current scheduled break. The number carries across reminders of the same break and resets to 0 when it ends. Automatic deferrals leave the count at 0. |
| `inputIdleSeconds` | Seconds since recent Mac input at the time of the snapshot, or `null` when unavailable. This value describes device activity. |
| `continuousWorkStartedAt` | UTC ISO 8601 start of the current continuous work episode, or `null` when inactive. Skips preserve this value. Completed rest clears the old episode, and the next ordinary work round receives a new value. |

The file refreshes about every five seconds while sharing is enabled. Turning off the switch or quitting removes it. Older v1 snapshots may omit `postponeCount`. Readers must support v2 explicitly. Release the v2 StandLock and reader updates together if an older reader rejects unknown schema versions. Debug builds use the separate `com.yagizdokumaci.standlock.debug` identifier in the path and notification name.

## Build from source

```bash
git clone https://github.com/ren2019/standlock.git
cd standlock
open StandLock.xcodeproj
```

Build and run the `StandLock` scheme. See [CONTRIBUTING.md](CONTRIBUTING.md#setup) for local signing and tests.

## Contributing

Bug fix: open a PR. Feature or behaviour change: open an issue first. Setup, tests and PR expectations are in [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT · Yilmaz Yagiz Dokumaci ([yagizdo](https://x.com/yagizdo))
