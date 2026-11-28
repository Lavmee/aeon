#!/usr/bin/env python3
"""Writes the licenses of what the iPhone app is built from to ios/Aeon/Aeon/Settings/Licenses.json,
for the app's Licenses screen: Aeon's own, and those of the Rust crates linked into its core
(aeon-mobile for aarch64-apple-ios; proc macros and build dependencies end up in no binary).

Each crate's text is the one its authors ship with it (its copyright lines are what MIT and the
like ask to be kept); of licenses offered as a choice, the shortest to honour is taken.

    scripts/licenses.py           write the file
    scripts/licenses.py --check   fail if the file is not what Cargo.lock gives (the iOS workflow)
"""

import hashlib
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "ios", "Aeon", "Aeon", "Settings", "Licenses.json")
# The standard texts of licenses some crates name but ship no text of.
TEXTS = os.path.join(ROOT, "scripts", "license-texts")
TARGET = "aarch64-apple-ios"
CORE = "aeon-mobile"

# Of licenses offered as a choice, the first here is taken: the ones that ask least.
PREFERRED = ["MIT", "MIT-0", "0BSD", "Zlib", "ISC", "BSD-2-Clause", "BSD-3-Clause", "Unlicense",
             "CC0-1.0", "BSL-1.0", "Apache-2.0", "Unicode-3.0", "CDLA-Permissive-2.0", "MPL-2.0"]

# How a license file tells what it is, by its words.
SIGNS = [
    ("Apache-2.0", ["Apache License", "Version 2.0"]),
    ("MIT", ["Permission is hereby granted, free of charge"]),
    ("ISC", ["Permission to use, copy, modify, and/or distribute"]),
    ("BSD-3-Clause", ["Redistribution and use in source and binary forms", "Neither the name"]),
    ("BSD-2-Clause", ["Redistribution and use in source and binary forms"]),
    ("Zlib", ["This software is provided 'as-is'"]),
    ("Unlicense", ["This is free and unencumbered software"]),
    ("MPL-2.0", ["Mozilla Public License"]),
    ("Unicode-3.0", ["UNICODE LICENSE"]),
    ("CC0-1.0", ["CC0"]),
    ("BSL-1.0", ["Boost Software License"]),
    ("CDLA-Permissive-2.0", ["Community Data License Agreement"]),
]

LICENSE_FILE = re.compile(r"^(licen[cs]e|copying|notice|copyright|unlicense)([-._].*)?$", re.I)


def metadata():
    out = subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", TARGET,
         "--manifest-path", os.path.join(ROOT, "Cargo.toml")],
        check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def linked(meta):
    """The packages the core links: its normal dependencies for the target, with the features a
    build of the core turns on, past no proc macro. cargo tree resolves exactly that; the graph of
    cargo metadata also holds what only optional features bring in, such as uniffi's bindgen
    behind the core's own `bindgen` feature, which only generates the Swift bindings."""
    out = subprocess.run(
        ["cargo", "tree", "-p", CORE, "--target", TARGET, "-e", "normal,no-proc-macro", "--prefix", "none",
         "--format", "{p}", "--locked", "--manifest-path", os.path.join(ROOT, "Cargo.toml")],
        check=True, capture_output=True, text=True).stdout
    wanted = {(m.group(1), m.group(2)) for m in re.finditer(r"^(\S+) v(\S+)", out, re.M)}
    members = set(meta["workspace_members"])
    return [p for p in meta["packages"] if (p["name"], p["version"]) in wanted and p["id"] not in members]


def tokens(expression):
    return re.findall(r"\(|\)|[^\s()]+", expression.replace("/", " OR "))


def parse(expression):
    """SPDX into ("or" | "and", [parts]) and license ids; WITH exceptions go with their license."""
    toks, pos = tokens(expression), [0]

    def peek():
        return toks[pos[0]] if pos[0] < len(toks) else None

    def take():
        pos[0] += 1
        return toks[pos[0] - 1]

    def factor():
        if peek() == "(":
            take()
            node = either()
            take()
            return node
        name = take()
        if peek() == "WITH":
            take()
            take()
        return name

    def both():
        parts = [factor()]
        while peek() == "AND":
            take()
            parts.append(factor())
        return parts[0] if len(parts) == 1 else ("and", parts)

    def either():
        parts = [both()]
        while peek() == "OR":
            take()
            parts.append(both())
        return parts[0] if len(parts) == 1 else ("or", parts)

    return either()


def chosen(node, available):
    """The licenses to honour: every part of an AND, the best-liked of an OR that has a text."""
    if isinstance(node, str):
        return {node}
    kind, parts = node
    if kind == "and":
        return set().union(*(chosen(p, available) for p in parts))
    options = [chosen(p, available) for p in parts]
    rank = lambda ids: (not ids <= available, max(PREFERRED.index(i) if i in PREFERRED else 99 for i in ids))
    return min(options, key=rank)


def kinds_of(text):
    """Every license whose words the file holds: one file may carry several (sha1_smol's BSD with
    an MIT notice), and some licenses quote another's words (Unicode's, MIT's first sentence)."""
    return {name for name, words in SIGNS if all(w in text for w in words)}


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read().strip().replace("\r\n", "\n")


def mit_text(authors):
    """The MIT terms under the authors' names, for a crate that ships none of its own."""
    body = read(os.path.join(ROOT, "LICENSE-MIT")).split("\n\n", 2)[2]
    holders = ", ".join(re.sub(r"\s*<[^>]*>", "", a) for a in authors) or "the authors"
    return "Copyright (c) " + holders + "\n\n" + body


def texts_of(package, problems):
    folder = os.path.dirname(package["manifest_path"])
    files = sorted(f for f in os.listdir(folder) if LICENSE_FILE.match(f) and os.path.isfile(os.path.join(folder, f)))
    if package.get("license_file"):
        files.append(package["license_file"])
    found = []  # (kinds, text) in file order; a NOTICE goes with whatever license
    for name in dict.fromkeys(files):
        text = read(os.path.join(folder, name))
        kinds = {"NOTICE"} if name.lower().startswith("notice") else kinds_of(text)
        found.append((kinds, text))
    expression = package.get("license") or ""
    if not expression:
        if not found:
            problems.append(package["name"] + ": no license at all")
        return "", [t for _, t in found]
    available = set().union(*(k for k, _ in found))
    wanted = chosen(parse(expression), available)
    texts = [t for k, t in found if k & wanted]
    # Files that don't say what they are (ring's, for one): with an AND every one is kept.
    if " AND " in expression:
        texts += [t for k, t in found if not k]
    texts += [t for k, t in found if "NOTICE" in k]
    for license_id in sorted(wanted - available):
        standard = os.path.join(TEXTS, license_id + ".txt")
        if license_id == "MIT":
            texts.append(mit_text(package.get("authors") or []))
        elif license_id == "Apache-2.0":
            texts.append(read(os.path.join(ROOT, "LICENSE-APACHE")))
        elif os.path.exists(standard):
            # MPL asks that whoever gets the program learns where its source is.
            source = package.get("repository") or package.get("homepage")
            texts.append(("Source code: %s\n\n" % source if source else "") + read(standard))
        elif not any(not k for k, _ in found):
            problems.append("%s %s: no text for %s" % (package["name"], package["version"], license_id))
    return expression, list(dict.fromkeys(texts))


def catalog():
    meta = metadata()
    problems, texts, components = [], {}, []

    def keep(text_list):
        ids = []
        for text in text_list:
            key = hashlib.sha1(text.encode()).hexdigest()[:12]
            texts[key] = text
            ids.append(key)
        return ids

    for package in sorted(linked(meta), key=lambda p: (p["name"], p["version"])):
        expression, found = texts_of(package, problems)
        components.append({
            "name": package["name"],
            "version": package["version"],
            "license": expression,
            "url": package.get("repository") or package.get("homepage"),
            "texts": keep(found),
        })
    app = {
        "name": "Aeon",
        "version": "",
        "license": "MIT OR Apache-2.0",
        "url": None,
        "texts": keep([read(os.path.join(ROOT, "LICENSE-MIT")), read(os.path.join(ROOT, "LICENSE-APACHE"))]),
    }
    return {"app": app, "components": components, "texts": texts}, problems


def main():
    data, problems = catalog()
    for problem in problems:
        print("licenses: " + problem, file=sys.stderr)
    if problems:
        sys.exit(1)
    rendered = json.dumps(data, ensure_ascii=False, indent=1, sort_keys=True) + "\n"
    if "--check" in sys.argv:
        current = open(OUT, encoding="utf-8").read() if os.path.exists(OUT) else ""
        if current != rendered:
            print("licenses: %s is not what Cargo.lock gives; run scripts/licenses.py" % os.path.relpath(OUT, ROOT), file=sys.stderr)
            sys.exit(1)
        print("licenses: up to date (%d components)" % len(data["components"]))
        return
    with open(OUT, "w", encoding="utf-8") as f:
        f.write(rendered)
    print("licenses: %d components, %d texts, %d KB" % (len(data["components"]), len(data["texts"]), len(rendered) // 1024))


if __name__ == "__main__":
    main()
