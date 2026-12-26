#!/bin/bash
# The guest half of tools/check-read-aloud.py, after Univocal's own setup phases
# (univocal: tools/first-open/guest.sh). Inside a throwaway macOS VM only.
#
#   guest.sh install <sha256>   the PreviewMD DMG as a browser saves it, app copied in
#   guest.sh open               first open, Univocal running: no crash, no question
#   guest.sh approve            Read Aloud: Univocal asks, Allow, heard, highlight moves
#   guest.sh reopen             quit, opened again: connected and reading, not asked
#   guest.sh reports            PreviewMD's crash reports
#
# Exit 0 is a pass; anything else is a failure and says why.
set -uo pipefail
D=/tmp/first-open; STEPS="$D/evidence/steps"; mkdir -p "$STEPS"
AX="$D/ax-drive"; ID=com.narnarlabs.previewmd; UNI=com.univocal.app
APP=/Applications/PreviewMD.app
DOC="$HOME/Documents/sample.md"
LOG="$HOME/Library/Logs/Univocal.log"        # what Univocal says of each connection
ASKS="“PreviewMD” wants to use Univocal"

reports() { find "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports -type f -iname 'previewmd*.ips' 2>/dev/null; }
grab() { screencapture -x -t jpg "$STEPS/$1.jpg" 2>/dev/null; }
since() { tail -n +$(( M + 1 )) "$LOG" 2>/dev/null; }
mark() { M=$(wc -l <"$LOG" 2>/dev/null | tr -d ' '); M=${M:-0}; }
no() {
    echo "Univocal's log since the step began:"; since | tail -15
    "$AX" dump "$ID" 2>&1 | head -30
    # macOS writes a crash report some seconds after the crash.
    pgrep -x PreviewMD >/dev/null || for _ in $(seq 30); do [ -n "$(reports)" ] && break; sleep 1; done
    reports | while IFS= read -r f; do echo "crash report: ${f##*/}"; cp "$f" "$STEPS/"; done
    grab failed; echo "$*"; exit 1
}
logged() {   # logged <pattern> [seconds]
    for _ in $(seq $(( ${2:-20} * 2 ))); do since | grep -qE "$1" && return 0; sleep 0.5; done; return 1
}
alive() {
    [ -z "$(reports)" ] || no "PreviewMD left a crash report"
    [ "$(pgrep -x PreviewMD)" = "$(cat "$D/previewmd.pid")" ] || no "PreviewMD is not the process that was opened"
    kill -0 "$(cat "$D/pid")" 2>/dev/null || no "Univocal is no longer running"
}
started() {
    for _ in $(seq 60); do pgrep -x PreviewMD >"$D/previewmd.pid" && return; sleep 0.5; done
    no "PreviewMD never ran"
}
asking() { "$AX" wait "$UNI" "$ASKS" "$1" >/dev/null 2>&1; }
hears() { exec "$D/audio" heard "BlackHole 2ch" 60 >"$D/heard" 2>&1; }

# The reading that has just been asked for: its sound, and the word highlight
# moving on through PreviewMD's own window (nothing over it is in the picture).
# $1 names the pictures, $2 is the listener started before.
follow() {
    local shots="$D/shots-$1" win i ok=; rm -rf "$shots"; mkdir -p "$shots"
    win=$("$D/probe" windows PreviewMD | awk -F'\t' '$2 == "sample.md" {print $1; exit}')
    [ -n "$win" ] || no "no PreviewMD window titled sample.md"
    for i in $(seq -w 1 100); do
        screencapture -x -o -l "$win" "$shots/$i.png" 2>/dev/null
        if [ $(( 10#$i % 5 )) = 0 ] && "$D/highlight" "$shots"/*.png >"$D/places"; then ok=1; break; fi
        sleep 0.3
    done
    grab "$1-screen"
    local lit; lit=$(awk 'NF == 3 && $2 ~ /^[0-9]+$/ {print $1}' "$D/places")
    [ -z "$lit" ] || { cp "$shots/$(head -1 <<<"$lit")" "$STEPS/$1-highlight-first.png"; cp "$shots/$(tail -1 <<<"$lit")" "$STEPS/$1-highlight-last.png"; }
    [ -n "$ok" ] || { tail -12 "$D/places"; no "the highlight did not move on through the text"; }
    wait "$2" || no "nothing was heard: $(cat "$D/heard")"
    echo "NOTE: heard: $(cat "$D/heard"); highlight: $(tail -1 "$D/places")"
    # To the end, so that a reading that breaks off half way does not pass.
    logged 'session .* ended reason=' 90 || no "the reading never ended"
    since | grep -q 'ended reason=finished' || no "the reading broke off: $(since | grep 'ended reason=')"
    echo "NOTE: Univocal: $(since | grep -o 'ended reason=.*' | tail -1)"
}

M=0
case "${1:-}" in
install)
    f="$HOME/Downloads/PreviewMD.dmg"; mv "$D/PreviewMD.dmg" "$f" || exit 1
    [ "$(shasum -a 256 "$f" | cut -d' ' -f1)" = "$2" ] || { echo "the DMG changed on its way into the guest"; exit 1; }
    # As tools/test-old-macos.sh: a browser's quarantine, and Finder's 0100.
    q="$(printf %x "$(date +%s)");Safari;"
    xattr -w com.apple.quarantine "0083;$q" "$f" || exit 1
    m=$(mktemp -d); hdiutil attach -nobrowse -readonly -mountpoint "$m" "$f" >/dev/null || { echo "the DMG does not open"; exit 1; }
    ditto "$m/PreviewMD.app" "$APP"; r=$?; hdiutil detach -quiet "$m"
    [ $r = 0 ] && xattr -w com.apple.quarantine "0183;$q" "$APP" || { echo "no PreviewMD.app in the DMG"; exit 1; }
    mkdir -p "$HOME/Documents" && cp "$D/sample.md" "$DOC" || exit 1
    echo "NOTE: PreviewMD $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist"), quarantined" ;;
open)
    kill -0 "$(cat "$D/pid")" 2>/dev/null || { echo "Univocal is not running before PreviewMD opens"; exit 1; }
    mark
    env -i HOME="$HOME" USER="$USER" PATH=/usr/bin:/bin nohup /usr/bin/open "$APP" >"$D/previewmd.out" 2>&1 &
    "$AX" press com.apple.coreservices.uiagent Open 90 >/dev/null || no "Gatekeeper did not offer Open"
    started
    "$AX" wait "$ID" "No file open" 30 >/dev/null || no "PreviewMD did not show its empty window"
    sleep 10; alive
    # Opening the app is not asking to be read to.
    ! asking 0 || no "Univocal asked for approval before Read Aloud was used"
    grab 10-first-open
    echo "NOTE: Gatekeeper's Open pressed; its window is up beside Univocal, no question asked" ;;
approve)
    open -a "$APP" "$DOC" || exit 1
    "$AX" wait "$ID" "Read Aloud" 20 >/dev/null || no "no Read Aloud button (is Univocal seen as not installed?)"
    sleep 2; mark
    "$AX" click "$ID" "Read Aloud" 20 >/dev/null || no "Read Aloud could not be clicked"
    asking 20 || no "Univocal did not ask to approve PreviewMD"
    "$AX" dump "$UNI" >"$STEPS/11-question.txt"; grab 11-question
    grep -q "Verified developer" "$STEPS/11-question.txt" || no "Univocal does not call PreviewMD verified: $(cat "$STEPS/11-question.txt")"
    ! since | grep -q "consent granted" || no "approved before Allow was clicked"
    hears & ear=$!
    "$AX" click "$UNI" Allow 5 >/dev/null || no "Allow could not be clicked"
    logged "consent granted identity=.*$ID" 10 || no "Allow did not approve PreviewMD"
    echo "NOTE: Univocal asked, Allow clicked: $(since | grep -o 'consent granted.*' | tail -1)"
    follow 12-first-read $ear; alive ;;
reopen)
    "$AX" quit "$ID" >/dev/null || no "PreviewMD did not quit"
    [ -z "$(reports)" ] || no "PreviewMD left a crash report on quitting"
    mark
    open -a "$APP" "$DOC" || exit 1
    started
    # It connects by itself, with the approval it saved, before any click.
    logged "welcome identity=.*$ID" 20 || no "PreviewMD did not reconnect after opening again"
    since | grep -q "hello client=.*$ID.*token=present" || no "it did not use its saved approval"
    echo "NOTE: reconnected by itself, with the saved approval"
    "$AX" wait "$ID" "Read Aloud" 20 >/dev/null || no "no Read Aloud button"
    sleep 2
    hears & ear=$!
    "$AX" click "$ID" "Read Aloud" 20 >/dev/null || no "Read Aloud could not be clicked"
    ! asking 3 || no "Univocal asked again"
    follow 13-second-read $ear; alive
    ! since | grep -q "consent" || no "approval came up again: $(since | grep consent)"
    echo "NOTE: not asked again" ;;
reports) reports | while IFS= read -r f; do echo "crash report: ${f##*/}"; cp "$f" "$STEPS/"; done ;;
*) echo "unknown phase ${1:-}"; exit 2 ;;
esac || exit 1
# The host counts a phase as passed only with this line.
echo "END ${1}"
