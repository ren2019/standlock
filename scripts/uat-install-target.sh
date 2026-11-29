set -euo pipefail

[[ $# == 4 || ( $# == 5 && $5 == rollback ) ]] || fail 'invalid target installer arguments'
ZIP=$1
DIGEST=$2
COMMIT=$3
APP=$4
MODE=${5:-install}
if [[ "$MODE" == rollback && -n "$ZIP$DIGEST$COMMIT" ]]; then
  fail 'rollback uses the target backup'
fi

[[ $(uname -s) == Darwin && $(sysctl -n hw.optional.arm64 2>/dev/null) == 1 ]] || fail 'the target must be an Apple silicon Mac'
[[ $(stat -f '%u' /dev/console) == "$UID" && "$UID" != 0 ]] || fail 'the target account must be logged in at the Mac desktop'

is_preview() {
  local app=$1 commit
  [[ -d "$app" && ! -L "$app" ]] || return 1
  [[ $(plist "$app" CFBundleIdentifier 2>/dev/null) == "$UAT_BUNDLE_ID" ]] || return 1
  commit=$(plist "$app" StandLockPreviewCommit 2>/dev/null) || return 1
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]]
}

if [[ -z "$APP" ]]; then
  candidates=()
  for candidate in "$HOME/Applications/"*.app /Applications/*.app; do
    if is_preview "$candidate"; then
      candidates+=("$candidate")
    fi
  done
  case ${#candidates[@]} in
    0) APP="$HOME/Applications/StandLock UAT.app"; mkdir -p "$HOME/Applications" ;;
    1) APP=${candidates[0]} ;;
    *) printf 'UAT bundles found:\n%s\n' "${candidates[@]}" >&2; fail 'select one bundle with --app-path' ;;
  esac
fi

[[ "$APP" == /*.app && ! -L "$APP" ]] || fail 'expected an absolute, non-symlink .app path'
PARENT=$(cd -- "$(dirname -- "$APP")" && pwd -P) || fail "missing parent directory for $APP"
APP="$PARENT/${APP##*/}"
if [[ -e "$APP" ]] && ! is_preview "$APP"; then
  fail "expected a StandLock preview with source metadata at $APP"
fi

STATE="$PARENT/.standlock-uat"
BACKUP="$STATE/${APP##*/}.previous.zip"
[[ ! -L "$STATE" && ! -L "$BACKUP" && ! -d "$BACKUP" ]] || fail "invalid UAT state directory at $STATE"
mkdir -p "$STATE"
LOCK="$STATE/install.lock"
mkdir "$LOCK" || fail "another UAT install is using $STATE"
STAGE=
SWAPPING=false
COMPLETED=false
WAS_RUNNING=false
PROCESS_PATTERN="^$(printf '%s' "$APP/Contents/MacOS/StandLock" | sed 's/[^a-zA-Z0-9]/\\&/g')$"

app_pids() {
  pgrep -u "$UID" -f "$PROCESS_PATTERN"
}

stop_app() {
  local pid pids
  pids=$(app_pids) || return 0
  for pid in $pids; do
    if ! osascript -l JavaScript - "$pid" <<'JXA'
ObjC.import('AppKit')
function run(argv) {
  const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(argv[0]))
  if (!app.terminate) throw new Error('StandLock declined to quit')
}
JXA
    then
      break
    fi
  done
  for _ in {1..50}; do
    app_pids >/dev/null || return 0
    sleep 0.1
  done
  return 1
}

running_pid() {
  local pid
  for _ in {1..50}; do
    pid=$(app_pids || true)
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      sleep 2
      if [[ $(app_pids || true) == "$pid" ]]; then
        printf '%s\n' "$pid"
        return 0
      fi
    fi
    sleep 0.1
  done
  return 1
}

restore_previous_app() {
  local moved=false
  if [[ "$SWAPPING" == true && ! -e "$INCOMING" ]]; then
    if ! stop_app || ! mv -- "$APP" "$STAGE/Rejected.app"; then
      printf 'Rollback blocked. Recovery files are at %s\n' "$STAGE" >&2
      return 1
    fi
    moved=true
  fi
  if [[ -d "$STAGE/Previous.app" ]]; then
    if [[ -e "$APP" || -L "$APP" ]] || ! mv -- "$STAGE/Previous.app" "$APP"; then
      printf 'Rollback blocked. The previous app is at %s/Previous.app\n' "$STAGE" >&2
      return 1
    fi
    printf 'Restored %s\n' "$APP" >&2
  elif [[ "$moved" == true ]]; then
    printf 'Removed the unsuccessful first install at %s\n' "$APP" >&2
  fi
  if [[ "$WAS_RUNNING" == true ]] && ! app_pids >/dev/null; then
    open -a "$APP" && running_pid >/dev/null || printf 'Could not relaunch the restored app at %s\n' "$APP" >&2
  fi
}

cleanup_target() {
  local result=$? preserve=false
  trap - EXIT
  if [[ -n "$STAGE" ]]; then
    if [[ "$COMPLETED" == false ]] && ! restore_previous_app; then preserve=true; fi
    if [[ "$preserve" == false ]]; then rm -rf -- "$STAGE"; fi
  fi
  if [[ "$preserve" == false ]]; then rmdir -- "$LOCK"; fi
  exit "$result"
}
trap cleanup_target EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

build_is_older() {
  local LC_ALL=C incoming=$1 installed=$2
  # Compare normalized decimal strings without Bash integer limits.
  incoming=${incoming#"${incoming%%[!0]*}"}
  installed=${installed#"${installed%%[!0]*}"}
  [[ ${#incoming} -lt ${#installed} || ( ${#incoming} -eq ${#installed} && "$incoming" < "$installed" ) ]]
}

BUNDLE=StandLock.app
if [[ "$MODE" == rollback ]]; then
  ZIP=$BACKUP
  if [[ ! -f "$ZIP" ]]; then ZIP="$STATE/Previous.zip"; fi
  [[ -f "$ZIP" && ! -L "$ZIP" ]] || fail "no rollback package for $APP in $STATE"
  BUNDLE=${APP##*/}
else
  [[ $(sha256 "$ZIP") == "$DIGEST" ]] || fail 'target archive checksum mismatch'
fi
STAGE=$(mktemp -d "$STATE/stage.XXXXXX")
unpack_uat_app "$ZIP" "$STAGE/incoming" "$BUNDLE"
INCOMING="$STAGE/incoming/$BUNDLE"
if [[ "$MODE" == rollback ]]; then
  COMMIT=$(plist "$INCOMING" StandLockPreviewCommit)
fi
verify_uat_app "$INCOMING" "$COMMIT"
INCOMING_BUILD=$(plist "$INCOMING" CFBundleVersion)
[[ "$INCOMING_BUILD" =~ ^[0-9]+$ ]] || fail "expected a numeric build at $INCOMING"
if [[ "$MODE" == install && -e "$APP" ]]; then
  INSTALLED_BUILD=$(plist "$APP" CFBundleVersion)
  [[ "$INSTALLED_BUILD" =~ ^[0-9]+$ ]] || fail "expected a numeric build at $APP"
  if build_is_older "$INCOMING_BUILD" "$INSTALLED_BUILD"; then
    fail "refusing to install build $INCOMING_BUILD over installed build $INSTALLED_BUILD at $APP"
  fi
fi

if ! (verify_uat_app "$APP" "$COMMIT") >/dev/null 2>&1 ||
   [[ $(sha256 "$APP/Contents/MacOS/StandLock") != "$(sha256 "$INCOMING/Contents/MacOS/StandLock")" ]]; then
  if app_pids >/dev/null; then WAS_RUNNING=true; fi
  stop_app || fail "could not quit the running app at $APP"
  if [[ -e "$APP" ]]; then
    ditto -c -k --keepParent --rsrc --sequesterRsrc "$APP" "$STAGE/Previous.zip"
    mv -- "$APP" "$STAGE/Previous.app"
  fi
  SWAPPING=true
  [[ ! -e "$APP" && ! -L "$APP" ]] || fail "install path reappeared during replacement at $APP"
  mv -- "$INCOMING" "$APP"
fi

verify_uat_app "$APP" "$COMMIT"
VERSION=$(plist "$APP" CFBundleShortVersionString)
BUILD=$(plist "$APP" CFBundleVersion)
if ! app_pids >/dev/null; then open -a "$APP"; fi
PID=$(running_pid) || fail "the app at $APP did not stay running"
if [[ -f "$STAGE/Previous.zip" ]]; then mv -f -- "$STAGE/Previous.zip" "$BACKUP"; fi
COMPLETED=true

printf 'Installed %s %s (%s) %s at %s\n' "$UAT_BUNDLE_ID" "$VERSION" "$BUILD" "$COMMIT" "$APP"
printf 'Running PID %s from %s\n' "$PID" "$APP"
if [[ -f "$BACKUP" ]]; then printf 'Rollback package %s\n' "$BACKUP"; fi
