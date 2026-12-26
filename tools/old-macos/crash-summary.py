#!/usr/bin/python3 -I
"""Prints the lines of a macOS crash report (.ips) that say what crashed."""
import json
import sys

header, body = open(sys.argv[1], encoding="utf-8").read().split("\n", 1)
head, report = json.loads(header), json.loads(body)
exc = report.get("exception", {})
print("crash report: %s %s, macOS %s" % (
    report.get("procName"), head.get("app_version"), head.get("os_version")))
print("  %s %s" % (exc.get("type"), exc.get("signal", "")))
for messages in report.get("asi", {}).values():
    for message in messages:
        print("  " + message)
images = report.get("usedImages", [])
frames = report.get("threads", [])[report.get("faultingThread", 0)].get("frames", [])
for frame in frames[:8]:
    index = frame.get("imageIndex", -1)
    image = images[index].get("name", "?") if 0 <= index < len(images) else "?"
    print("  %s: %s" % (image, frame.get("symbol", hex(frame.get("imageOffset", 0)))))
