#!/usr/bin/env python3
"""scripts/ship.sh --publish-only and --publish-draft, for real, in a throwaway
copy: no draft and no release unless Product QA cleared the release notes.

Real: ship.sh, release-notes-gate.py. Stand-ins: the outbox, Paperclip (a local
server), the first-open VM, the Read Aloud VM, the signing check, Gatekeeper, make, and gh, which only writes down
what it was asked. No VM, no network, no upload. Takes a few seconds:

  /usr/bin/python3 -I tools/test-ship-gate.py
"""
import hashlib, http.server, json, os, plistlib, subprocess, sys, tempfile, threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
V, QA = "9.9.9", "8b0e1d23-458a-4bb4-95b0-5bbc46a39f9c"
ENTRY = "Read Aloud is back."
POSTED = []


class Paperclip(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.headers["Authorization"] == "Bearer test" and self.path.startswith("/api/issues/NAR-1/comments")
        self.send_response(200 if ok else 401); self.end_headers()
        self.wfile.write(json.dumps(POSTED).encode())

    def log_message(self, *a):
        pass


def script(p, text):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)
    p.chmod(0o755)


def replaced(name, *pairs):
    s = (ROOT / name).read_text()
    for a, b in pairs:
        assert s.count(a) == 1, a
        s = s.replace(a, b)
    return s


def ship(name, arg, want, result="PASS", by=QA, entry=ENTRY, body=ENTRY, aloud=0):
    """want: None if gh must get its write, else what the refusal must say."""
    with tempfile.TemporaryDirectory() as d:
        t = Path(d).resolve()
        repo, shared, links = t / "repo", t / "shared", t / "links"
        script(repo / "scripts/ship.sh", replaced("scripts/ship.sh",
               ("SHARED=/Users/Shared/narnar-release", f"SHARED='{shared}'"),
               ("SIGNER=/usr/local/libexec/narnar-release/release.sh", "SIGNER=/usr/bin/true")))
        script(repo / "tools/release-notes-gate.py", replaced("tools/release-notes-gate.py",
               ('HOME / "Library/Application Support/PreviewMD release checks/release-notes"', f"Path({str(links)!r})")))
        script(repo / "scripts/first-open-gate.sh", "#!/bin/bash\n")
        script(repo / "tools/check-read-aloud.py", f"#!/bin/bash\nexit {aloud}\n")
        (repo / "tools/check-signing.py").write_text("")
        (repo / "packaging").mkdir()
        (repo / "packaging/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": V}))
        (repo / "CHANGELOG.md").write_text(f"# Changelog\n\n## [{V}] — today\n\n### Fixed\n- {ENTRY}\n")
        ob = shared / "outbox/previewmd" / V
        ob.mkdir(parents=True)
        dmg = ob / f"PreviewMD-{V}.dmg"; dmg.write_bytes(b"signed")
        sha = hashlib.sha256(b"signed").hexdigest()
        (ob / "release.json").write_text(json.dumps({"version": V, "commit": "c", "dry_run": False}))
        (ob / "SHA256SUMS").write_text(f"{sha}  {dmg.name}\n")
        (t / "body.md").write_text(f"### Fixed\n- {body}\n")
        links.mkdir(); (links / f"{sha}.json").write_text('{"issues": ["NAR-1"]}')
        # The stand-in DMG holds no app: an attached folder answers for it.
        app = t / "Volumes/PreviewMD/PreviewMD.app/Contents"; app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundlePackageType": "APPL"}))
        script(t / "bin/hdiutil", f'#!/bin/bash\n[ "$1" != attach ] || printf "/dev/disk9\\tx\\t{t}/Volumes/PreviewMD\\n"\n')
        script(t / "bin/spctl", "#!/bin/bash\necho 'accepted source=Notarized Developer ID'\n")
        script(t / "bin/make", "#!/bin/bash\n")
        script(t / "bin/gh", f'''#!/bin/bash
case "$*" in
    *isDraft*) echo "true {dmg.name}" ;;
    *"json body"*) cat "{t}/body.md" ;;
    "release download"*) cp "{dmg}" "${{@: -1}}/" ;;
    *) echo "$*" >>"{t}/written" ;;
esac
''')
        i = hashlib.sha256(entry.encode()).hexdigest()[:12]
        POSTED[:] = [] if result is None else [{"id": "c1", "createdAt": "1", "authorAgentId": by, "body":
            f"TEST: notes {i} {entry} | asked on: signed | ran on: signed {V} sha256 {sha} | by: Product QA | "
            f"did: pressed Read Aloud, heard it | evidence: https://example.test/shot | result: {result}"}]
        env = dict(os.environ, PATH=f"{t}/bin:/usr/bin:/bin:/usr/sbin:/sbin", SKIP_TESTS="1",
                   PAPERCLIP_API_URL=f"http://127.0.0.1:{PORT}", PAPERCLIP_API_KEY="test")
        r = subprocess.run(["/bin/bash", str(repo / "scripts/ship.sh"), arg], env=env, capture_output=True, text=True)
        out = r.stdout + r.stderr
        wrote = (t / "written").read_text() if (t / "written").exists() else ""
        if want is None:
            ok = r.returncode == 0 and ("--draft=false" if arg == "--publish-draft" else "release create") in wrote
        else:
            ok = r.returncode != 0 and not wrote and want in out
        print(f"{'ok  ' if ok else 'FAIL'} {arg} {name}: exit {r.returncode}, {'GitHub written to' if wrote else 'nothing written'}")
        if not ok:
            print(out)
        return ok


if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Paperclip)
    PORT = server.server_port
    threading.Thread(target=server.serve_forever, daemon=True).start()
    ok = [ship("the draft's notes were edited", "--publish-draft", "not CHANGELOG.md's", body="Read Aloud is back, in 9 languages.")]
    for arg in ("--publish-only", "--publish-draft"):
        ok += [
            ship("all cleared", arg, None),
            ship("Read Aloud failed", arg, "Read Aloud", aloud=1),
            ship("Read Aloud not tested", arg, "Read Aloud", aloud=3),
            ship("no result", arg, "no result from Product QA", result=None),
            ship("FAIL", arg, "result is FAIL", result="FAIL"),
            ship("NOT CLEARED", arg, "NOT CLEARED: Univocal", result="NOT CLEARED: Univocal"),
            ship("PASS by the builder", arg, "not posted by Product QA", by="c0a9fc52"),
            ship("entry reworded since", arg, "tested other wording", entry="Read Aloud works."),
        ]
    sys.exit(0 if all(ok) else 1)
