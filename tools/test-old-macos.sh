#!/bin/bash
# PreviewMD's first run on older macOS, in throwaway Tart VMs.
#
#   tools/test-old-macos.sh [os...] [--pull] [--keep] [--gui]
#                           [--dmg PATH [--not-notarized] | --brew]
#
#   os: ventura (13, the minimum), sonoma (14), sequoia (15), or all (the
#   default: those three). tahoe (26) runs only when named. An OS whose image
#   is not on this Mac is skipped, unless named: then it fails. --pull fetches a missing image (~25 GB each, once).
#   --keep keeps each VM afterwards; --gui shows its screen.
#   PREVIEWMD_APP=<path to PreviewMD.app> tests that bundle (a signed or
#   notarized release build) instead of building one.
#   --dmg tests the app inside that DMG, installed and opened the way a browser
#   download is: quarantined, through macOS's "downloaded from the Internet"
#   prompt. --not-notarized leaves the quarantine out, for a local build that
#   Gatekeeper would refuse. --brew installs the published cask in the guest
#   (`brew install --cask ychani/tap/previewmd`) and opens it the same way.
#   scripts/first-open-gate.sh and tools/check-public-download.sh use these.
#   PREVIEWMD_VM_WORK=<folder> replaces build/old-macos.
#
#   PREVIEWMD_FLOWS="launch read_aloud" runs only those flows, while working on
#   one; not with a download (--dmg, --brew), where every flow must run.
#
#   Exit: 0 all passed, 1 the app failed, 2 wrong usage, 3 the first failure
#   was the test's own (no image, no VM slot, no boot, no network), so the app
#   was not judged. Only 0 is a pass.
#
# Needs Tart (brew install openai/tools/tart). The images are Cirrus Labs'
# ghcr.io/cirruslabs/macos-<os>-base (base, not vanilla: only base carries the
# guest agent `tart exec` needs). Each run boots a copy-on-write clone, in
# seconds, and deletes it. Nothing is granted on this Mac: the guest is
# driven with `tart exec`, and the guest agent may read window titles and the
# screen there and click (granted by this script in the macOS 13 guest, whose
# image does not come with it).
#
# Flows, in a Mac that has never seen PreviewMD, the app installed in
# /Applications the way the DMG puts it:
#   launch      the first launch: one window, titled PreviewMD, with the
#               "No file open" empty state
#   open-file   `open -a` on a .md (Finder's Open With): the window takes its
#               name and the preview shows it rendered, not as raw Markdown
#   open-folder `open -a` on a folder: the sidebar lists its files, the first
#               one is selected and rendered, and the workspace is remembered
#   quicklook   the first launch registered the Quick Look extension
#               (pluginkit), and Quick Look renders a .md through it: the
#               extension logs its render and the panel shows the HTML. (Not
#               `qlmanage -t`: PreviewMD has no thumbnail extension, so that
#               draws macOS's plain-text thumbnail and never calls ours.)
#   read-aloud  without Univocal, and with one too old, the toolbar button is a
#               speaker with the words "Read Aloud", whole at the smallest
#               window size with the sidebar open, in light and dark; it is
#               named for VoiceOver, and a click offers the download. With a
#               new enough Univocal (a stand-in, never started) there are no
#               words. (Needs a PreviewMD after 0.5.3; skipped on that one.)
#   crashes     at the end, no crash report from any of it
# Each saves a PNG of the screen at every checked state under
# build/old-macos/out/<os>/<flow>/; any wrong state fails the run.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

ALL_OSES=(ventura sonoma sequoia)
OSES=() NAMED=0 PULL=0 KEEP=0 GUI=0 DMG="" BREW=0 NOTARIZED=1
usage() { echo "usage: $0 [ventura|sonoma|sequoia|tahoe|all] [--pull] [--keep] [--gui] [--dmg PATH [--not-notarized] | --brew]" >&2; exit 2; }
while (( $# )); do
    case "$1" in
        ventura|sonoma|sequoia|tahoe) OSES+=("$1"); NAMED=1 ;;
        all) OSES+=("${ALL_OSES[@]}") ;;
        --pull) PULL=1 ;;
        --keep) KEEP=1 ;;
        --gui) GUI=1 ;;
        --dmg) shift; DMG="${1:-}"; [ -n "$DMG" ] || usage ;;
        --not-notarized) NOTARIZED=0 ;;
        --brew) BREW=1 ;;
        *) usage ;;
    esac
    shift
done
[ -z "$DMG" ] || [ -f "$DMG" ] || { echo "no DMG at $DMG" >&2; exit 2; }
[ -z "$DMG" ] || (( ! BREW )) || usage
(( NOTARIZED )) || [ -n "$DMG" ] || usage
# The app arrives as a download (from a DMG or Homebrew), not as a bundle.
DOWNLOAD=0; if [ -n "$DMG" ] || (( BREW )); then DOWNLOAD=1; fi
FLOWS="launch open_file open_folder quicklook read_aloud"
(( DOWNLOAD )) || FLOWS="${PREVIEWMD_FLOWS:-$FLOWS}"
(( ${#OSES[@]} )) || OSES=("${ALL_OSES[@]}")

command -v tart >/dev/null || { echo "needs Tart: brew install openai/tools/tart (and add it to ~/dotfiles/Brewfile)" >&2; exit 3; }

WORK="${PREVIEWMD_VM_WORK:-$ROOT/build/old-macos}"
mkdir -p "$WORK"
SHARE="$WORK/share"   # read-only in the guest: the app, the probe, the fixtures
OUT="$WORK/out"       # read-write in the guest: the screenshots and logs
APP_SRC="${PREVIEWMD_APP:-$WORK/dist/PreviewMD.app}"

FAILED=() SKIPPED=()
FIRST_FAIL=""   # app | test: whose fault the first failure was (the exit code)
fail_as() { FAILED+=("$2"); [ -n "$FIRST_FAIL" ] || FIRST_FAIL="$1"; }
BLOCKED=0
# step "<name>" <command...>: ok or FAIL, with the output's tail. KIND=test
# marks a step that says nothing about the app when it fails.
KIND=app
step() {
    local name="$1"; shift
    printf '%-52s ' "$name"
    if (( BLOCKED )); then echo "BLOCKED (an earlier step it needs failed)"; FAILED+=("$OS_LABEL$name"); return; fi
    local out
    if out=$("$@" 2>&1); then
        echo "ok"
        echo "$out" | grep '^NOTE:' | sed 's/^NOTE:/    note:/' || true
    else
        echo "FAIL"
        echo "$out" | tail -20 | sed 's/^/    /'
        fail_as "$KIND" "$OS_LABEL$name"
    fi
}
test_step() { KIND=test; step "$@"; KIND=app; }
failed() { [[ " ${FAILED[*]-} " == *" $OS_LABEL$1 "* ]]; }

image_for() { echo "ghcr.io/cirruslabs/macos-$1-base:latest"; }
major_for() { case "$1" in ventura) echo 13 ;; sonoma) echo 14 ;; sequoia) echo 15 ;; tahoe) echo 26 ;; esac; }
image_local() { tart list --source oci -q 2>/dev/null | grep -qx "$(image_for "$1")"; }

VM="" RUN_PID="" OS="" OS_LABEL=""
# Runs a bash script in the guest as its logged-in user, with helpers:
#   shot <flow> <name>      the whole screen to out/<os>/<flow>/<name>.png
#   wait_title <title>      until PreviewMD has a window of that title (20 s)
#   alive                   PreviewMD is still the process the first launch
#                           started, and left no crash report
# Only .ips files are crashes: macOS also writes .diag for heavy disk use.
GUEST_LIB='
S="/Volumes/My Shared Files/pmd"; O="/Volumes/My Shared Files/out"
APP=/Applications/PreviewMD.app; FX="$HOME/pmd-fixtures"; PROBE="$S/probe"
crash_files() { ls "$HOME/Library/Logs/DiagnosticReports"/* /Library/Logs/DiagnosticReports/* 2>/dev/null | grep -i "/previewmd[^/]*\.ips$"; }
shot() { mkdir -p "$1" && screencapture -x "$1/$2.png" && echo "NOTE: saved $1/$2.png"; }
titles() { "$PROBE" windows PreviewMD 2>/dev/null | cut -f2; }
wait_title() {
    for _ in $(seq 40); do titles | grep -qxF "$1" && return 0; sleep 0.5; done
    echo "no PreviewMD window titled \"$1\"; its windows: [$(titles | paste -sd "|" -)]"; return 1
}
crashes() { crash_files | sed "s|.*/||"; }
alive() {
    local c; c=$(crashes); [ -z "$c" ] || { echo "crash report: $c"; return 1; }
    pgrep -x PreviewMD >/dev/null || { echo "PreviewMD is not running"; return 1; }
    [ ! -s /tmp/pmd-first.pid ] || [ "$(pgrep -x PreviewMD)" = "$(cat /tmp/pmd-first.pid)" ] \
        || { echo "PreviewMD is no longer the process the first launch started"; return 1; }
}
# After a launch that showed no window: macOS writes the report some seconds
# after the crash.
await_crash() {
    for _ in $(seq 20); do [ -n "$(crashes)" ] && { echo "crash report: $(crashes)"; return; }; sleep 1; done
    echo "(no crash report within 20 s)"
}
'
# On this Mac, not in the guest: each text is in what OCR reads in the PNG.
# (macOS 13's own text recognition misses most of a full screen.)
ocr() { "$WORK/probe" ocr "$OUT/$OS/$1" 2>/dev/null; }
seen() {
    local png="$1" text read bad=0; shift
    read=$(ocr "$png")
    grep -qE "is requesting|would like to" <<<"$read" && { echo "a system prompt covers the screen"; bad=1; }
    for text in "$@"; do
        grep -qF "$text" <<<"$read" || { echo "not on screen: \"$text\""; bad=1; }
    done
    (( bad )) && { echo "OCR of $(basename "$png") read:"; sed "s/^/  | /" <<<"$read" | head -40; }
    return $bad
}

# look <flow> <name> <text>...: photographs the screen until it shows every
# text, up to 30 s: a VM's first web view takes a while on a busy Mac. The
# last picture is the one kept, and judged.
look() {
    local flow="$1" name="$2" start=$SECONDS out; shift 2
    while :; do
        out=$(guest "shot $flow $name") || { echo "no screenshot: $out"; return 1; }
        seen "$flow/$name.png" "$@" >/dev/null && break
        (( SECONDS - start < 30 )) || { echo "$out"; echo "still not right after 30 s:"; seen "$flow/$name.png" "$@"; return 1; }
        sleep 1
    done
    echo "$out, right after $((SECONDS - start)) s"
}

# Bounded, so a prompt nobody can click fails the step instead of hanging.
guest() { perl -e 'alarm shift; exec @ARGV' "${GUEST_SECONDS:-180}" tart exec "$VM" /bin/bash -c "$GUEST_LIB
OUT_OS=\"\$O/$OS\"; cd \"\$OUT_OS\" || exit 1
$1"; }

stop_vm() {
    [ -n "$VM" ] || return 0
    tart stop "$VM" >/dev/null 2>&1
    [ -n "$RUN_PID" ] && wait "$RUN_PID" 2>/dev/null
    if (( KEEP )); then
        echo "    kept: tart run $VM   (delete with: tart delete $VM)"
    else
        tart delete "$VM" >/dev/null 2>&1
    fi
    VM="" RUN_PID=""
}
trap stop_vm EXIT
trap 'exit 130' INT TERM

boot() {
    # The PID keeps a release's run and the weekly check off each other's VM.
    VM="previewmd-run-$OS-$$"
    test_step "fresh VM cloned" bash -c 'tart delete "$2" >/dev/null 2>&1; tart clone "$1" "$2"' _ "$(image_for "$OS")" "$VM"
    failed "fresh VM cloned" && BLOCKED=1
    if (( ! BLOCKED )); then
        local graphics=(--no-graphics) told=0 deadline=$((SECONDS + 1800)); (( GUI )) && graphics=()
        # macOS runs at most two VMs at once, and other checkouts' tests use
        # the same Mac: wait for a free slot (up to 30 minutes) rather than
        # fail. A busy Mac can take many seconds to refuse, so a VM has its
        # slot once the guest answers, not once it has stayed up a while.
        while :; do
            tart run ${graphics[@]+"${graphics[@]}"} --dir="pmd:$SHARE:ro" --dir="out:$OUT" "$VM" \
                >"$WORK/tart-$OS.log" 2>&1 &
            RUN_PID=$!
            for _ in $(seq 90); do
                sleep 2
                kill -0 "$RUN_PID" 2>/dev/null || break
                tart exec "$VM" true >/dev/null 2>&1 && break 2
            done
            kill -0 "$RUN_PID" 2>/dev/null && break
            grep -q "exceeds the system limit" "$WORK/tart-$OS.log" || break
            wait "$RUN_PID" 2>/dev/null
            (( told )) || echo "    waiting for a free VM slot ($(grep -o 'other running VMs: .*' "$WORK/tart-$OS.log")"
            told=1; (( SECONDS > deadline )) && break
            sleep 5
        done
    fi
    # The guest agent answers once the guest has booted and logged in.
    test_step "guest boots" bash -c '
        for _ in $(seq 5); do
            kill -0 "$2" 2>/dev/null || { echo "tart run exited:"; cat "$3"; exit 1; }
            tart exec "$1" true >/dev/null 2>&1 && exit 0
            sleep 2
        done
        echo "no answer from the guest agent"; exit 1' _ "$VM" "${RUN_PID:-0}" "$WORK/tart-$OS.log"
    failed "guest boots" && BLOCKED=1
    test_step "guest is macOS $(major_for "$OS")" guest '
        v=$(sw_vers -productVersion); echo "NOTE: guest runs macOS $v ($(uname -m))"
        [ "${v%%.*}" = '"$(major_for "$OS")"' ]'
    failed "guest is macOS $(major_for "$OS")" && BLOCKED=1
}

# The test's own hands and eyes in the guest, not the app's. The macOS 13 image
# does not give its agent Accessibility and Screen Recording, and macOS will
# not hold a grant for that unsigned binary, so it is signed, granted and
# restarted, all inside the throwaway VM. This runs before the first
# screenshot: one taken without the grant leaves a prompt on the screen.
helper_access() {
    test_step "test helper may see and click" helper_access_steps
    failed "test helper may see and click" && BLOCKED=1
}
helper_access_steps() {
    # The macOS 13 image also wakes up in the past.
    guest "sudo -n date -u $(date -u +%m%d%H%M%Y.%S) >/dev/null" || return 1
    guest '"$PROBE" access' >/dev/null 2>&1 && return 0
    guest '
        agent=$(realpath "$(ps -axo comm= | grep -m1 "/tart-guest-agent$")") || { echo "tart-guest-agent not found running"; exit 1; }
        cp "$agent" /tmp/agent && codesign -s - -f -i tart-guest-agent /tmp/agent 2>/dev/null || exit 1
        sudo -n cp /tmp/agent "$agent.new" && sudo -n mv -f "$agent.new" "$agent" || exit 1
        for client in "$agent" /opt/homebrew/bin/tart-guest-agent; do
            for service in kTCCServiceAccessibility kTCCServicePostEvent kTCCServiceScreenCapture; do
                sudo -n sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "INSERT OR REPLACE INTO access
                    (service, client, client_type, auth_value, auth_reason, auth_version, flags)
                    VALUES (\"$service\", \"$client\", 1, 2, 4, 1, 0)" || exit 1
            done
        done
        sudo -n killall tccd; true' || return 1
    # Restarting the agent cuts this very connection.
    GUEST_SECONDS=10 guest 'launchctl kickstart -k "gui/$(id -u)/org.cirruslabs.tart-guest-agent"' >/dev/null 2>&1
    local ok=0
    for _ in $(seq 20); do   # three in a row: tccd may answer yes while it restarts
        if GUEST_SECONDS=10 guest '"$PROBE" access' >/dev/null 2>&1; then ok=$((ok + 1)); else ok=0; fi
        [ "$ok" = 3 ] && { echo "NOTE: granted to the test agent in this VM"; return 0; }
        sleep 1
    done
    guest '"$PROBE" access'; return 1
}

# A new user's Mac is online, so this one must be.
online() {
    test_step "guest is online" guest '
        for _ in $(seq 30); do curl -sfI -m 10 -o /dev/null https://github.com && exit 0; sleep 2; done
        echo "the guest cannot reach https://github.com"; exit 1'
    failed "guest is online" && BLOCKED=1
}

# The base image opens System Settings at login (and Terminal, on 26, which can
# cover the Quick Look panel); close them so each screenshot
# shows PreviewMD alone. Then the app, as the DMG installs it, and the
# fixtures in the guest's own home (not on the share: Finder-like paths).
install_app() {
    step "app installed in /Applications" guest '
        pkill -x "System Settings"; pkill -x Terminal; sleep 1
        # --dmg and --brew install in a step of their own, after this one.
        if [ '"$DOWNLOAD"' = 0 ]; then rm -rf "$APP" && ditto "$S/PreviewMD.app" "$APP" || exit 1; fi
        rm -rf "$FX" && ditto "$S/fixtures" "$FX" || exit 1
        defaults delete com.narnarlabs.previewmd >/dev/null 2>&1
        # macOS 15 asks again, over the window, whether the guest agent may
        # keep capturing the screen. Pre-approve it, as a Mac would after a
        # click on Allow; replayd rereads its approvals when restarted.
        if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ]; then
            agent=$(ps -axo comm= | grep -m1 "/tart-guest-agent$")
            [ -n "$agent" ] || { echo "tart-guest-agent not found running"; exit 1; }
            # Keyed by the resolved binary (Homebrew Cellar), not the symlink.
            agent=$(realpath "$agent") || exit 1
            far="3024-01-01T00:00:00Z"
            defaults write "$HOME/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals" \
                "$agent" -dict kScreenCaptureApprovalLastAlerted -date "$far" \
                kScreenCaptureApprovalLastUsed -date "$far" kScreenCapturePrivacyHintDate -date "$far" || exit 1
            killall replayd 2>/dev/null
        fi
        # A Mac that has never seen PreviewMD has no extension of ours yet.
        reg=$(pluginkit -m -i com.narnarlabs.previewmd.quicklook)
        [ -z "$reg" ] || { echo "Quick Look extension registered before the first launch: $reg"; exit 1; }'
    failed "app installed in /Applications" && BLOCKED=1
}

# --dmg: the browser download. The DMG gets the quarantine flag, macOS passes
# it to what is copied out, and 0100 is what Finder adds on a drag to
# /Applications (without it macOS runs a translocated copy).
install_dmg() {
    step "installed from the DMG, as a download" guest '
        D="$HOME/Downloads/PreviewMD.dmg"; cp "$S/PreviewMD.dmg" "$D" || exit 1
        got=$(shasum -a 256 "$D" | cut -d" " -f1)
        [ "$got" = '"$DMG_SHA"' ] || { echo "the DMG in the guest has sha256 $got"; exit 1; }
        echo "NOTE: DMG sha256 $got"
        q="$(printf %x "$(date +%s)");Safari;"
        [ '"$NOTARIZED"' = 0 ] || xattr -w com.apple.quarantine "0083;$q" "$D" || exit 1
        M=$(hdiutil attach -nobrowse -readonly "$D" | awk -F"\t" "/\/Volumes\//{print \$NF}")
        [ -d "$M/PreviewMD.app" ] || { echo "no PreviewMD.app in the DMG (mounted at $M)"; exit 1; }
        ditto "$M/PreviewMD.app" "$APP"; rc=$?; hdiutil detach -quiet "$M"; [ $rc = 0 ] || exit 1
        [ '"$NOTARIZED"' = 0 ] && { echo "NOTE: not notarized: installed without the quarantine flag"; exit 0; }
        xattr -w com.apple.quarantine "0183;$q" "$APP"'
    failed "installed from the DMG, as a download" && BLOCKED=1
}

install_brew() {
    GUEST_SECONDS=900 step "brew install --cask ychani/tap/previewmd" guest '
        export PATH=/opt/homebrew/bin:$PATH HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1
        echo "NOTE: $(brew --version | head -1)"
        brew install --cask ychani/tap/previewmd >brew-install.log 2>&1 || { tail -15 brew-install.log; exit 1; }
        [ -d "$APP" ] || { echo "brew installed no $APP"; exit 1; }
        echo "NOTE: $(brew list --cask --versions previewmd), quarantine $(xattr -p com.apple.quarantine "$APP" 2>/dev/null || echo none)"'
    failed "brew install --cask ychani/tap/previewmd" && BLOCKED=1
}

flow_launch() {
    step "launch: first window, empty state" launch_steps
    failed "launch: first window, empty state" && BLOCKED=1
}
launch_steps() {
    guest '
        rm -f /tmp/pmd-first.pid
        if xattr -p com.apple.quarantine "$APP" >/dev/null 2>&1; then
            # macOS holds a downloaded app until Open is clicked, and `open`
            # waits with it. A refusal has no Open button.
            nohup open "$APP" >/dev/null 2>&1 &
            for _ in $(seq 40); do [ -n "$("$PROBE" texts CoreServicesUIAgent)" ] && break; sleep 0.5; done
            sleep 1; shot launch 0-download-prompt
            "$PROBE" texts CoreServicesUIAgent >launch/download-prompt.txt
            "$PROBE" press CoreServicesUIAgent Open 5 \
                || { echo "macOS shows no Open button; its prompt reads:"; cat launch/download-prompt.txt; exit 1; }
            echo "NOTE: clicked Open on the \"downloaded from the Internet\" prompt"
        elif [ '"$DOWNLOAD$NOTARIZED"' = 11 ]; then
            echo "the downloaded app carries no quarantine flag: not what a new user opens"; exit 1
        else
            open "$APP" || exit 1
        fi
        wait_title PreviewMD || { await_crash; exit 1; }
        pgrep -x PreviewMD >/tmp/pmd-first.pid
        n=$(titles | wc -l | tr -d " ")
        [ "$n" = 1 ] || { echo "expected one window, found $n: [$(titles | paste -sd "|" -)]"; exit 1; }
        true' || return 1
    look launch 1-empty-window "No file open" "Open a Markdown file or folder to get started" || return 1
    guest alive
}

flow_open_file() {
    step "open-file: sample.md opens and renders" open_file_steps
}
open_file_steps() {
    guest '
        open -a "$APP" "$FX/sample.md" || exit 1
        wait_title sample.md || exit 1
        true' || return 1
    # Rendered: the heading and bold text without their Markdown marks.
    look open-file 1-sample-rendered "First-run check" "Rendered bold text" "Fenced code stays monospaced" || return 1
    local raw; raw=$(ocr open-file/1-sample-rendered.png | grep -E "^#|\*\*")
    [ -z "$raw" ] || { echo "raw Markdown on screen: $raw"; return 1; }
    guest '
        recents=$(defaults read com.narnarlabs.previewmd RecentFileURLs 2>/dev/null)
        grep -q "sample.md" <<<"$recents" || { echo "sample.md not in recents: $recents"; exit 1; }
        alive'
}

flow_open_folder() {
    step "open-folder: notes/ lists, selects, renders" open_folder_steps
}
open_folder_steps() {
    guest '
        open -a "$APP" "$FX/notes" || exit 1
        wait_title alpha.md || exit 1
        true' || return 1
    # The sidebar lists the folder (names without .md); the first file is
    # selected and rendered.
    look open-folder 1-folder-open "notes" "guides" "alpha.md" "beta" "Alpha note heading" || return 1
    guest '
        defaults read com.narnarlabs.previewmd WorkspaceRootBookmarks >/dev/null 2>&1 \
            || { echo "the folder was not saved as the workspace"; exit 1; }
        alive'
}

flow_quicklook() {
    # The first launch is what registers the extension, as for a customer.
    step "quicklook: extension registered and enabled" guest '
        reg=$(pluginkit -m -v -i com.narnarlabs.previewmd.quicklook)
        echo "$reg" | sed "s/^ */NOTE: /"
        grep -qF "$APP/Contents/PlugIns/PreviewMD-QL.appex" <<<"$reg" \
            || { echo "not registered from $APP: [$reg]"; exit 1; }
        # "-" in front means the user (or the system) turned it off.
        ! grep -qE "^ *-" <<<"$reg" || { echo "registered but disabled: $reg"; exit 1; }'
    failed "quicklook: extension registered and enabled" && BLOCKED=1
    step "quicklook: sample.md previews through it" quicklook_steps
}
quicklook_steps() {
    guest '
        rm -f /tmp/pmd-first.pid
        pkill -x PreviewMD; sleep 1
        log stream --level info --predicate "subsystem == \"com.narnarlabs.previewmd.quicklook\"" >ql.log 2>&1 &
        LP=$!; sleep 2
        nohup qlmanage -p "$FX/sample.md" >qlmanage.log 2>&1 </dev/null &
        ok=0
        for _ in $(seq 40); do grep -q "providePreview: rendered [0-9]* bytes of HTML" ql.log && { ok=1; break; }; sleep 0.5; done
        kill $LP 2>/dev/null; wait $LP 2>/dev/null
        mkdir -p quicklook; mv ql.log qlmanage.log quicklook/ 2>/dev/null
        (( ok )) || { echo "PreviewMD-QL never rendered sample.md; its log:"; cat quicklook/ql.log; exit 1; }
        grep -q "providePreview: sample.md" quicklook/ql.log || { echo "the render was not of sample.md"; exit 1; }
        grep "rendered" quicklook/ql.log | sed "s/.*providePreview: /NOTE: PreviewMD-QL /"' || return 1
    look quicklook 1-sample-preview "First-run check" "Rendered bold text" || return 1
    guest '
        pkill -f "qlmanage -p"
        c=$(crashes); [ -z "$c" ] || { echo "crash report: $c"; exit 1; }'
}

# Runs last: it quits and reopens PreviewMD, and installs stand-in Univocals.
flow_read_aloud() {
    step "read-aloud: button says so without Univocal" read_aloud_steps missing Light
    step "read-aloud: the same in dark" read_aloud_steps missing Dark
    step "read-aloud: the same with an old Univocal" read_aloud_steps outdated Light
    step "read-aloud: icon alone with Univocal" read_aloud_steps installed Light
}
read_aloud_steps() {
    local state="$1" look="$2" version="" name out text
    name="$state-$(tr LD ld <<<"$look")"
    case "$state" in outdated) version=0.3.10 ;; installed) version=0.3.43 ;; esac
    out=$(guest '
        have=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
        [ '"$DOWNLOAD"' = 0 ] || [ "$have" != 0.5.3 ] || { echo "SKIP"; exit 0; }
        pkill -x PreviewMD; for _ in $(seq 20); do pgrep -x PreviewMD >/dev/null || break; sleep 0.25; done
        "$PROBE" theme '"$look"' || exit 1
        U=/Applications/Univocal.app; rm -rf "$U"
        if [ -n "'"$version"'" ]; then
            mkdir -p "$U/Contents/MacOS" && printf "#!/bin/sh\n" >"$U/Contents/MacOS/Univocal" && chmod +x "$U/Contents/MacOS/Univocal"
            for kv in "CFBundleIdentifier string com.univocal.app" "CFBundleExecutable string Univocal" \
                      "CFBundlePackageType string APPL" "CFBundleShortVersionString string '"$version"'"; do
                /usr/libexec/PlistBuddy -c "Add $kv" "$U/Contents/Info.plist" >/dev/null || exit 1
            done
            /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$U"
        fi
        open -a "$APP" "$FX/notes" || exit 1
        wait_title alpha.md || exit 1
        size=$("$PROBE" resize PreviewMD 100 100) || exit 1
        echo "NOTE: smallest window $size"
        [ "${size%%x*}" -le 1000 ] || { echo "the window did not shrink: $size"; exit 1; }
        # By position: OCR misses dim toolbar words in dark.
        for v in Preview Split Edit "Show Table of Contents"; do "$PROBE" button PreviewMD "$v" >/dev/null || exit 1; done
        b=$("$PROBE" button PreviewMD "Read Aloud") || { echo "$b"; exit 1; }
        echo "NOTE: VoiceOver: $b"
        grep -q "| enabled |" <<<"$b" || { echo "the button is disabled"; exit 1; }
        # About 42 points as an icon, 120 with the words.
        w=${b##* }; if [ '"$state"' = installed ]; then [ "$w" -lt 80 ]; else [ "$w" -ge 80 ]; fi \
            || { echo "wrong width for this state: $w"; exit 1; }') || { echo "$out"; return 1; }
    [ "$out" != SKIP ] || { echo "NOTE: skipped: 0.5.3 has the old button"; return 0; }
    echo "$out"
    if [ "$state" = installed ]; then
        look read-aloud "$name" "Alpha note heading" || return 1
        ! ocr "read-aloud/$name.png" | grep -qF "Read Aloud" || { echo "the button has words"; return 1; }
        return 0
    fi
    look read-aloud "$name" "Read Aloud" "Alpha note heading" || return 1
    # Judged in the guest, whose screen it is.
    out=$(guest '"$PROBE" shade read-aloud/'"$name"'.png') || { echo "$out"; return 1; }
    [ "$out" = "$(tr LD ld <<<"$look")" ] || { echo "wanted $look, the window is $out"; return 1; }
    guest '"$PROBE" press PreviewMD "Read Aloud"' || return 1
    text="Read aloud requires the Univocal app."
    [ "$state" = missing ] || text="Read aloud requires Univocal 0.3.29"   # OCR splits the line here
    look read-aloud "$name-clicked" "$text" "Download"
}

# Reports land some seconds after a crash, so the last word comes late.
no_crashes() {
    step "no crash report from any of it" guest '
        sleep 10; c=$(crashes); [ -z "$c" ] || { echo "crash report: $c"; exit 1; }'
}

collect() {
    guest '
        crash_files | while IFS= read -r f; do cp "$f" "$OUT_OS/"; done; true' >/dev/null 2>&1
    echo "    screenshots: ${OUT#"$ROOT/"}/$OS/"
}

echo "== host"
OS_LABEL=""
DMG_SHA=""
if (( DOWNLOAD )); then
    [ -z "$DMG" ] || DMG_SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
elif [ -n "${PREVIEWMD_APP:-}" ]; then
    step "app given: $PREVIEWMD_APP" test -x "$APP_SRC/Contents/MacOS/PreviewMD"
else
    step "app builds (make app)" make app DIST_DIR="$WORK/dist"
fi
failed "app builds (make app)" && BLOCKED=1
failed "app given: ${PREVIEWMD_APP:-}" && BLOCKED=1
test_step "guest probe builds (macOS 13, arm64)" \
    swiftc -O -target arm64-apple-macos13 tools/old-macos/probe.swift -o "$WORK/probe"
failed "guest probe builds (macOS 13, arm64)" && BLOCKED=1
test_step "shared folder staged" bash -c '
    rm -rf "$1" && mkdir -p "$1" "$2" || exit 1
    if [ -n "$5" ]; then cp "$5" "$1/PreviewMD.dmg" || exit 1
    elif [ "$6" = 0 ]; then ditto "$3" "$1/PreviewMD.app" || exit 1; fi
    cp "$4" "$1/probe" && ditto tools/old-macos/fixtures "$1/fixtures"' \
    _ "$SHARE" "$OUT" "$APP_SRC" "$WORK/probe" "$DMG" "$DOWNLOAD"
failed "shared folder staged" && BLOCKED=1
HOST_BLOCKED=$BLOCKED

RAN=()
for OS in "${OSES[@]}"; do
    OS_LABEL="$OS: "
    echo "== macOS $(major_for "$OS") ($OS)"
    BLOCKED=$HOST_BLOCKED
    if ! image_local "$OS"; then
        if (( PULL )); then
            echo "pulling $(image_for "$OS") (~25 GB, once)…"
            tart pull "$(image_for "$OS")" || { fail_as test "$OS: image pull"; continue; }
        elif (( NAMED )); then
            echo "no $(image_for "$OS") on this Mac: add --pull to fetch it (~25 GB)"
            fail_as test "$OS: no image"; continue
        else
            echo "skipped: no $(image_for "$OS") on this Mac (--pull fetches it, ~25 GB)"
            SKIPPED+=("$OS"); continue
        fi
    fi
    RAN+=("$OS")
    # Only this script's flows: the update test keeps its own beside them.
    rm -f "$OUT/$OS"/*.ips
    rm -rf "$OUT/$OS"/{launch,open-file,open-folder,quicklook,read-aloud} && mkdir -p "$OUT/$OS"
    boot
    helper_access
    (( ! DOWNLOAD )) || online
    install_app
    [ -z "$DMG" ] || install_dmg
    (( ! BREW )) || install_brew
    for flow in $FLOWS; do "flow_$flow"; done
    no_crashes
    (( HOST_BLOCKED )) || [ -z "$VM" ] || collect
    stop_vm
done

echo
(( ${#SKIPPED[@]} )) && echo "skipped (no image): ${SKIPPED[*]}"
if (( ${#FAILED[@]} )); then
    echo "FAILED (${#FAILED[@]}):"
    printf '  %s\n' "${FAILED[@]}"
    [ "$FIRST_FAIL" = app ] && exit 1
    echo "The app was not judged: the test itself could not run."
    exit 3
fi
(( ${#RAN[@]} )) || { echo "nothing ran: no macOS image on this Mac"; exit 3; }
echo "all passed (${RAN[*]}; $FLOWS)"
