#!/usr/bin/env python3
"""No publish until every release-notes line worked on the exact signed DMG,
used as a customer would, and Product QA says so (NAR-1387).

  release-notes-gate.py template <dmg>       the lines Product QA fills in
  release-notes-gate.py link <dmg> NAR-123   where Product QA posted them
  release-notes-gate.py check [--notes FILE] <dmg or appcast>...
                                             exit 0 only if every entry passed;
                                             FILE: notes that must say the same
                                             as CHANGELOG.md
  release-notes-gate.py --self-test

The same file is in the ShotJar, Univocal and PreviewMD repos. Change all three.

A release's notes once led with a feature nobody had tried on the signed app
(NAR-1386).

An entry is a bullet or a paragraph of the version's CHANGELOG.md section. Its
12-character id is a hash of its text, so a reworded entry needs a new result.
A result is one line in a comment by Product QA on the release's ticket:

  TEST: notes <id> <headline> | asked on: signed | ran on: signed <version> sha256 <sha256> | by: Product QA | did: <what was done as a customer> | evidence: <link> | result: PASS

or "result: FAIL", or "result: NOT CLEARED: <what was not tested>". The evidence
link is https://..., /NAR/... or, for a file uploaded to a ticket,
/api/attachments/<id>/content. Product QA's newest line for an entry counts. The
ticket is read from Paperclip each time and the author is the account that posted
the comment, never the name after "by:".
Without Paperclip nothing can be checked, so nothing is published.

Only Yun can accept a gap: a comment by Yun on that ticket, newer than Product
QA's last result for the entry, with the line

  ACCEPT GAP: <app> <version> | <id> | <what is not tested, and why that is fine>

No option or variable skips this. It stops a forgotten, failed or swapped test,
not someone set on forging one.
"""
import hashlib
import json
import os
import pwd
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PRODUCT_QA = "8b0e1d23-458a-4bb4-95b0-5bbc46a39f9c"     # Paperclip agent id
YUN = "qZTZCfYoCRgAg0oKxSazU2jIuq23eeax"                # Paperclip user id
HOME = Path(pwd.getpwuid(os.getuid()).pw_dir)           # an agent's $HOME is not Yun's
# Which ticket holds a DMG's results, beside each app's first-open records.
LINKS = {
    "ShotJar": HOME / ".config/shotjar/release-notes",
    "Univocal": Path("/Users/Shared/univocal-release-checks/release-notes"),
    "PreviewMD": HOME / "Library/Application Support/PreviewMD release checks/release-notes",
}
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
# The first-open gate opens every DMG on the oldest macOS, which is this line.
FLOOR = re.compile(r"Requires macOS \d+(\.\d+)? or later\.")
LINK = re.compile(r"https?://[^\s<>]+|/NAR/[^\s<>]+|/api/attachments/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/content\b")
LINKS_THAT_COUNT = "https://..., /NAR/... or /api/attachments/<id>/content"


class Refused(Exception):
    pass


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def entries(text):
    """[(id, text)] for each bullet and paragraph. Line breaks don't count."""
    found, cur, blank = [], None, True
    for line in text.split("\n"):
        if not line.strip():
            if cur and cur[0] == "paragraph":
                cur = None
        elif re.match(r"#+ ", line) or re.match(r"\[[^\]]+\]: ", line):
            cur = None
        elif re.match(r"[-*+] ", line):
            cur = ["bullet", line[2:]]
            found.append(cur)
        elif cur and (cur[0] == "paragraph" or line[0] in " \t" or not blank):
            cur.append(line)
        else:
            cur = ["paragraph", line]
            found.append(cur)
        blank = not line.strip()
    out = []
    for e in found:
        t = " ".join(" ".join(e[1:]).split())
        if t and not FLOOR.fullmatch(t):
            out.append((hashlib.sha256(t.encode()).hexdigest()[:12], t))
    return out


def section(changelog, version):
    head = re.compile(r"## \[?" + re.escape(version) + r"\]?(?![\w.])")
    lines, on = [], False
    for line in changelog.split("\n"):
        if line.startswith("## "):
            if on:
                break
            on = bool(head.match(line))
        elif on:
            lines.append(line)
    return "\n".join(lines)


def headline(text):
    m = re.match(r"\*\*(.+?)\*\*", text)
    t = m[1] if m else re.split(r"(?<=[.!?])\s", text, maxsplit=1)[0]
    t = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", t)
    t = re.sub(r"[*`|]", "", t).strip().rstrip(".:,;")
    return t if len(t) <= 90 else t[:87].rstrip() + "..."


def release(dmg):
    """(app, version, sha256) of a DMG, by its published name and its bytes."""
    m = re.fullmatch(r"([A-Za-z]+)-(\d+(?:\.\d+)+)\.dmg", os.path.basename(dmg))
    if not m or m[1] not in LINKS:
        raise Refused(f"{os.path.basename(dmg)}: not named <app>-<version>.dmg")
    if not os.path.isfile(dmg):
        raise Refused(f"no DMG at {dmg}")
    return m[1], m[2], sha256(dmg)


def dmgs(files):
    """The DMGs among files, and the ones an appcast's newest items offer."""
    out = []
    for f in files:
        if f.lower().endswith(".dmg"):
            out.append(os.path.abspath(f))
        elif f.lower().endswith(".xml"):
            best = {}
            for item in ET.parse(f).getroot().iter("item"):
                e = item.find("enclosure")
                url = "" if e is None else e.get("url", "")
                v = re.search(r"-(\d+(?:\.\d+)+)\.dmg$", url)
                if not v:
                    raise Refused(f"{f}: an item offers {url or 'nothing'}, not a <app>-<version>.dmg")
                key = tuple(map(int, v[1].split(".")))
                channel = item.findtext(SPARKLE + "channel") or "stable"
                if channel not in best or key > best[channel][0]:
                    best[channel] = (key, os.path.join(os.path.dirname(os.path.abspath(f)), os.path.basename(url)))
            if not best:
                raise Refused(f"{f}: no items")
            out += [p for _, p in best.values()]
    if not out:
        raise Refused("no DMG or appcast to check")
    return list(dict.fromkeys(out))


def paperclip(path):
    base, key = os.environ.get("PAPERCLIP_API_URL", "").rstrip("/"), os.environ.get("PAPERCLIP_API_KEY")
    if not base or not key:
        raise Refused("Product QA's results are read from Paperclip: run this in a Paperclip agent run")
    # The key goes through stdin, never the command line. curl, because the
    # system Python has no CA bundle.
    r = subprocess.run(["curl", "-fsS", "--max-time", "30", "--retry", "2", "-H", "@-",
                        re.sub(r"/api$", "", base) + path],
                       input=f"Authorization: Bearer {key}\n", capture_output=True, text=True)
    if r.returncode:
        raise Refused(f"could not read {path} from Paperclip: {r.stderr.strip()}")
    return json.loads(r.stdout)


def comments(issue):
    got = paperclip(f"/api/issues/{issue}/comments?order=asc&limit=500")
    if not isinstance(got, list) or len(got) >= 500:
        raise Refused(f"could not read all comments of {issue}")
    return sorted((c for c in got if not c.get("deletedAt")), key=lambda c: c["createdAt"])


def link_file(app, sha, links):
    return (links or LINKS)[app] / (sha + ".json")


def linked(app, sha, links=None):
    p = link_file(app, sha, links)
    if not p.exists():
        return []
    return json.loads(p.read_text())["issues"]


def link(dmg, issue, links=None, read=comments):
    app, version, sha = release(dmg)
    if not re.fullmatch(r"[A-Z]+-\d+", issue):
        raise Refused(f"{issue!r} is not a ticket number")
    read(issue)
    # Only ever added to: a ticket with a FAIL can't be swapped for another.
    issues = list(dict.fromkeys(linked(app, sha, links) + [issue]))
    p = link_file(app, sha, links)
    p.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=p.parent)
    with os.fdopen(fd, "w") as f:
        json.dump({"app": app, "version": version, "dmg_sha256": sha, "issues": issues}, f, indent=1)
    os.replace(tmp, p)
    print(f"{app} {version}: results are read from {', '.join(issues)}")


def lines(body, word):
    """The '|' separated parts of each line that starts with word."""
    for m in re.finditer(r"^[\s>*`-]*" + word + r":\s*(.+?)[`\s]*$", body or "", re.M):
        yield [p.strip().strip("*`").strip() for p in m[1].split("|")]


def result(parts, version, sha):
    """'PASS', or why this line is not one. None: it is about another DMG."""
    d = {}
    for p in parts[1:]:
        k, _, v = p.partition(":")
        d[k.strip().lower()] = v.strip()
    ran = d.get("ran on", "")
    m = re.search(r"sha256\s+([0-9a-f]{64})\b", ran)
    if m and m[1] != sha:
        return None, d
    if not m or not re.match(r"signed " + re.escape(version) + r"(?![\w.])", ran):
        return f'"ran on: {ran}" is not "signed {version} sha256 <this DMG>"', d
    r = d.get("result", "")
    if r != "PASS":
        ok = re.match(r"FAIL\b|NOT CLEARED:\s*\S", r)
        return r if ok else f'unreadable result "{r}": only PASS, FAIL or NOT CLEARED: <what>', d
    if len(d.get("did", "")) < 10 or d["did"].startswith("<"):
        return "PASS without what was done as a customer (did:)", d
    if not LINK.search(d.get("evidence", "")):
        return f"PASS without a link to the evidence (evidence:). Links that count: {LINKS_THAT_COUNT}", d
    return "PASS", d


def verdicts(app, version, sha, wanted, found):
    """For each entry (id, text): (passed, what to print)."""
    ids = {i for i, _ in wanted}
    qa, others, gaps, stale, other_dmg = {}, {}, {}, [], set()
    for issue, c in found:
        by_agent, where = c.get("authorAgentId"), f"/NAR/issues/{issue}#comment-{c['id']}"
        for parts in lines(c.get("body"), "TEST"):
            m = re.match(r"notes ([0-9a-f]{12})\b\s*(.*)", parts[0])
            if not m:
                continue
            verdict, d = result(parts, version, sha)
            if verdict is None:
                other_dmg.add(m[1])
            elif by_agent != PRODUCT_QA:
                others[m[1]] = (verdict, where)
            elif m[1] in ids:
                qa[m[1]] = (c["createdAt"], verdict, d, where)
            else:
                stale.append(m[2])
        # Yun's own comment: not an agent's, nor one written by a run for Yun.
        if c.get("authorUserId") == YUN and not any(
                c.get(k) for k in ("authorAgentId", "createdByRunId", "derivedAuthorAgentId", "derivedCreatedByRunId")):
            for parts in lines(c.get("body"), "ACCEPT GAP"):
                if len(parts) == 3 and parts[0] == f"{app} {version}" and parts[2] and not parts[2].startswith("<"):
                    gaps[parts[1]] = (c["createdAt"], parts[2], where)
    out = []
    for i, _ in wanted:
        at, verdict, d, where = qa.get(i, ("", None, {}, ""))
        if verdict == "PASS":
            out.append((True, f"PASS by Product QA: {d['did']}\n       evidence {d['evidence']}\n       result {where}"))
        elif i in gaps and gaps[i][0] > at:
            out.append((True, f"GAP ACCEPTED BY YUN: {gaps[i][1]}\n       Product QA's result: {verdict or 'none'}\n       {gaps[i][2]}"))
        elif verdict:
            out.append((False, f"Product QA's result is {verdict}\n       {where}"))
        else:
            why = "no result from Product QA for this DMG and this wording"
            if i in others:
                why += f"\n       {others[i][0]} at {others[i][1]} was not posted by Product QA, so it does not count"
            if i in other_dmg:
                why += "\n       there is a result for another DMG, not this sha256"
            if stale:
                why += "\n       Product QA tested other wording of: " + "; ".join(dict.fromkeys(stale))
            out.append((False, why))
    return out


def wanted_entries(app, version, changelog):
    got = entries(section(changelog, version))
    if not got:
        raise Refused(f"CHANGELOG.md has no entries for {app} {version}")
    return got


def check(files, notes=None, changelog=None, links=None, read=comments):
    if changelog is None:
        changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    for dmg in dmgs(files):
        app, version, sha = release(dmg)
        want = wanted_entries(app, version, changelog)
        if notes is not None and [i for i, _ in entries(notes.replace("\r", ""))] != [i for i, _ in want]:
            raise Refused(f"the notes to publish are not CHANGELOG.md's {version} section, so they were not tested")
        issues = linked(app, sha, links)
        print(f"  {app} {version}, sha256 {sha}\n  {len(want)} release-notes entries, results in {', '.join(issues) or 'no ticket yet'}")
        stop = None
        for (i, text), (ok, said) in zip(want, verdicts(app, version, sha, want, [(n, c) for n in issues for c in read(n)])):
            print(f"  {'ok     ' if ok else 'REFUSED'} {i} {headline(text)}\n       {said}")
            if not ok and stop is None:
                stop = f"{i} {headline(text)}"
        if stop:
            raise Refused(f"stopped at release-notes entry {stop}\n"
                          f"  Product QA uses each entry on {dmg} as a customer would.\n"
                          f"  The lines to fill in: tools/release-notes-gate.py template <dmg>. Then: link <dmg> <ticket>.")


def template(dmg, changelog=None):
    app, version, sha = release(dmg)
    if changelog is None:
        changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    print(f"{app} {version}: Product QA posts one line per entry on the release's ticket.\n"
          f"Evidence links that count: {LINKS_THAT_COUNT}\n")
    for i, text in wanted_entries(app, version, changelog):
        print(f"{text}\n\nTEST: notes {i} {headline(text)} | asked on: signed | ran on: signed {version} sha256 {sha} | "
              "by: Product QA | did: <what you did as a customer> | evidence: <link> | result: <PASS, FAIL or NOT CLEARED: what>\n")


def self_test():
    log = ("# Changelog\n\n## [Unreleased]\n- not yet\n\n## 1.0.2 — 2026-12-25\n\nAn intro that\npromises something.\n\n### Added\n"
           "- **Chrome can connect.** Press Connect\n  in Settings.\n  - a detail\n\n  More of it.\n- Second | thing works.\n\n"
           "Requires macOS 14 or later.\n\n## [1.0.1] - 2026-12-01\n- old\n")
    want = entries(section(log, "1.0.2"))
    assert [t for _, t in want] == ["An intro that promises something.",
                                    "**Chrome can connect.** Press Connect in Settings. - a detail More of it.",
                                    "Second | thing works."], want
    assert entries("- a b\n  c") == entries("- a\n  b c") != entries("- a b d")
    assert [t for _, t in entries(section(log, "1.0.1"))] == ["old"] and not entries(section(log, "1.0"))
    import contextlib, io
    with tempfile.TemporaryDirectory() as t:
        t = Path(t)
        dmg = t / "Univocal-1.0.2.dmg"
        dmg.write_bytes(b"signed")
        sha, links, posted = sha256(dmg), {"Univocal": t / "links"}, []

        def line(n, res="PASS", s=sha, did="pressed Connect, read a page", ev="[shot](/NAR/issues/NAR-1#c)", ran="signed 1.0.2", log=log):
            i, text = entries(section(log, "1.0.2"))[n]
            return (f"TEST: notes {i} {headline(text)} | asked on: signed | ran on: {ran} sha256 {s} | by: Product QA | "
                    f"did: {did} | evidence: {ev} | result: {res}")

        def post(*body, agent=PRODUCT_QA, user=None, **more):
            posted.append(dict(id=str(len(posted)), createdAt="%05d" % len(posted), authorAgentId=agent, authorUserId=user,
                               body="\n".join(body), **more))

        def run(want=None, files=None, **k):
            out = io.StringIO()
            try:
                with contextlib.redirect_stdout(out):
                    check([str(f) for f in files or [dmg]], links=links, read=lambda n: posted, **dict({"changelog": log}, **k))
                got = None
            except Refused as e:
                got = out.getvalue() + str(e)
            assert (got is None) == (want is None) and (want is None or want in got), (want, got, out.getvalue())
            return out.getvalue()
        gap = f"ACCEPT GAP: Univocal 1.0.2 | {want[1][0]} | Chrome waits for the store"
        yun = dict(agent=None, user=YUN)

        run("no result from Product QA")                                    # no ticket linked
        with contextlib.redirect_stdout(io.StringIO()):
            link(str(dmg), "NAR-1", links, lambda n: [])
            link(str(dmg), "NAR-2", links, lambda n: [])
        assert linked("Univocal", sha, links) == ["NAR-1", "NAR-2"]
        post(line(0), line(2)); run("stopped at release-notes entry " + want[1][0])   # one missing
        post(line(1), agent="the-builder"); run("not posted by Product QA")
        post(line(1), **yun); run("not posted by Product QA")                # nor a PASS by Yun
        post(line(1)); assert run().count("PASS by Product QA") == 3
        upload = "/api/attachments/0b6f3c1e-8a52-4d0e-9c77-5d2f1e6a9b04/content"
        post(line(1, ev=f"[shot]({upload})")); run()                        # an uploaded file
        post(line(1, ev=upload)); run()
        post(line(1, "FAIL")); run("result is FAIL")                        # the newest counts
        post(line(1, "NOT CLEARED: Chrome")); run("NOT CLEARED: Chrome")
        for bad, why in ((line(1, "PASS except Edge"), "unreadable result"), (line(1, "pass"), "unreadable result"),
                         (line(1, did="<what you did as a customer>"), "without what was done"), (line(1, did=""), "without what was done"),
                         (line(1, ev="<link>"), "without a link"), (line(1, ev="saw it"), "without a link"),
                         (line(1, ev="saw it"), "count: " + LINKS_THAT_COUNT), (line(1, ev="/api/attachments/<id>/content"), "without a link"),
                         (line(1, ev="/api/attachments/shot.png"), "without a link"), (line(1, ev=upload[:-8]), "without a link"),
                         (line(1, ran="dev 1.0.2"), "is not \"signed 1.0.2"), (line(1, ran="signed 1.0.1"), "is not \"signed 1.0.2")):
            post(bad); run(why)
        post(gap, agent="the-builder"); run("is not")   # no agent can accept a gap
        post(gap, createdByRunId="r", **yun); run("is not")
        post(gap.replace("1.0.2", "1.0.3"), **yun); run("is not")            # another version
        post(gap.replace(want[1][0], want[0][0]), **yun); run("is not")      # another entry
        post(gap.rsplit("|", 1)[0] + "| <why>", **yun); run("is not")
        post(gap, **yun); assert "GAP ACCEPTED BY YUN: Chrome waits" in run()
        post(line(1, "FAIL")); run("result is FAIL")                        # newer than Yun's OK
        post("- `" + line(1) + "`"); run()
        reworded = log.replace("Press Connect", "Click Connect")
        run("tested other wording", changelog=reworded)
        run("no entries", changelog="# Changelog\n")
        run(notes=section(log, "1.0.2").replace("\n", "\r\n")); run("not CHANGELOG.md's", notes=section(reworded, "1.0.2"))
        feed = t / "appcast.xml"
        item = '<item><enclosure url="https://x/updates/Univocal-%s.dmg"/></item>'
        feed.write_text("<rss><channel>%s%s</channel></rss>" % (item % "1.0.1", item % "1.0.2")); run(files=[feed])
        dmg.write_bytes(b"signed again"); run("no result from Product QA"); run("no result from Product QA", files=[feed])
        with contextlib.redirect_stdout(io.StringIO()):
            link(str(dmg), "NAR-1", links, lambda n: [])
        run("another DMG")
        run("no DMG at", files=[t / "Univocal-1.0.4.dmg"]); run("not named", files=[t / "Univocal.dmg"])
        run("no DMG or appcast", files=[t / "notes.txt"])
        for k in ("PAPERCLIP_API_URL", "PAPERCLIP_API_KEY"):
            os.environ.pop(k, None)
        try:
            comments("NAR-1")
            raise AssertionError("read comments without Paperclip")
        except Refused:
            pass
    print("release-notes-gate self-test ok")


def main(a):
    if a == ["--self-test"]:
        return self_test()
    try:
        if len(a) == 2 and a[0] == "template":
            template(a[1])
        elif len(a) == 3 and a[0] == "link":
            link(a[1], a[2])
        elif len(a) > 3 and a[:2] == ["check", "--notes"]:
            check(a[3:], notes=Path(a[2]).read_text(encoding="utf-8"))
        elif len(a) > 1 and a[0] == "check" and not a[1].startswith("-"):
            check(a[1:])
        else:
            sys.exit(__doc__)
    except (Refused, OSError, ValueError, KeyError, TypeError, ET.ParseError) as e:
        sys.stdout.flush()
        sys.exit(f"REFUSED: {e}")


if __name__ == "__main__":
    main(sys.argv[1:])
