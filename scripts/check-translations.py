#!/usr/bin/env python3
"""Checks that every text of the iOS app has its Russian, after a build (the iOS workflow runs it).

The Swift compiler writes each file's localizable strings to a `.stringsdata` file in the build's
DerivedData: the very keys the app looks up at run time. Each must be in the String Catalog of the
code it comes from (the app's, AeonCore's, AeonChat's) with a Russian translation. Strings with no
letters (a lone `%lld`, `%lld%%`) need none, and code that isn't ours (ForeskoChatSDK) has its own.

    scripts/check-translations.py <DerivedData folder>...
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Where a file's strings are looked up, by where the file is.
CATALOGS = {
    "ios/Aeon/Aeon/": "ios/Aeon/Aeon/Localizable.xcstrings",
    "ios/AeonCore/Sources/AeonCore/": "ios/AeonCore/Sources/AeonCore/Resources/Localizable.xcstrings",
    "ios/AeonChat/Sources/AeonChat/": "ios/AeonChat/Sources/AeonChat/Resources/Localizable.xcstrings",
}
SPECIFIER = re.compile(r"%(\d+\$)?(l{0,2}[diuf@]|%)")


def translated(entry):
    """Whether a catalog entry has Russian: a string, or every plural form."""
    ru = entry.get("localizations", {}).get("ru", {})
    if "stringUnit" in ru:
        return bool(ru["stringUnit"].get("value", "").strip())
    forms = ru.get("variations", {}).get("plural", {})
    return bool(forms) and all(form.get("stringUnit", {}).get("value", "").strip() for form in forms.values())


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
                if entry is None or not translated(entry):
                    where = os.path.basename(data.get("source", "?"))
                    missing.add(f"{where}: {key!r} (not in {os.path.basename(os.path.dirname(catalog))}'s catalog)"
                                if entry is None else f"{where}: {key!r} (no Russian)")
    for line in sorted(missing):
        print(f"::error::no Russian for {line}")
    if missing:
        sys.exit(f"translations: {len(missing)} of {len(checked)} strings have no Russian")
    print(f"translations: all {len(checked)} strings have their Russian")


if __name__ == "__main__":
    main(sys.argv[1:])
