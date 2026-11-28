#!/usr/bin/env python3
"""Checks that every text of the iOS app has its Russian: run on what `xcodebuild -exportLocalizations
-exportLanguage ru` exported (the iOS workflow does). Xcode exports every string it finds in the code
and the String Catalogs, ours and the packages'; a string of ours with no Russian fails the check.
Strings with no letters (a lone `%lld`, `%lld%%`) need none.

    scripts/check-translations.py <the folder -exportLocalizations wrote>
"""
import glob
import re
import sys
import xml.etree.ElementTree as ET

NS = {"x": "urn:oasis:names:tc:xliff:document:1.2"}
# Strings of packages that aren't ours, which carry their own languages or none.
FOREIGN = ("ForeskoChatSDK",)


def main(folder):
    xliffs = glob.glob(f"{folder}/**/*.xliff", recursive=True)
    if not xliffs:
        sys.exit(f"translations: no .xliff under {folder}")
    missing = []
    total = 0
    for path in xliffs:
        for file in ET.parse(path).getroot().findall("x:file", NS):
            original = file.get("original", "")
            if any(name in original for name in FOREIGN):
                continue
            for unit in file.iter(f"{{{NS['x']}}}trans-unit"):
                source = unit.findtext("x:source", default="", namespaces=NS)
                if not re.search(r"[A-Za-z]", re.sub(r"%(\d+\$)?(l{0,2}[diuf@]|%)", "", source)):
                    continue
                total += 1
                target = unit.find("x:target", NS)
                if target is None or not (target.text or "").strip() or target.get("state") in ("new", "needs-translation"):
                    missing.append(f"{original}: {source}")
    for line in sorted(set(missing)):
        print(f"::error::no Russian for {line}")
    if missing:
        sys.exit(f"translations: {len(set(missing))} of {total} strings have no Russian")
    print(f"translations: all {total} strings have their Russian")


if __name__ == "__main__":
    main(sys.argv[1])
