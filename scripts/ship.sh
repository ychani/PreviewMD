#!/bin/bash
# Ships a PreviewMD release through the release signer.
#
# Nothing here signs anything with a release key. Developer ID signing and
# notarization happen in the separate `releaser` macOS account
# (~/workspace/narnar-release), and only after Yun taps Approve on the phone.
# This account, and every agent running in it, holds no release key and must
# never try to obtain one.
#
#   scripts/ship.sh --dry-run       full rehearsal: real signing and
#                                   notarization, nothing kept, nothing uploaded
#   scripts/ship.sh                 sign for real; the result waits in the outbox
#   scripts/ship.sh --publish       sign, then try to draft: stops until the
#                                   release notes are cleared, see below
#   scripts/ship.sh --publish-only  draft the release for an already signed VERSION
#   scripts/ship.sh --publish-draft make the reviewed draft public
#
# The order is: sign, Product QA uses every CHANGELOG.md entry of this version on
# the signed DMG, --publish-only, --publish-draft. Both of the last two refuse
# until every entry is cleared (tools/release-notes-gate.py, NAR-1387).
#
# Before a draft is created, the exact signed DMG is opened as a new user would
# in a clean macOS 13 VM (scripts/first-open-gate.sh). Without that pass there
# is no draft, and --publish-draft refuses a draft whose DMG has no pass. The
# same goes for Read Aloud with the public Univocal, in a clean macOS 14 VM
# (tools/check-read-aloud.py).
# Publish drafts only this way, not on github.com: GitHub cannot check it.
#
# Builds from a clean develop (or a release tag on origin/develop), at the
# version in packaging/Info.plist. `swift test` runs first (SKIP_TESTS=1 for an
# emergency only). Also available as `make ship`.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

APP_NAME=PreviewMD
APP_ID=previewmd
APP="$ROOT/dist/$APP_NAME.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' packaging/Info.plist)"
SIGNER=/usr/local/libexec/narnar-release/release.sh
SHARED=/Users/Shared/narnar-release
TAP_WAIT_MINUTES=30   # the signer keeps the request open 12 hours; we stop watching sooner
SIGN_WAIT_MINUTES=90  # after the tap: signing and notarization; Apple is sometimes slow

DRY=0; PUBLISH=0; PUBLISH_ONLY=0; PUBLISH_DRAFT=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --publish) PUBLISH=1 ;;
        --publish-only) PUBLISH=1; PUBLISH_ONLY=1 ;;
        --publish-draft) PUBLISH_DRAFT=1 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done
[ "$DRY" = 1 ] && [ "$PUBLISH" = 1 ] && { echo "--dry-run and --publish exclude each other" >&2; exit 2; }
[ "$PUBLISH_DRAFT" = 1 ] && [ $# -gt 1 ] && { echo "--publish-draft goes alone" >&2; exit 2; }

say() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$SIGNER" ] || die "the release signer is not installed ($SIGNER). Ask Yun; see narnar-release/docs/SETUP.md."
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version '$VERSION' is not x.y.z"
OB="$SHARED/outbox/$APP_ID/$VERSION"
DMG_NAME="$APP_NAME-$VERSION.dmg"

# The outbox is written only by releaser. Check what we are about to publish
# against its own checksums and against Gatekeeper, never trust it blindly.
verify_outbox() {
    say "Checking the signed output in $OB"
    [ -f "$OB/release.json" ] || die "$OB/release.json missing: was $VERSION signed?"
    (cd "$OB" && shasum -a 256 -c SHA256SUMS) || die "checksums in $OB do not match"
    /usr/bin/python3 -I - "$OB/release.json" "$VERSION" <<'PY' || die "release.json does not describe $VERSION"
import json, sys
r = json.load(open(sys.argv[1]))
assert r["version"] == sys.argv[2] and not r.get("dry_run"), r
print("  built from commit", r["commit"])
PY
    spctl -a -t open --context context:primary-signature -vv "$OB/$DMG_NAME" 2>&1 \
        | tee /dev/stderr | grep -q "source=Notarized Developer ID" \
        || die "Gatekeeper does not accept the signed DMG"
    # The launch verdict on the app inside: what a first download goes through.
    local mnt pkg verdict
    mnt="$(hdiutil attach -nobrowse -readonly "$OB/$DMG_NAME" | awk -F'\t' '/\/Volumes\//{print $NF}')"
    pkg="$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$mnt/$APP_NAME.app/Contents/Info.plist" 2>/dev/null || true)"
    verdict="$(spctl -a -vvv -t exec "$mnt/$APP_NAME.app" 2>&1 || true)"
    hdiutil detach -quiet "$mnt"
    if [ "$pkg" != APPL ] || ! grep -q accepted <<<"$verdict" || ! grep -q "Notarized Developer ID" <<<"$verdict"; then
        echo "$verdict" >&2
        die "Gatekeeper would refuse to open the app in the DMG (CFBundlePackageType: ${pkg:-missing})"
    fi
    echo "  app in the DMG: accepted for launch"
    # Everything signing can change, against the list in this repo (NAR-1388).
    /usr/bin/python3 -I tools/check-signing.py check "$OB/$DMG_NAME" \
        --expected packaging/signing-expected.json || die "the signing is not what the expected list says (above). Nothing was uploaded."
}

publish() {
    verify_outbox
    # Every release-notes line, used on this DMG by Product QA. First, because it
    # takes a second and right after signing it always stops here. Nothing skips it.
    say "Release notes: each line used on the signed DMG by Product QA"
    /usr/bin/python3 -I tools/release-notes-gate.py check "$OB/$DMG_NAME" \
        || die "the release notes are not cleared (above): nothing was uploaded. When they are: scripts/ship.sh --publish-only"
    # Never skipped, SKIP_TESTS or not: no pass, no draft.
    say "Opening the signed DMG as a new user (macOS 13 VM)"
    scripts/first-open-gate.sh run "$OB/$DMG_NAME" || die "the first-open gate did not pass: nothing was uploaded"
    scripts/first-open-gate.sh check "$OB/$DMG_NAME" || die "no first-open pass on record: nothing was uploaded"
    say "Read Aloud with the public Univocal (macOS 14 VM)"
    tools/check-read-aloud.py "$OB/$DMG_NAME" || die "Read Aloud did not pass: nothing was uploaded"
    say "Creating the draft GitHub release v$VERSION"
    make release-notes >/dev/null
    gh release create "v$VERSION" "$OB/$DMG_NAME" --draft \
        --title "$APP_NAME $VERSION" --notes-file dist/RELEASE_NOTES.md
    echo
    echo "Drafted v$VERSION. Still to do: review the draft on GitHub, publish it with"
    echo "scripts/ship.sh --publish-draft (not on github.com), then"
    echo "update the Homebrew cask (packaging/homebrew/previewmd.rb and ychani/homebrew-tap):"
    echo "  version \"$VERSION\""
    echo "  sha256 \"$(shasum -a 256 "$OB/$DMG_NAME" | awk '{print $1}')\""
    echo "and last tools/check-public-download.sh: the release is not finished until it passes."
}

# What goes public is the file attached to the draft, so that is the file whose
# first-open pass is checked, not the one in the outbox.
publish_draft() {
    say "Checking the draft v$VERSION"
    local info tmp sum
    info="$(gh release view "v$VERSION" --json isDraft,assets --jq '"\(.isDraft) \([.assets[].name] | join(","))"')" \
        || die "no release v$VERSION on GitHub"
    [ "$info" = "true $DMG_NAME" ] || die "expected a draft holding only $DMG_NAME, found: $info"
    tmp="$(mktemp -d)"
    gh release download "v$VERSION" --pattern "$DMG_NAME" --dir "$tmp" || die "could not download the draft's DMG"
    sum="$(shasum -a 256 "$tmp/$DMG_NAME" | awk '{print $1}')"
    grep -q "^$sum " "$OB/SHA256SUMS" || die "the draft's DMG ($sum) is not the one the signer made"
    /usr/bin/python3 -I tools/check-signing.py check "$tmp/$DMG_NAME" \
        --expected packaging/signing-expected.json || die "the signing is not what the expected list says (above): not published"
    scripts/first-open-gate.sh check "$tmp/$DMG_NAME" \
        || die "the draft's DMG has no first-open pass: not published. Run scripts/first-open-gate.sh run $OB/$DMG_NAME"
    tools/check-read-aloud.py --check "$tmp/$DMG_NAME" \
        || die "the draft's DMG has no Read Aloud pass: not published. Run tools/check-read-aloud.py $OB/$DMG_NAME"
    # The notes on the draft are what people read: they must be the cleared ones.
    gh release view "v$VERSION" --json body --jq .body >"$tmp/notes.md" || die "could not read the draft's notes"
    /usr/bin/python3 -I tools/release-notes-gate.py check --notes "$tmp/notes.md" "$tmp/$DMG_NAME" \
        || die "the draft's release notes are not cleared (above): not published"
    rm -rf "$tmp"
    gh release edit "v$VERSION" --draft=false || die "GitHub did not publish the draft"
    echo "Published v$VERSION. Not finished yet: update the Homebrew cask, then run"
    echo "tools/check-public-download.sh, which must pass."
}

if [ "$PUBLISH_DRAFT" = 1 ]; then publish_draft; exit 0; fi
if [ "$PUBLISH_ONLY" = 1 ]; then publish; exit 0; fi

# ── 1. Source: clean develop or a release tag, on origin/develop ─────────
[ -z "$(git status --porcelain)" ] || die "uncommitted changes: ship from a clean checkout"
branch="$(git symbolic-ref --quiet --short HEAD || true)"
if [ "$branch" != develop ]; then
    [ -z "$branch" ] || die "side branch '$branch': use develop or check out a release tag on origin/develop"
    git tag --points-at HEAD | grep -qE '^v?[0-9]+\.[0-9]+\.[0-9]+$' \
        || die "detached commit is not a release tag: use develop or a release tag on origin/develop"
fi
git fetch --quiet origin '+refs/heads/develop:refs/remotes/origin/develop' --tags || die "could not fetch origin/develop"
COMMIT="$(git rev-parse HEAD)"
git merge-base --is-ancestor "$COMMIT" origin/develop \
    || die "$COMMIT is not on origin/develop: merge it first, then ship from develop"
if [ "$DRY" = 0 ] && [ -e "$OB" ]; then
    die "$OB already exists: $VERSION was signed before. Bump the version, or --publish-only."
fi

# What changed, for Yun's phone: this version's headlines from CHANGELOG.md,
# one short line per entry. The signer shows them above its own checked lines
# (marked as not checked) and cuts them to 8 lines.
release_notes() {
    /usr/bin/python3 -I - "$ROOT/CHANGELOG.md" "$VERSION" <<'PY'
import re, sys
path, ver = sys.argv[1:3]
try:
    lines = open(path, encoding="utf-8").read().split("\n")
except OSError:
    sys.exit(0)
head = re.compile(r"^## \[?" + re.escape(ver) + r"\]?(?![\w.])")
sec, on = [], False
for l in lines:
    if l.startswith("## "):
        if on: break
        on = bool(head.match(l))
    elif on:
        sec.append(l)
items, cur = [], None
for l in sec:
    if re.match(r"^[-*] ", l):
        cur = [l[2:].strip()]; items.append(cur)
    elif cur is not None and l.startswith(" ") and l.strip():
        cur.append(l.strip())
    else:
        cur = None
out = []
for it in items:
    t = " ".join(it)
    m = re.match(r"\*\*(.+?)\*\*", t)
    t = m.group(1) if m else re.split(r"(?<=[.!?])\s", t, maxsplit=1)[0]
    t = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", t).replace("**", "").replace("`", "")
    t = t.strip().rstrip(".:,;")
    if len(t) > 110: t = t[:107].rstrip() + "..."
    if t: out.append("- " + t)
print("\n".join(out))
PY
}

# Yun approves from the phone request, so its notes must not go missing
# silently. Checked before the tests and the build so a gap fails fast. A real
# release stops; a dry run only warns. ALLOW_NO_NOTES=1 overrides (emergency).
NOTES=""
notes_problem() {
    if [ "$DRY" = 1 ] || [ "${ALLOW_NO_NOTES:-}" = 1 ]; then
        printf '\n!!! WARNING: %s\n!!! The phone request will show NO release notes.\n\n' "$1" >&2
    else
        die "$1 Refusing to ship without release notes on the phone request (ALLOW_NO_NOTES=1 to override)."
    fi
}
if ! grep -qE -- '^[[:space:]]*--notes\)' "$SIGNER" 2>/dev/null; then
    notes_problem "the installed signer ($SIGNER) is too old to take release notes: reinstall it from narnar-release (Yun runs the installer)."
else
    NOTES="$(release_notes)" || die "could not read release notes from CHANGELOG.md"
    [ -n "$NOTES" ] || notes_problem "CHANGELOG.md has no entries under '## $VERSION': write this version's entry first."
fi
if [ -n "$NOTES" ]; then printf 'Release notes for the phone request:\n%s\n' "$NOTES"; fi

# ── 2. Tests ─────────────────────────────────────────────────────────────
if [ "${SKIP_TESTS:-}" = "1" ]; then
    echo "!!! SKIP_TESTS=1: shipping WITHOUT running the tests !!!" >&2
else
    swift test || die "tests failed: refusing to ship (SKIP_TESTS=1 to override)"
fi

# ── 3. Build, ad-hoc signed ──────────────────────────────────────────────
# The signer strips and re-signs the Quick Look extension and the app with
# Developer ID, inner to outer.
say "Building $APP_NAME $VERSION from $COMMIT"
BUILD_START=$(date +%s)
make app SIGN_IDENTITY=- DEVELOPER_ID= >/dev/null
[ -d "$APP" ] || die "$APP not produced"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
[ "$(plist CFBundleShortVersionString)" = "$VERSION" ] || die "$APP is not version $VERSION"
[ "$(plist CFBundleIdentifier)" = com.narnarlabs.previewmd ] || die "unexpected bundle id $(plist CFBundleIdentifier)"
# The commit stamped into the bundle (NAR-1056): what the release package
# check reads back from the packaged app.
[ "$(plist PMDBuildCommit 2>/dev/null)" = "$COMMIT" ] \
    || die "$APP records build commit '$(plist PMDBuildCommit 2>/dev/null)', not $COMMIT"
[ "$(stat -f %m "$APP/Contents/MacOS/$APP_NAME")" -ge "$BUILD_START" ] || die "$APP was not rebuilt by this run"
# The bundle must hold this build's binary, not a leftover from an older
# build folder: 0.5.1 shipped a Nov 1 binary that way (NAR-738).
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
uuids() { dwarfdump --uuid "$1" | awk '{print $2, $3}' | sort; }  # signing changes bytes, not UUIDs
[ "$(uuids "$BIN_DIR/$APP_NAME")" = "$(uuids "$APP/Contents/MacOS/$APP_NAME")" ] \
    || die "the app's binary is not the one SwiftPM just built in $BIN_DIR"
# Only paths that exist: this package has no Package.resolved, and a failing
# find would end the script silently under `set -e -o pipefail` (NAR-765).
SRC_PATHS=(Sources Package.swift)
[ -e Package.resolved ] && SRC_PATHS+=(Package.resolved)
NEWEST_SRC="$(find "${SRC_PATHS[@]}" -type f -newer "$BIN_DIR/$APP_NAME" | head -1)" \
    || die "could not compare the built binary with the sources"
[ -z "$NEWEST_SRC" ] || die "the built binary is older than $NEWEST_SRC: stale build"
[ -d "$APP/Contents/PlugIns/$APP_NAME-QL.appex" ] || die "the Quick Look extension is missing"
ARCHS="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME" | tr ' ' '\n' | sort | tr '\n' ' ' | xargs)"
[ "$ARCHS" = "arm64 x86_64" ] || die "binary is not universal: $ARCHS"

# ── 4. Hand it to the signer ─────────────────────────────────────────────
say "Sending the app to the release signer"
ARGS=(stage --app "$APP_ID" --version "$VERSION" --commit "$COMMIT")
[ "$DRY" = 1 ] && ARGS+=(--dry-run)
[ -n "$NOTES" ] && ARGS+=(--notes "$NOTES")
OUT="$(/usr/bin/ditto -c -k --keepParent "$APP" - | sudo -n -u releaser "$SIGNER" "${ARGS[@]}")" \
    || die "the signer refused the build (output above)"
echo "$OUT"
JOB="$(printf '%s\n' "$OUT" | sed -n 's/^Job \([A-Za-z0-9._-]*\) is waiting.*/\1/p')"
[ -n "$JOB" ] || die "could not read the job id from the signer's output"

# ── 5. Wait for Yun's tap and the signing ────────────────────────────────
say "Waiting for Yun to approve on the phone, then for signing and notarization"
STATUS="$SHARED/jobs/$JOB.status"
deadline=$(( $(date +%s) + TAP_WAIT_MINUTES * 60 )); last=""; tapped=0
while :; do
    # Status line: "<time> <state> [detail]"
    state="$(awk '{print $2}' "$STATUS" 2>/dev/null || true)"
    [ "$state" != "$last" ] && { echo "  $(date +%H:%M:%S) $state"; last="$state"; }
    case "$state" in
        done) break ;;
        failed|rejected|expired|cancelled)
            echo "--- last lines of $SHARED/logs/$JOB.log:" >&2
            grep '^\[' "$SHARED/logs/$JOB.log" | tail -8 >&2
            [ "$state" = expired ] && echo "To ask Yun again for this same build (within 7 days): sudo -n -u releaser $SIGNER retry --job $JOB" >&2
            die "signing ended: $state. Nothing was signed for release." ;;
    esac
    case "$state" in
        checked|waiting_approval) ;;
        *) [ "$tapped" = 1 ] || { tapped=1; deadline=$(( $(date +%s) + SIGN_WAIT_MINUTES * 60 )); } ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
        if [ "$tapped" = 0 ]; then
            # Not an error: the request stays open on Yun's phone for 12 hours,
            # and the signer finishes on its own after the tap.
            echo
            echo "Yun hasn't tapped yet. The request stays open until the time on the phone"
            echo "notification (12 hours from staging); the signer finishes by itself after the tap."
            echo "  Progress: $STATUS"
            if [ "$DRY" = 1 ]; then
                echo "  Dry run: when it says done, the report is in $SHARED/outbox/$APP_ID/$VERSION-dry-run/"
            else
                echo "  When it says done: scripts/ship.sh --publish-only drafts the GitHub release."
            fi
            echo "  To withdraw it: sudo -n -u releaser $SIGNER cancel --job $JOB"
            echo "  If it expires: sudo -n -u releaser $SIGNER retry --job $JOB asks Yun again."
            exit 3
        fi
        die "still '$state' $SIGN_WAIT_MINUTES min after the tap; check $SHARED/logs/$JOB.log"
    fi
    sleep 10
done

if [ "$DRY" = 1 ]; then
    say "Dry run OK"
    cat "$SHARED/outbox/$APP_ID/$VERSION-dry-run/release.json"
    exit 0
fi

if [ "$PUBLISH" = 1 ]; then
    publish
else
    verify_outbox
    say "Signed and waiting in the outbox"
    echo "  $OB"
    /usr/bin/python3 -I tools/release-notes-gate.py template "$OB/$DMG_NAME" || true
    echo "When Product QA has cleared every line above: scripts/ship.sh --publish-only"
fi
