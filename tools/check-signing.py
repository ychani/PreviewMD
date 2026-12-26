#!/usr/bin/env python3
"""Stops a release whose signing differs from the list kept in this repo (NAR-1388).

A program can be signed and notarized and still be signed wrong: under another
name, without an entitlement, without the hardened runtime. Gatekeeper accepts
that; users find out. This compares everything signing can change:

  check-signing.py check <dmg> --expected <list.json>   exit 0 only if identical
  check-signing.py list <dmg>                           print what is signed, as JSON
  check-signing.py diff <old dmg> <new dmg>             two releases side by side
  check-signing.py self-test

A wanted change is made by editing the expected list in a pull request, with a
"why" on the item. Never paste `list` output over it to make a release pass: that
approves whatever is wrong. "why" is for people and is not compared.

Exit: 0 same, 1 different, 2 could not check (also stops the release).
Read-only, needs no key. The same file is in ShotJar, Univocal and PreviewMD
(tools/check-signing.py); change all three together.
"""
import argparse
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path

BUNDLES = {".app", ".appex", ".xpc", ".framework", ".bundle", ".plugin", ".qlgenerator", ".mdimporter", ".systemextension", ".kext"}
MACHO = {bytes.fromhex(m) for m in ("feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "cafebabf")}
DMG = "(the disk image)"


class CannotCheck(Exception):
    pass


def run(*cmd):
    return subprocess.run([str(c) for c in cmd], capture_output=True)


def signature(path, arch=None):
    """What one signature says, or {"signed": False}."""
    pick = ["-a", arch] if arch else []
    r = run("codesign", "-dvvv", "-r-", *pick, path)
    text = (r.stderr + b"\n" + r.stdout).decode("utf-8", "replace")
    if r.returncode:
        if "not signed at all" in text:
            return {"signed": False}
        raise CannotCheck(f"codesign could not read {path}: {text.strip()}")

    def line(key):
        m = re.search(rf"^{key}=(.*)$", text, re.M)
        return m.group(1) if m else None
    flags = re.search(r"^CodeDirectory .*\bflags=(\S+)", text, re.M)
    req = re.search(r"^(?:# )?designated => (.*)$", text, re.M)
    if not line("Identifier") or not flags:
        raise CannotCheck(f"codesign printed no identifier or flags for {path}")
    team = line("TeamIdentifier")
    out = {
        "identifier": line("Identifier"),
        "team": None if team == "not set" else team,
        "authority": line("Authority") or line("Signature"),
        "flags": flags.group(1),
        "secure_timestamp": line("Timestamp") is not None,
        # An ad-hoc requirement is only a hash of the code: different in every build.
        "requirement": req.group(1) if req and not req.group(1).startswith("cdhash") else None,
    }
    e = run("codesign", "-d", "--entitlements", "-", "--xml", *pick, path)
    if e.returncode:
        raise CannotCheck(f"codesign could not read the entitlements of {path}: {e.stderr.decode().strip()}")
    # default=str: a date or data value must still compare, not crash.
    out["entitlements"] = json.loads(json.dumps(plistlib.loads(e.stdout), default=str)) if e.stdout.strip() else {}
    return out


def is_macho(p):
    with open(p, "rb") as f:
        return f.read(4) in MACHO


def is_script(p):
    with open(p, "rb") as f:
        return f.read(2) == b"#!"


def executable(bundle):
    """The bundle's main program: covered by the bundle's own entry."""
    for info in ("Contents/Info.plist", "Versions/Current/Resources/Info.plist", "Resources/Info.plist", "Info.plist"):
        if (bundle / info).is_file():
            name = plistlib.loads((bundle / info).read_bytes()).get("CFBundleExecutable")
            for d in ("Contents/MacOS", "Versions/Current", "."):
                if name and (bundle / d / name).is_file():
                    return (bundle / d / name).resolve()
    return None


def describe(path, kind, program):
    out = {"kind": kind}
    if kind == "script":
        return out      # sealed by the bundle around it, not signed itself
    if program is None:
        return dict(out, **signature(path))
    r = run("lipo", "-archs", program)
    archs = sorted(r.stdout.decode().split())
    if r.returncode or not archs:
        raise CannotCheck(f"lipo could not read {program}")
    out["archs"] = archs
    # Each architecture has its own signature; codesign alone shows only this Mac's.
    each = {a: signature(path, a) for a in archs}
    first = each[archs[0]]
    return dict(out, **first) if all(s == first for s in each.values()) else dict(out, per_arch=each)


def scan(root):
    root = Path(root).resolve()
    bundles, files = [], []

    def fail(e):
        raise CannotCheck(f"could not read {e.filename}: {e.strerror}")
    for d, dirs, names in os.walk(root, onerror=fail):
        d = Path(d)
        bundles += [d / n for n in dirs if Path(n).suffix in BUNDLES and not (d / n).is_symlink()]
        files += [d / n for n in names if not (d / n).is_symlink() and (d / n).is_file()]
    programs = {b: executable(b) for b in bundles}
    covered = set(programs.values())
    todo = [(b, b.suffix[1:], p if p and is_macho(p) else None) for b, p in programs.items()]
    for f in files:
        if f not in covered and is_macho(f):
            todo.append((f, "program or library", f))
        elif is_script(f):
            todo.append((f, "script", None))
    with ThreadPoolExecutor(8) as pool:
        found = list(pool.map(lambda t: describe(*t), todo))
    return {str(t[0].relative_to(root)): item for t, item in zip(todo, found)}


@contextmanager
def mounted(dmg):
    m = tempfile.mkdtemp(prefix="check-signing.")
    r = run("hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", m, dmg)
    try:
        if r.returncode:
            raise CannotCheck(f"could not open {dmg}: {r.stderr.decode().strip()}")
        yield Path(m)
    finally:
        if not r.returncode and run("hdiutil", "detach", m).returncode:
            run("hdiutil", "detach", "-force", m)
        try:
            os.rmdir(m)
        except OSError:
            print(f"warning: {m} is still mounted", file=sys.stderr)


def image_name(name, version):
    parts = version.split(".")
    for n in range(len(parts), 0, -1):
        tail = "-" + ".".join(parts[:n])
        if name and name.endswith(tail):
            return name[:-len(tail)] + "-<version>"
    return name


def read(dmg):
    dmg = Path(dmg)
    if not dmg.is_file():
        raise CannotCheck(f"no such file: {dmg}")
    with mounted(dmg) as root:
        items = scan(root)
        apps = [p for p in items if p.endswith(".app") and "/" not in p]
        if len(apps) != 1:
            raise CannotCheck(f"expected one app at the top of {dmg.name}, found {apps}")
        info = plistlib.loads((root / apps[0] / "Contents/Info.plist").read_bytes())
        ok = run("codesign", "--verify", "--deep", "--strict", root / apps[0])
        if ok.returncode:
            raise CannotCheck(f"the signature of {apps[0]} is not valid: {ok.stderr.decode().strip()}")
    items[DMG] = image_item(dmg, info["CFBundleShortVersionString"])
    return items


def image_item(dmg, version):
    image = dict(kind="disk image", **signature(dmg))
    # codesign names a disk image after its file, up to the last dots, so the
    # name holds part of the version: "ShotJar-0" today, "ShotJar-1" from 1.0.
    image["identifier"], was = image_name(image.get("identifier"), version), image.get("identifier")
    if image.get("requirement"):
        image["requirement"] = image["requirement"].replace(f'"{was}"', f'"{image["identifier"]}"')
    return image


def flat(value, at=""):
    if isinstance(value, dict) and value:
        for k, v in value.items():
            yield from flat(v, f"{at} > {k}" if at else k)
    else:
        yield at, value


def differences(old, new):
    """[(item, what, old, new)]; what is None for a whole item."""
    out = []
    for path in sorted(set(old) | set(new)):
        if path not in new or path not in old:
            out.append((path, None, path in old, path in new))
            continue
        a, b = (dict(flat({k: v for k, v in s[path].items() if k != "why"})) for s in (old, new))
        for what in sorted(set(a) | set(b)):
            # An empty group ("entitlements": {}) against a filled one: the entries below say it.
            if (a.get(what) == {} and what not in b) or (b.get(what) == {} and what not in a):
                continue
            x, y = (json.dumps(s[what]) if what in s else "(not there)" for s in (a, b))
            if x != y:
                out.append((path, what, x, y))
    return out


def report(diffs, old, new, names):
    w = max(map(len, names))
    for i, (path, what, a, b) in enumerate(diffs):
        if what is None:
            print(f"  {'MISSING' if a else 'ADDED'}: {path}")
            print(f"      {json.dumps((old if a else new)[path], sort_keys=True)}")
        else:
            print(f"  CHANGED: {path}: {what}")
            print(f"      {names[0]:<{w}}  {a}\n      {names[1]:<{w}}  {b}")
        why = old.get(path, {}).get("why")
        if why and path not in [d[0] for d in diffs[i + 1:]]:     # once per item
            print(f"      why it matters: {why}")


def check(dmg, expected):
    try:
        want = json.loads(Path(expected).read_text())["items"]
        assert isinstance(want, dict) and want
    except (OSError, ValueError, KeyError, TypeError, AssertionError) as e:
        raise CannotCheck(f"cannot use the expected list {expected}: {e!r}")
    got = read(dmg)
    diffs = differences(want, got)
    if diffs:
        report(diffs, want, got, ("expected", "signed"))
        print(f"signing: {len(diffs)} difference(s) from {Path(expected).name}. If the change is wanted, "
              "edit that list in a pull request and say why.")
        return 1
    print(f"signing: all {len(got)} items as expected")
    return 0


def self_test():
    """Real codesign and hdiutil on a throwaway app, signed ad hoc."""
    team = {"com.apple.security.application-groups": ["TEAM.x"], "com.apple.security.device.audio-input": True}

    def build(t, helper="com.x.helper", ents=team, runtime=True, extra=False, drop=False, script=False, thin=None):
        app = t / "root/X.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Helpers").mkdir()
        shutil.copy("/usr/bin/true", app / "Contents/MacOS/X")
        shutil.copy("/usr/bin/true", app / "Contents/Helpers/tool")
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleExecutable="X", CFBundleIdentifier="com.x", CFBundleShortVersionString="1.2.3", CFBundlePackageType="APPL")))
        tool = app / "Contents/Helpers/tool"

        def sign(p, *a):
            r = run("codesign", "--force", "--sign", "-", *a, p)
            assert r.returncode == 0, r.stderr
        opts = ["--options", "runtime"] if runtime else []
        sign(tool, "--identifier", helper, *opts)
        if thin:        # one architecture of the helper signed under another name
            parts = []
            for a in run("lipo", "-archs", tool).stdout.decode().split():
                p = t / a
                assert run("lipo", tool, "-thin", a, "-output", p).returncode == 0
                sign(p, "--identifier", thin if not parts else helper, *opts)
                parts.append(p)
            assert run("lipo", "-create", *parts, "-output", tool).returncode == 0
        if extra:
            shutil.copy(tool, app / "Contents/Helpers/new-tool")
        if script:
            (app / "Contents/Resources").mkdir()
            (app / "Contents/Resources/run.sh").write_text("#!/bin/sh\n")
        if drop:
            tool.unlink()
        (t / "e.plist").write_bytes(plistlib.dumps(ents))
        sign(app, "--entitlements", t / "e.plist", "--options", "runtime")
        return t

    def image(t):
        dmg = t / "X-1.2.3.dmg"
        r = run("hdiutil", "create", "-quiet", "-srcfolder", t / "root", "-format", "UDRO", "-volname", "X", dmg)
        assert r.returncode == 0, r.stderr
        return dmg

    T, A = "X.app/Contents/Helpers/tool", "X.app"
    group, audio = ("entitlements > " + k for k in team)
    cases = [
        ("the same app", {}, []),
        ("helper signed under its file name", dict(helper="tool"), [(T, "identifier")]),
        ("hardened runtime lost", dict(runtime=False), [(T, "flags")]),
        ("entitlement lost", dict(ents={k: team[k] for k in list(team)[:1]}), [(A, audio)]),
        ("all entitlements lost", dict(ents={}), [(A, group), (A, audio)]),
        ("entitlement value changed", dict(ents=dict(team, **{"com.apple.security.application-groups": ["OTHER.x"]})), [(A, group)]),
        ("entitlement added", dict(ents=dict(team, new=True)), [(A, "entitlements > new")]),
        ("command-line tool added", dict(extra=True), [("X.app/Contents/Helpers/new-tool", None)]),
        ("script added", dict(script=True), [("X.app/Contents/Resources/run.sh", None)]),
        ("helper missing", dict(drop=True), [(T, None)]),
        ("one architecture signed under another name", dict(thin="tool"), None),
    ]
    with tempfile.TemporaryDirectory() as d:
        d = Path(d).resolve()

        def make(i):
            (d / str(i)).mkdir()
            return scan(build(d / str(i), **cases[i][1]) / "root")
        with ThreadPoolExecutor(4) as pool:
            made = list(pool.map(make, range(len(cases))))
        base = made[0]
        bad = 0

        def say(name, ok, detail=""):
            nonlocal bad
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else ': ' + str(detail)}")
        for (name, _, want), got in zip(cases, made):
            diffs = [(p, w) for p, w, _, _ in differences(base, got)]
            if want is None:
                say(name, diffs and {p for p, _ in diffs} == {T}, diffs)
            else:
                say(name, sorted(diffs, key=str) == sorted(want, key=str), diffs)
        say("a disk image's name without its version", [image_name(n, v) for n, v in (
            ("X-0", "0.9.19"), ("X-1", "1.0.0"), ("X-1.2", "1.2.3"), ("X", "1.2.3"), ("X-2", "1.2.3"))]
            == ["X-<version>"] * 3 + ["X", "X-2"])
        # The command itself, on real disk images: what the ship script sees.
        with ThreadPoolExecutor(2) as pool:
            good, renamed = pool.map(image, (d / "0", d / "1"))
        base = dict(base, **{DMG: image_item(good, "1.2.3")})
        lst = d / "expected.json"
        lst.write_text(json.dumps({"items": dict(base, **{T: dict(base[T], why="a note")})}))

        def cli(dmg, expected):
            return subprocess.run([sys.executable, "-I", __file__, "check", str(dmg), "--expected", str(expected)], capture_output=True, text=True)
        (d / "empty.json").write_text('{"items": {}}')
        (d / "not.dmg").write_text("x")
        ways = [("check accepts it, and ignores the note", 0, good, lst), ("check refuses, and prints old and new", 1, renamed, lst)] + [
            (n + ": cannot check, not a pass", 2, *a) for n, a in (
                ("no list", (good, d / "none.json")), ("empty list", (good, d / "empty.json")),
                ("no DMG", (d / "none.dmg", lst)), ("not a DMG", (d / "not.dmg", lst)))]
        with ThreadPoolExecutor(3) as pool:
            ran = list(pool.map(lambda w: cli(*w[2:]), ways))
        for (name, code, *_), r in zip(ways, ran):
            say(name, r.returncode == code and (code != 1 or '"com.x.helper"' in r.stdout and '"tool"' in r.stdout),
                (r.returncode, r.stdout + r.stderr))
    return 1 if bad else 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    s = p.add_subparsers(dest="cmd", required=True)
    c = s.add_parser("check"); c.add_argument("dmg"); c.add_argument("--expected", required=True)
    c = s.add_parser("list"); c.add_argument("dmg")
    c = s.add_parser("diff"); c.add_argument("old"); c.add_argument("new")
    s.add_parser("self-test")
    a = p.parse_args()
    try:
        if a.cmd == "check":
            return check(a.dmg, a.expected)
        if a.cmd == "list":
            print(json.dumps({"items": read(a.dmg)}, indent=2, sort_keys=True))
            return 0
        if a.cmd == "diff":
            old, new = read(a.old), read(a.new)
            diffs = differences(old, new)
            report(diffs, old, new, ("old", "new"))
            print(f"{len(diffs)} difference(s)")
            return 1 if diffs else 0
        return self_test()
    except Exception as e:      # anything unexpected must stop the release, never pass it
        print(f"signing: COULD NOT CHECK: {e if isinstance(e, CannotCheck) else repr(e)}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
