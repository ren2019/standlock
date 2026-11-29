---
name: uat-release
description: Deliver StandLock from the fork's main branch to a designated Mac for UAT. Use when a developer requests a UAT release, reuse of a verified UAT package, or cleanup of old StandLock preview installers.
---

# StandLock UAT release

Run from the repository root on macOS with an authenticated `gh` for `ren2019/standlock`. A release starts on the developer's explicit request after their changes have merged. Establish one Apple silicon target from the request or ask for it before deploying. Use `local` or a working SSH alias for the target's logged-in desktop user.

```sh
scripts/uat-release.sh release local
scripts/uat-release.sh release my-mac
scripts/uat-release.sh install my-mac FULL_COMMIT_SHA
scripts/uat-release.sh rollback my-mac
```

## Check `main` before releasing

`release` compares local `main` with the live fork `main` on GitHub. When the refs match or local `main` is behind, pin the GitHub commit. A merge performed on GitHub, including through `gh pr merge`, is already on the fork. Check the merge commit if the request names a PR. Uncommitted changes stay in the working tree and outside the build.

If local `main` is ahead, check that its unpublished commits are the approved changes the developer intends to ship. Use the PR merge path when the fork requires it. If the request authorizes publishing a local merge and direct pushes are allowed, push `refs/heads/main:refs/heads/main` to `origin` with a normal fast-forward push. Verify the resulting commit on GitHub, then run `release` again. If the branches have diverged, report the two histories and resolve the divergence before releasing.

## Build and install

`release` waits for the unsigned Actions build and its tests. It verifies the package's version against the pinned `project.yml`, its build against the Actions run number, and its full `StandLockPreviewCommit` against the source commit. It signs the verified package ad hoc and installs it. Use `install` to reuse a managed package across Macs with its original metadata.

The installer reports both build numbers and stops before replacing an installed UAT with a lower build. For a requested rollback, use `rollback` to restore the target's previous UAT package.

The installer finds existing UAT bundles by their bundle ID and source commit in the target user's `~/Applications` and `/Applications`. It uses `~/Applications/StandLock UAT.app` for a first install. When multiple copies exist or the target uses a different location, append `--app-path '/absolute/path/to/Preview.app'` to select the intended copy. Replace and launch only that bundle. A target needs an active GUI session for launch verification. If an existing instance declines to quit, report the blocker and leave the installation in place.

Use the script's `Installed` and `Running` output to report target, path, SHA, version, build, and PID. Include the Actions run and the rollback path when one was saved. If installation fails, report the installer's readback and rollback outcome. User acceptance comes from daily use after deployment.

Successful deployment keeps the current managed ZIP in `work/uat/` and one rollback ZIP per app in the target's `.standlock-uat/` directory. Existing `Previous.zip` backups can restore the app they contain. The script prunes managed ZIPs created before the installed package. Run `scripts/uat-release.sh legacy` to list historical ZIP and DMG files under `work/preview/`. Move only the listed files the developer explicitly approves to Trash.
