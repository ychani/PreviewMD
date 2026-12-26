#!/bin/bash
# Opens the PreviewMD that people can download right now, as a new user would:
# the latest GitHub release's DMG, and the Homebrew cask, each in its own clean
# macOS 13 VM (tools/test-old-macos.sh). And its Read Aloud with the public
# Univocal, in a macOS 14 VM (tools/check-read-aloud.py): either app's release
# can break that. After every release and once a week.
#
#   tools/check-public-download.sh [dmg|brew|read-aloud]    all by default
#
# Before any VM: the DMG must be the file the release signer made, and the cask
# must name the same version and sha256. The weekly routine in Paperclip reads
# the RESULT lines and records them; a run that did not happen is not a pass.
#
# Exit: 0 pass, 1 a new user would be let down, 3 could not be tested even
# after one retry. A failure of the app itself is never retried.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
REPO=ychani/PreviewMD
OUTBOX=/Users/Shared/narnar-release/outbox/previewmd
OS=ventura
FLOWS=(dmg brew read-aloud)
case "${1:-}" in "") ;; dmg|brew|read-aloud) FLOWS=("$1") ;; *) echo "usage: $0 [dmg|brew|read-aloud]" >&2; exit 2 ;; esac

WORK="$ROOT/build/public-download/$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$WORK/download"
VERSION="?" SHA="?"
result() { echo "RESULT $(date +%Y-%m-%dT%H:%M:%S%z) $1 version=$VERSION sha256=$SHA $2"; }
quit() { result "all" "$2"; exit "$1"; }
fetch() { curl -fsSL --retry 3 --retry-all-errors --max-time 300 -o "$1" "$2"; }

# The way in from the README: releases/latest redirects to the newest tag.
latest="$(curl -fsSLI --retry 3 --retry-all-errors --max-time 60 -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")" \
    || quit 3 "NOT TESTED: github.com/$REPO/releases/latest did not answer"
VERSION="${latest##*/v}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || quit 1 "FAIL: releases/latest leads to $latest"
DMG="$WORK/download/PreviewMD-$VERSION.dmg"
fetch "$DMG" "https://github.com/$REPO/releases/download/v$VERSION/PreviewMD-$VERSION.dmg" \
    || quit 1 "FAIL: PreviewMD-$VERSION.dmg does not download"
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"
signed="$(awk -v f="PreviewMD-$VERSION.dmg" '{sub(/^\*?(\.\/)?/, "", $2)} $2 == f {print $1}' "$OUTBOX/$VERSION/SHA256SUMS" 2>/dev/null)"
[ -n "$signed" ] || quit 3 "NOT TESTED: no signer checksum for $VERSION in $OUTBOX"
[ "$SHA" = "$signed" ] || quit 1 "FAIL: the public DMG is not the signed one ($signed)"

fetch "$WORK/download/previewmd.rb" "https://raw.githubusercontent.com/ychani/homebrew-tap/HEAD/Casks/previewmd.rb" \
    || quit 3 "NOT TESTED: the cask in ychani/homebrew-tap did not download"
cask() { sed -n "s/^  $1 \"\(.*\)\"/\1/p" "$WORK/download/previewmd.rb"; }
[ "$(cask version) $(cask sha256)" = "$VERSION $SHA" ] \
    || quit 1 "FAIL: the Homebrew cask has $(cask version) $(cask sha256)"

one() {   # one dmg|brew|read-aloud: 0 pass, 1 app failed, 3 not tested
    local flow="$1" try rc args=(--brew)
    [ "$flow" = brew ] || args=(--dmg "$DMG")
    for try in 1 2; do
        if [ "$flow" = read-aloud ]; then tools/check-read-aloud.py "$DMG" >"$WORK/$flow.log" 2>&1
        else PREVIEWMD_VM_WORK="$WORK/$flow" tools/test-old-macos.sh "$OS" --pull "${args[@]}" >"$WORK/$flow.log" 2>&1; fi
        rc=$?
        [ "$rc" = 0 ] || [ "$rc" = 1 ] && break
    done
    for report in "$WORK/$flow/out/$OS"/*.ips; do
        [ -f "$report" ] && tools/old-macos/crash-summary.py "$report" >>"$WORK/$flow.log"
    done
    [ "$rc" = 0 ] || [ "$rc" = 1 ] || rc=3
    return "$rc"
}

# Side by side; when the Mac's two VM slots are taken, each waits its turn.
PIDS=()
for flow in "${FLOWS[@]}"; do one "$flow" & PIDS+=($!); done
worst=0
for i in "${!FLOWS[@]}"; do
    flow="${FLOWS[$i]}"
    wait "${PIDS[$i]}"; rc=$?
    echo "== $flow"; cat "$WORK/$flow.log"
    case "$rc" in
        0) result "$flow" PASS ;;
        1) result "$flow" "FAIL: see $WORK/$flow.log"; worst=1 ;;
        *) result "$flow" "NOT TESTED: see $WORK/$flow.log"; [ "$worst" = 1 ] || worst=3 ;;
    esac
done
exit "$worst"
