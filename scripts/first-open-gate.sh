#!/bin/bash
# The first-open gate: no PreviewMD DMG reaches users unless that exact file
# has just been opened as a new user would, on a clean Mac (NAR-1373).
#
#   scripts/first-open-gate.sh run <dmg>     install and open it in a fresh
#                                            macOS 13 VM; a pass writes a record
#   scripts/first-open-gate.sh check <dmg>   is there a pass for this exact file?
#   scripts/first-open-gate.sh run <dmg> --not-notarized
#                                            a local build: never writes a record
#
# macOS 13 is the oldest version PreviewMD supports. The VM is online, the DMG
# is quarantined like a browser download, and the app gets no arguments and no
# variables. What runs in it: tools/test-old-macos.sh. The VM is Apple silicon,
# so the Intel half of the app is not opened.
#
# `scripts/ship.sh` runs this before it drafts a release and checks the record
# again before it publishes the draft. SKIP_TESTS does not apply here.
# Records: ~/Library/Application Support/PreviewMD release checks/<sha256>.json,
# with the run's log beside it. A run that does not pass removes the record.
#
# Exit: 0 pass, 1 the app failed, 2 wrong usage, 3 could not be tested (no
# Tart, no image, no VM slot in 30 minutes, no network). Only 0 lets it ship.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
GATE_OS=ventura
RECORDS="$HOME/Library/Application Support/PreviewMD release checks"

usage() { echo "usage: $0 run <dmg> [--not-notarized] | check <dmg>" >&2; exit 2; }
[ $# -ge 2 ] || usage
CMD="$1" DMG="$2" EXTRA="${3:-}"
[ -f "$DMG" ] || { echo "first-open gate: no DMG at $DMG" >&2; exit 2; }
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"
RECORD="$RECORDS/$SHA.json"

check() {
    [ -f "$RECORD" ] || { echo "first-open gate: no pass on record for $(basename "$DMG") (sha256 $SHA)" >&2; return 1; }
    /usr/bin/python3 -I - "$RECORD" "$SHA" "$GATE_OS" <<'PY' || { echo "first-open gate: $RECORD is not a pass for sha256 $SHA" >&2; return 1; }
import json, sys
r = json.load(open(sys.argv[1]))
assert r["result"] == "pass" and r["sha256"] == sys.argv[2] and r["os"] == sys.argv[3], r
print("  first-open gate: passed on macOS %s at %s (sha256 %s)" % (r["macos"], r["at"], r["sha256"]))
PY
}

case "$CMD" in
    check) [ -z "$EXTRA" ] || usage; check; exit ;;
    run) [ -z "$EXTRA" ] || [ "$EXTRA" = --not-notarized ] || usage ;;
    *) usage ;;
esac

mkdir -p "$RECORDS" || exit 3
rm -f "$RECORD"
LOG="$RECORDS/$SHA.log"
WORK="$ROOT/build/first-open/$$"
echo "First open of $(basename "$DMG") (sha256 $SHA) on a clean macOS 13"
PREVIEWMD_VM_WORK="$WORK" tools/test-old-macos.sh "$GATE_OS" --pull --dmg "$DMG" ${EXTRA:+"$EXTRA"} 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}

if [ "$rc" != 0 ]; then
    for report in "$WORK/out/$GATE_OS"/*.ips; do
        [ -f "$report" ] && tools/old-macos/crash-summary.py "$report" | tee -a "$LOG"
    done
    [ "$rc" = 1 ] || rc=3
    echo "first-open gate: NOT PASSED (exit $rc). Log: $LOG" >&2
    exit "$rc"
fi
if [ -n "$EXTRA" ]; then echo "first-open gate: passed, no record written ($EXTRA)"; exit 0; fi

MACOS="$(sed -n 's/.*guest runs macOS \([0-9.]*\).*/\1/p' "$LOG" | head -1)"
# The file may not change between the test and its record.
[ "$(shasum -a 256 "$DMG" | cut -d' ' -f1)" = "$SHA" ] || { echo "first-open gate: $DMG changed during the run" >&2; exit 3; }
/usr/bin/python3 -I - "$RECORD" "$SHA" "$(basename "$DMG")" "$GATE_OS" "$MACOS" \
    "$(git rev-parse HEAD 2>/dev/null)" "$WORK/out/$GATE_OS" <<'PY' || exit 3
import json, sys, time
path, sha, dmg, os_name, macos, commit, shots = sys.argv[1:]
json.dump({"result": "pass", "sha256": sha, "dmg": dmg, "os": os_name, "macos": macos,
           "at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "gate_commit": commit,
           "screenshots": shots}, open(path, "w"), indent=2)
PY
check || exit 3
