#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
ROOT=$PWD
source scripts/uat-release-common.sh

usage() {
  printf '%s\n' 'Usage:' \
    '  scripts/uat-release.sh release <local|ssh-alias> [--app-path <absolute app path>]' \
    '  scripts/uat-release.sh install <local|ssh-alias> <full commit SHA> [--app-path <absolute app path>]' \
    '  scripts/uat-release.sh rollback <local|ssh-alias> [--app-path <absolute app path>]' \
    '  scripts/uat-release.sh legacy'
}

REPO=ren2019/standlock
STORE="$ROOT/work/uat"
MODE=${1:---help}
case "$MODE" in
  --help|-h) usage; exit ;;
  legacy)
    [[ $# == 1 ]] || fail 'legacy takes no arguments'
    if [[ -d work/preview && ! -L work/preview ]]; then
      find work/preview -type f \( -name '*.zip' -o -name '*.dmg' \) -print
    fi
    exit ;;
  release|install|rollback) ;;
  *) usage >&2; exit 2 ;;
esac

TARGET=${2:-}
[[ "$TARGET" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || fail 'specify local or an SSH alias'
shift 2
COMMIT=
if [[ "$MODE" == install ]]; then
  COMMIT=${1:-}
  [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail 'install requires a full commit SHA'
  shift
fi
APP_PATH=
if [[ $# != 0 ]]; then
  [[ $# == 2 && $1 == --app-path && $2 == /*.app ]] || fail 'expected --app-path followed by an absolute .app path'
  APP_PATH=$2
fi
[[ $(uname -s) == Darwin ]] || fail 'run UAT release on macOS'

remote_bash() {
  local command='/bin/bash -s --' argument escaped_quote="'\\''"
  for argument in "$@"; do
    command+=" '${argument//\'/$escaped_quote}'"
  done
  ssh -o BatchMode=yes -- "$TARGET" "$command"
}

run_installer() {
  local runner=(/bin/bash -s --)
  if [[ "$TARGET" != local ]]; then runner=(remote_bash); fi
  cat scripts/uat-release-common.sh scripts/uat-install-target.sh | "${runner[@]}" "$@"
}

if [[ "$MODE" == rollback ]]; then
  run_installer '' '' '' "$APP_PATH" rollback
  exit
fi

[[ ! -L "$ROOT/work" && ! -L "$STORE" ]] || fail "expected a real UAT package directory at $STORE"
mkdir -p "$STORE"
LOCK="$STORE/.lock"
mkdir "$LOCK" || fail "a UAT release is already using $STORE"
SCRATCH=
REMOTE_TMP=
cleanup() {
  local result=$?
  if [[ -n "$REMOTE_TMP" ]]; then
    remote_bash "$REMOTE_TMP" <<<'rm -rf -- "$1"' || printf 'Remote staging remains at %s\n' "$REMOTE_TMP" >&2
  fi
  if [[ -n "$SCRATCH" ]]; then rm -rf -- "$SCRATCH"; fi
  rmdir -- "$LOCK"
  return "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

managed_release() {
  local directory=$1 commit=${1##*/} marker recorded_commit run digest
  [[ "$commit" =~ ^[0-9a-f]{40}$ && -d "$directory" && ! -L "$directory" ]] || return 1
  [[ -f "$directory/receipt" && ! -L "$directory/receipt" ]] || return 1
  [[ -f "$directory/StandLock.zip" && ! -L "$directory/StandLock.zip" ]] || return 1
  read -r marker recorded_commit run digest < "$directory/receipt" || return 1
  [[ "$marker" == standlock-uat-v1 && "$recorded_commit" == "$commit" && "$run" =~ ^[0-9]+$ && "$digest" =~ ^[0-9a-f]{64}$ ]]
}

check_local_main() {
  local counts ahead behind
  git show-ref --verify --quiet refs/heads/main || fail 'local main is missing; use a checkout with the local main branch'
  if ! git cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
    git fetch --quiet --no-tags --no-write-fetch-head "https://github.com/$REPO.git" "$COMMIT"
  fi
  counts=$(git rev-list --left-right --count "refs/heads/main...$COMMIT")
  read -r ahead behind <<< "$counts"
  if (( ahead > 0 && behind > 0 )); then
    fail "local main and fork main have diverged ($ahead local, $behind remote); reconcile them before releasing"
  fi
  if (( ahead > 0 )); then
    fail "local main is ahead by $ahead commit(s); publish the intended approved changes to fork main before releasing"
  fi
  printf 'Local main is %s commit(s) behind fork main %s\n' "$behind" "$COMMIT"
}

build_package() {
  local run record event branch built_commit conclusion build version artifact digest
  run=$(gh api --method POST -H 'X-GitHub-Api-Version: 2026-03-10' \
    "repos/$REPO/actions/workflows/tests.yml/dispatches" -f ref=main -F 'inputs[signed]=false' --jq .workflow_run_id)
  [[ "$run" =~ ^[0-9]+$ ]] || fail 'dispatch did not return the Actions run ID'
  printf 'Building %s in https://github.com/%s/actions/runs/%s\n' "$COMMIT" "$REPO" "$run"
  gh run watch "$run" --repo "$REPO" --exit-status
  record=$(gh api "repos/$REPO/actions/runs/$run" \
    --jq '[.event,.head_branch,.head_sha,.conclusion,.run_number] | join(" ")')
  read -r event branch built_commit conclusion build <<< "$record"
  [[ "$event $branch $built_commit $conclusion" == "workflow_dispatch main $COMMIT success" && "$build" =~ ^[1-9][0-9]*$ ]] ||
    fail "run $run did not succeed for pinned main commit $COMMIT ($record)"
  version=$(git show "$COMMIT:project.yml" | ruby -ryaml -e 'puts YAML.safe_load(STDIN.read).dig("settings", "base", "MARKETING_VERSION")')
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid MARKETING_VERSION in $COMMIT:project.yml"

  SCRATCH=$(mktemp -d "$STORE/.build.XXXXXX")
  artifact="StandLock-unsigned-$COMMIT"
  gh run download "$run" --repo "$REPO" --name "$artifact" --dir "$SCRATCH/download"
  unpack_uat_app "$SCRATCH/download/StandLock.zip" "$SCRATCH/export"
  local app="$SCRATCH/export/StandLock.app" info entitlements=StandLock/StandLock.entitlements
  info="$app/Contents/Info.plist"
  [[ $(plist "$app" CFBundleIdentifier) == com.yagizdokumaci.standlock ]] || fail 'unexpected unsigned CI bundle identifier'
  [[ $(plist "$app" CFBundleShortVersionString) == "$version" ]] || fail "CI bundle version does not match project.yml ($version)"
  [[ $(plist "$app" CFBundleVersion) == "$build" ]] || fail "CI bundle build does not match workflow run number ($build)"
  [[ $(plist "$app" StandLockPreviewCommit) == "$COMMIT" ]] || fail "CI bundle commit does not match $COMMIT"
  "$PLIST_BUDDY" -c "Set :CFBundleIdentifier $UAT_BUNDLE_ID" "$info"
  RUNNER_TEMP="$SCRATCH" scripts/fix-sparkle-symlinks.sh
  mkdir "$SCRATCH/StandLock"
  if ! git show "$COMMIT:$entitlements" > "$SCRATCH/$entitlements" 2>/dev/null; then
    gh api --method GET -H 'Accept: application/vnd.github.raw+json' \
      "repos/$REPO/contents/$entitlements" -f "ref=$COMMIT" > "$SCRATCH/$entitlements"
  fi
  (cd "$SCRATCH" && RUNNER_TEMP="$SCRATCH" SIGNING_IDENTITY=- "$ROOT/scripts/resign-app.sh")
  verify_uat_app "$app" "$COMMIT"

  mkdir "$SCRATCH/package"
  local zip="$SCRATCH/package/StandLock.zip"
  ditto -c -k --keepParent --rsrc --sequesterRsrc "$app" "$zip"
  digest=$(sha256 "$zip")
  printf 'standlock-uat-v1 %s %s %s\n' "$COMMIT" "$run" "$digest" > "$SCRATCH/package/receipt"
  mv -- "$SCRATCH/package" "$STORE/$COMMIT"
}

if [[ "$MODE" == release ]]; then
  COMMIT=$(gh api "repos/$REPO/git/ref/heads/main" --jq .object.sha)
  [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail 'could not pin fork main'
  check_local_main
  if [[ ! -e "$STORE/$COMMIT" && ! -L "$STORE/$COMMIT" ]]; then
    build_package
  fi
fi

PACKAGE="$STORE/$COMMIT"
managed_release "$PACKAGE" || fail "no managed package for $COMMIT at $PACKAGE"
read -r _ _ RUN DIGEST < "$PACKAGE/receipt"
ZIP="$PACKAGE/StandLock.zip"
[[ $(sha256 "$ZIP") == "$DIGEST" ]] || fail "checksum mismatch at $ZIP"
printf 'Deploying %s to %s from https://github.com/%s/actions/runs/%s\n' "$COMMIT" "$TARGET" "$REPO" "$RUN"

TARGET_ZIP=$ZIP
if [[ "$TARGET" != local ]]; then
  REMOTE_TMP=$(remote_bash <<<'mktemp -d /tmp/standlock-uat.XXXXXX')
  [[ "$REMOTE_TMP" =~ ^/tmp/standlock-uat\.[A-Za-z0-9]{6}$ ]] || { REMOTE_TMP=; fail 'invalid remote staging path'; }
  TARGET_ZIP="$REMOTE_TMP/StandLock.zip"
  scp -o BatchMode=yes -- "$ZIP" "$TARGET:$TARGET_ZIP"
fi
run_installer "$TARGET_ZIP" "$DIGEST" "$COMMIT" "$APP_PATH"

printf 'Package %s\n' "$ZIP"
for old in "$STORE"/*; do
  if [[ "$old" != "$PACKAGE" ]] && managed_release "$old" && [[ "$old/receipt" -ot "$PACKAGE/receipt" ]]; then
    rm -- "$old/StandLock.zip" "$old/receipt"
    rmdir -- "$old" 2>/dev/null || true
    printf 'Pruned package %s\n' "${old##*/}"
  fi
done
