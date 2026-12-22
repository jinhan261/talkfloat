#!/usr/bin/env python3
"""Fail when the in-app update feed is older than the release offered in README.

Run before and after publishing. Needs no network: the README download link and
docs/updates/appcast.xml are both part of the release commit.
"""
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def version(text):
    return tuple(int(part) for part in text.split("."))


def offered(readme):
    found = re.search(r"releases/tag/v(\d+\.\d+\.\d+)", readme)
    if not found:
        raise ValueError("README has no versioned release link")
    return found.group(1)


def feed(xml):
    versions = []
    for item in ET.fromstring(xml).iter("item"):
        node = item.find(SPARKLE + "shortVersionString")
        value = node.text if node is not None else item.find("enclosure").get(SPARKLE + "shortVersionString")
        versions.append(value.strip())
    if not versions:
        raise ValueError("Update feed is empty")
    return max(versions, key=version)


def main():
    release = offered((ROOT / "README.md").read_text(encoding="utf-8"))
    current = feed((ROOT / "docs/updates/appcast.xml").read_text(encoding="utf-8"))
    print(f"README offers {release}; update feed offers {current}.")
    if version(current) < version(release):
        print("Installed copies will report that they are up to date. Sign the DMG and update the feed.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
