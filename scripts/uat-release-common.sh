UAT_BUNDLE_ID=com.yagizdokumaci.standlock.debug
PLIST_BUDDY=/usr/libexec/PlistBuddy

fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

plist() {
  "$PLIST_BUDDY" -c "Print :$2" "$1/Contents/Info.plist"
}

sha256() {
  shasum -a 256 < "$1" | cut -d ' ' -f 1
}

unpack_uat_app() {
  local zip=$1 directory=$2 bundle=${3:-StandLock.app} entries
  entries=$(zipinfo -1 "$zip") || fail "unreadable archive: $zip"
  [[ -n "$entries" ]] || fail "empty archive: $zip"
  if ! printf '%s\n' "$entries" | UAT_ARCHIVE_BUNDLE="$bundle" awk -F/ '
    BEGIN { bundle = ENVIRON["UAT_ARCHIVE_BUNDLE"] }
    $1 != bundle && !($1 == "__MACOSX" && ($2 == bundle || $2 == "")) { exit 1 }
    { for (i = 1; i <= NF; i++) if ($i == ".." || $i == ".") exit 1 }
  '; then
    fail "expected a single $bundle in $zip"
  fi
  mkdir -p "$directory"
  ditto -x -k "$zip" "$directory"
  [[ -d "$directory/$bundle" && ! -L "$directory/$bundle" ]] || fail "missing app bundle"
}

verify_uat_app() {
  local app=$1 commit=$2 signature
  [[ $(plist "$app" CFBundleIdentifier) == "$UAT_BUNDLE_ID" ]] || fail "unexpected bundle identifier at $app"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail "invalid source commit at $app"
  [[ $(plist "$app" StandLockPreviewCommit) == "$commit" ]] || fail "unexpected source commit at $app"
  [[ $(plist "$app" CFBundleExecutable) == StandLock ]] || fail "unexpected executable name at $app"
  [[ -x "$app/Contents/MacOS/StandLock" ]] || fail "missing executable at $app"
  [[ $(file -b "$app/Contents/MacOS/StandLock") == 'Mach-O 64-bit executable arm64'* ]] || fail "expected an arm64 executable at $app"
  signature=$(codesign -dv --verbose=4 "$app" 2>&1) || fail "could not read signature at $app"
  grep -Fxq "Identifier=$UAT_BUNDLE_ID" <<< "$signature" || fail "unexpected signing identifier at $app"
  grep -Fxq 'Signature=adhoc' <<< "$signature" || fail "expected an ad hoc signature at $app"
  codesign --verify --deep --strict "$app" || fail "signature verification failed at $app"
}
