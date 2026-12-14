# Agent instructions

Read [CONTRIBUTING.md](CONTRIBUTING.md) before changing anything. It covers setup, tests, code rules and pull request expectations. The points below are the ones agents get wrong most often.

- Most logic lives in `StandLockKit`, a plain Swift package. Put new logic there, not in the app target, so it stays testable.
- Run `swift test --package-path StandLockKit` before you finish. A bug fix needs a regression test that fails before the fix.
- If the suite dies with `signal code 11` after a model change, run `swift package clean --package-path StandLockKit` and retry.
- No `print()`, `debugPrint()`, or `NSLog()` in committed code. Do not wrap them in `#if DEBUG`; delete them.
- One concern per file, named after its primary type. Keep helpers out of `StandLockApp.swift` and `AppDelegate.swift`.
- Settings UI lives in `StandLock/Views/Settings/`: `Shell/` holds the window containers, `Sidebar/` the navigation, `Components/` the shared rows, `Pages/` and `Schedules/` the content. A new page needs a `SettingsPage` case, its presentation and a `SettingsDetail` branch.
- Build settings go in `project.yml`, not `StandLock.xcodeproj`. The project file is regenerated from `project.yml` and the folder contents.
- Do not edit `CHANGELOG.md`. Release notes are written at release time.
- Do not add dependencies without an issue agreeing to it first.
- Keep AI out of git metadata: no `Co-Authored-By:` trailers naming an AI tool, no "Generated with" lines in commits or PR descriptions.

## Agent skills

- **Issue tracker.** Read [issue-tracker.md](docs/agents/issue-tracker.md) before accessing GitHub Issues.
- **Issue labels.** Read [issue-labels.md](docs/agents/issue-labels.md) before creating or triaging an issue, changing labels, or selecting work to start.
- **Triage labels.** Use [triage-labels.md](docs/agents/triage-labels.md) to map triage roles to GitHub labels.
- **Domain docs.** Read [domain.md](docs/agents/domain.md) before exploring a StandLock domain topic.

## Personal preview packaging

- UAT release: use [uat-release](.agents/skills/uat-release/SKILL.md) to deploy fork `main` to a specified Mac.
- Use ad hoc signing for the fork's personal preview. Preserve the installed preview's `com.yagizdokumaci.standlock.debug` bundle identifier and set `StandLockPreviewCommit` to the source commit before signing.
- Stage the app at `$RUNNER_TEMP/export/StandLock.app` and run `SIGNING_IDENTITY=- scripts/resign-app.sh`. This path requires no Developer ID credentials or Apple notarization.
- Verify with `codesign --verify --deep --strict` and package with `ditto -c -k --keepParent --rsrc --sequesterRsrc`.
