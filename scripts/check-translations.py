#!/usr/bin/env python3
"""Checks that every text of the apps is in every language they speak, after a build (the iOS
workflow runs it).

The Swift compiler writes each file's localizable strings to a `.stringsdata` file in the build's
DerivedData: the very keys the app looks up at run time. Each must be in the String Catalog of the
code it comes from (the apps' one, which the iPhone and the Mac app share, AeonCore's, AeonChat's),
translated into every language of the project's `knownRegions`. Strings with no letters (a lone
`%lld`, `%lld%%`) need none, and code that isn't ours (ForeskoChatSDK) has its own. Each app's
InfoPlist catalog has every language for every key, and the menu bar app's `.lproj` folders must
each have every key of the others.

    scripts/check-translations.py <DerivedData folder>...
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Where a file's strings are looked up, by where the file is. The iPhone and the Mac app share one.
APPS = "ios/Aeon/Common/Localizable.xcstrings"
CATALOGS = {
    "ios/Aeon/Aeon/": APPS,
    "ios/Aeon/AeonMac/": APPS,
    "ios/Aeon/Common/": APPS,
    "ios/AeonCore/Sources/AeonCore/": "ios/AeonCore/Sources/AeonCore/Resources/Localizable.xcstrings",
    "ios/AeonChat/Sources/AeonChat/": "ios/AeonChat/Sources/AeonChat/Resources/Localizable.xcstrings",
}
SPECIFIER = re.compile(r"%(\d+\$)?(l{0,2}[diuf@]|%)")
PROJECT = "ios/Aeon/Aeon.xcodeproj/project.pbxproj"
# The texts of each app's Info.plist: no build lists their keys, so every one is checked.
INFO_PLISTS = ["ios/Aeon/Aeon/InfoPlist.xcstrings", "ios/Aeon/AeonMac/InfoPlist.xcstrings"]
MAC_RESOURCES = "mac/Resources"


def languages():
    """The languages the app speaks besides English: the project's `knownRegions`."""
    text = open(os.path.join(ROOT, PROJECT)).read()
    regions = re.search(r"knownRegions = \(([^)]*)\);", text).group(1)
    names = [name.strip().strip('"') for name in regions.split(",")]
    return sorted(name for name in names if name and name not in ("en", "Base"))


def translated(entry, language):
    """Whether a catalog entry has the language: a string, or plural forms with "other"."""
    unit = entry.get("localizations", {}).get(language, {})
    if "stringUnit" in unit:
        return bool(unit["stringUnit"].get("value", "").strip())
    forms = unit.get("variations", {}).get("plural", {})
    return "other" in forms and all(form.get("stringUnit", {}).get("value", "").strip() for form in forms.values())


def mac_gaps():
    """Keys some of the menu bar app's `.lproj` files have and others lack."""
    key = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=', re.M)
    tables = {}
    for folder in sorted(glob.glob(os.path.join(ROOT, MAC_RESOURCES, "*.lproj"))):
        for path in glob.glob(os.path.join(folder, "*.strings")):
            tables.setdefault(os.path.basename(path), {})[os.path.basename(folder)] = set(key.findall(open(path).read()))
    gaps = []
    for table, by_language in tables.items():
        every = set().union(*by_language.values())
        for language, keys in by_language.items():
            gaps += [f"{language}/{table}: {k!r}" for k in sorted(every - keys)]
    return gaps


def info_plist_gaps(wanted):
    """Keys of the apps' InfoPlist catalogs without some language."""
    gaps = []
    for path in INFO_PLISTS:
        for key, entry in json.load(open(os.path.join(ROOT, path)))["strings"].items():
            lacking = [language for language in wanted if not translated(entry, language)]
            if lacking:
                gaps.append(f"{path}: {key!r} has no {', '.join(lacking)}")
    return gaps


def catalog_of(source):
    relative = os.path.relpath(source, ROOT) if os.path.isabs(source) else source
    # The runner's checkout lies elsewhere than this script's: match by the repository's own path.
    for prefix, catalog in CATALOGS.items():
        at = relative.find(prefix)
        if at >= 0:
            return catalog
    return None


def main(folders):
    catalogs = {path: json.load(open(os.path.join(ROOT, path)))["strings"] for path in set(CATALOGS.values())}
    files = [f for folder in folders for f in glob.glob(f"{folder}/**/*.stringsdata", recursive=True)]
    if not files:
        sys.exit("translations: no .stringsdata under " + " ".join(folders) + ": was the app built?")
    wanted = languages()
    missing, checked = set(), set()
    for path in files:
        data = json.load(open(path))
        source = data.get("source", "")
        # A file gone since an earlier build into the same DerivedData leaves its strings behind.
        if not os.path.exists(source):
            continue
        catalog = catalog_of(source)
        if catalog is None:
            continue
        for table, strings in data.get("tables", {}).items():
            if table != "Localizable":
                continue
            for string in strings:
                key = string["key"]
                if not re.search(r"[A-Za-z]", SPECIFIER.sub("", key)):
                    continue
                checked.add((catalog, key))
                entry = catalogs[catalog].get(key)
                where = os.path.basename(data.get("source", "?"))
                if entry is None:
                    owner = "the apps'" if catalog == APPS else f"{os.path.basename(os.path.dirname(os.path.dirname(catalog)))}'s"
                    missing.add(f"{where}: {key!r} is not in {owner} catalog")
                    continue
                lacking = [language for language in wanted if not translated(entry, language)]
                if lacking:
                    missing.add(f"{where}: {key!r} has no {', '.join(lacking)}")
    missing.update(info_plist_gaps(wanted))
    missing.update(f"the menu bar app's {gap} is missing" for gap in mac_gaps())
    for line in sorted(missing):
        print(f"::error::{line}")
    if missing:
        sys.exit(f"translations: {len(missing)} problems in {len(checked)} strings and {len(wanted)} languages")
    print(f"translations: all {len(checked)} strings are in all {len(wanted)} languages ({', '.join(wanted)})")


if __name__ == "__main__":
    main(sys.argv[1:])
