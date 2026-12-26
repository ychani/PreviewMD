#!/usr/bin/env python3
"""Read Aloud with the real Univocal: the PreviewMD DMG given and the Univocal
people can download today, as a new user has them, in a clean macOS 14 VM
(the minimum Univocal supports). NAR-1379.

  check-read-aloud.py <PreviewMD-x.y.z.dmg> [--univocal <Univocal-x.y.z.dmg>]
  check-read-aloud.py --check <PreviewMD-x.y.z.dmg>   a pass on record for it?

Univocal is installed, set up and given its permissions by its own release
check, taken from origin/develop of its repo (UNIVOCAL_REPO, by default
~/workspace/univocal). Then, with Univocal running:

  open      PreviewMD's first open, through Gatekeeper: no crash, no question
  approve   Read Aloud clicked: Univocal asks, Allow clicked, the voice is
            heard, the word highlight moves on through the text, to the end
  reopen    quit and opened again: it reconnects by itself, reads, and
            Univocal does not ask again

Heard means sound on a virtual cable that is the VM's speaker. The highlight is
looked for in pictures of PreviewMD's own window. Not covered: other macOS
versions, Intel, the editor, and Univocal's own shortcut inside PreviewMD.

Exit: 0 pass, 1 Read Aloud or PreviewMD failed, 2 wrong usage, 3 not tested (no
VM, no network, or Univocal could not be set up, which is not PreviewMD's
fault). Only 0 is a pass; it is recorded for the DMG's sha256 in
~/Library/Application Support/PreviewMD release checks/read-aloud/.
About 10 minutes, and 1 GB of downloads. Evidence: build/read-aloud/<time>/out/.
"""
import atexit
import hashlib
import importlib.util
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
UNIVOCAL = Path(os.environ.get("UNIVOCAL_REPO", Path.home() / "workspace/univocal"))
OUTBOX = Path("/Users/Shared/narnar-release/outbox/univocal")
RECORDS = Path.home() / "Library/Application Support/PreviewMD release checks/read-aloud"
WORK = ROOT / "build/read-aloud" / f"{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"


def sha256(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def not_tested(why):
    print(f"NOT TESTED: {why}", flush=True)
    sys.exit(3)


def curl(url, *a):
    r = subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "300", *a, url], capture_output=True)
    if r.returncode:
        not_tested(f"{url}: {r.stderr.decode().strip()}")
    return r.stdout.decode(errors="replace")


def public_univocal():
    """The version Univocal's update feed offers, if it is the signed file."""
    feed = curl("https://univocalapp.com/updates/appcast.xml")
    found = re.findall(r'url="(https://univocalapp\.com/updates/Univocal-(\d+)\.(\d+)\.(\d+)\.dmg)"', feed)
    if not found:
        not_tested("no Univocal DMG in its update feed")
    url, *v = max(found, key=lambda f: tuple(map(int, f[1:])))
    dmg = WORK / url.rsplit("/", 1)[1]
    curl(url, "-o", str(dmg))
    sums = OUTBOX / ".".join(v) / "SHA256SUMS"
    if not sums.exists() or sha256(dmg) not in sums.read_text():
        not_tested(f"{dmg.name} is not the file the signer made ({sums})")
    return dmg


def univocal_check():
    """Univocal's first-open check, as its develop has it."""
    git = ["git", "-C", str(UNIVOCAL)]
    subprocess.run([*git, "fetch", "-q", "origin", "develop"], capture_output=True)
    a = subprocess.run([*git, "archive", "origin/develop", "tools/check-first-open.py", "tools/release-records.py",
                        "tools/ax-drive.swift", "tools/first-open"], capture_output=True)
    if a.returncode:
        not_tested(f"no Univocal check in {UNIVOCAL}: {a.stderr.decode().strip()}")
    subprocess.run(["tar", "-C", str(WORK), "-xf", "-"], input=a.stdout, check=True)
    spec = importlib.util.spec_from_file_location("first_open", WORK / "tools/check-first-open.py")
    fo = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fo)
    return fo


def build(pool):
    def one(src):
        b = subprocess.run(["xcrun", "swiftc", "-suppress-warnings", "-target", "arm64-apple-macos14.0", "-O",
                            str(src), "-o", str(WORK / src.stem)], capture_output=True, text=True)
        if b.returncode:
            not_tested(f"{src.name} does not build:\n{b.stderr}")
        return src.stem, WORK / src.stem
    return dict(pool.map(one, (WORK / "tools/ax-drive.swift", WORK / "tools/first-open/audio.swift",
                               ROOT / "tools/old-macos/probe.swift", ROOT / "tools/read-aloud/highlight.swift")))


def check(fo, previewmd, univocal, tools):
    class ReadAloud(fo.Open):
        def __init__(self):
            super().__init__("read-aloud", univocal, sha256(univocal), None, tools, on=True)
            self.vm = f"previewmd-readaloud-{os.getpid()}"
            self.out = WORK / "out"

        def act(self, phase, *a, timeout=300):
            r = fo.tart("exec", self.vm, "/bin/bash", "/tmp/first-open/read-aloud.sh", phase, *a, timeout=timeout)
            text = (r.stdout + r.stderr).decode(errors="replace")
            if r.returncode or f"END {phase}" not in r.stdout.decode(errors="replace").split("\n"):
                broken = not text or b"Transport became inactive" in r.stderr
                raise (fo.Broken if broken else fo.Failed)(text or f"exit {r.returncode}, no answer")
            return text

        def more_files(self):
            self.put((ROOT / "tools/read-aloud/guest.sh").read_bytes(), "read-aloud.sh")
            self.put((ROOT / "tools/read-aloud/sample.md").read_bytes(), "sample.md")
            self.put(Path(previewmd).read_bytes(), "PreviewMD.dmg")

        def dictate(self):
            # Setup's last page asks for a spoken sentence. Whether it is typed
            # is for Univocal's own release to judge; here it only opens Next.
            try:
                return self.guest("dictate")
            except fo.Failed as e:
                return "NOTE: Univocal's dictation page failed, not judged here: " + str(e).strip().split("\n")[-1]

        def judge(self, failure):
            try:
                if "crash report: " in self.act("reports", timeout=60):
                    return "fail"
            except Exception:
                pass
            return super().judge(failure)

        def run(self):
            booted = ours = False
            try:
                self.out.mkdir(parents=True)
                self.step("fresh VM boots", self.boot); booted = True
                self.step("check copied in", self.files)
                self.step("PreviewMD copied in", self.more_files)
                self.step("a clean Mac, online", self.guest, "clean", fo.MACOS)
                self.step("Univocal: installed", self.guest, "install", self.sha)
                self.step("Univocal: opened", self.guest, "open")
                self.step("Univocal: Agree, then Next", self.guest, "agree")
                self.step("Univocal: setup finishes", lambda: self.guest("setup", timeout=4200))
                self.step("Univocal: Accessibility on", self.guest, "grant")
                self.step("a speaker and a microphone", self.sound)
                self.step("Univocal: first read", self.guest, "read")
                self.step("Univocal: dictation page", self.dictate)
                self.step("Univocal: setup done, Home opens", self.guest, "home")
                ours = True     # what fails from here on may be PreviewMD
                self.step("PreviewMD: installed from its DMG", self.act, "install", sha256(previewmd))
                self.step("PreviewMD: first open, Univocal running", self.act, "open")
                self.step("Read Aloud: asked, allowed, read, highlighted", self.act, "approve")
                self.step("PreviewMD reopened: reads, not asked again", self.act, "reopen")
                self.result = "pass"
            except fo.Failed as e:
                if ours:
                    self.result = self.judge(e)
            except Exception as e:
                self.no("the check itself", repr(e))
            if booted:
                self.evidence()
            fo.drop(self.vm)

    o = ReadAloud()
    o.run()
    return o.result


def record(dmg):
    return RECORDS / f"{sha256(dmg)}.json"


def main(argv):
    if len(argv) == 2 and argv[0] == "--check":
        p = record(argv[1])
        r = json.loads(p.read_text()) if p.exists() else {}
        if r.get("result") != "pass" or r.get("sha256") != p.stem:
            print(f"Read Aloud: no pass on record for {Path(argv[1]).name} (sha256 {p.stem})")
            return 1
        print(f"  Read Aloud: passed with {r['univocal']} at {r['at']}")
        return 0
    given = argv[2] if len(argv) == 3 and argv[1] == "--univocal" else None
    if not argv or argv[0].startswith("-") or (len(argv) != 1 and not given):
        print(__doc__, file=sys.stderr)
        return 2
    previewmd = Path(argv[0]).resolve()
    if not previewmd.is_file():
        print(f"no DMG at {previewmd}", file=sys.stderr)
        return 2
    rec, sha = record(previewmd), sha256(previewmd)
    rec.unlink(missing_ok=True)     # an earlier pass no longer counts
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, lambda n, _: sys.exit(128 + n))
    if not shutil.which("tart"):
        not_tested("Tart is not installed (brew install openai/tools/tart)")
    WORK.mkdir(parents=True)
    pool = ThreadPoolExecutor(6)      # the downloads and the builds side by side
    download = None if given else pool.submit(public_univocal)
    fo = univocal_check()
    atexit.register(fo.cleanup)
    if fo.BASE not in fo.tart("list", "-q").stdout.decode().split():
        not_tested(f"no {fo.BASE} image (univocal: tools/test-old-macos.sh sonoma pulls it)")
    fo.WORK.mkdir(parents=True, exist_ok=True)
    cable = pool.submit(fo.cable)
    tools = build(pool)
    univocal = download.result() if download else Path(given).resolve()
    cable.result()
    print(f"Read Aloud: {previewmd.name} (sha256 {sha})\n  with {univocal.name} (sha256 {sha256(univocal)})\n  evidence: {WORK}/out", flush=True)
    result = check(fo, previewmd, univocal, tools)
    if result == "pass" and sha256(previewmd) == sha:
        RECORDS.mkdir(parents=True, exist_ok=True)
        rec.write_text(json.dumps({"result": "pass", "sha256": sha, "dmg": previewmd.name, "univocal": univocal.name,
                                   "univocal_sha256": sha256(univocal), "at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                                   "evidence": str(WORK / "out")}, indent=2))
        print(f"PASSED: Read Aloud in {previewmd.name} with {univocal.name}")
        return 0
    print(f"{'FAILED' if result == 'fail' else 'NOT TESTED'}: Read Aloud in {previewmd.name} with {univocal.name}")
    return 1 if result == "fail" else 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
