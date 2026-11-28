#!/usr/bin/env python3
"""Checks the relative links and anchors in the repository's docs (the Docs workflow runs it).

Goes through the `*.md` and `llms.txt` files git tracks and checks every relative link
`[text](path#anchor)`, reference definition `[label]: path` and `<a href="path">`:
  - the path stays inside the repository, and the file or folder exists with the same letter case
    (Linux and GitHub tell case apart, macOS doesn't);
  - an `#anchor` into a `*.md` file is declared as `<a id="...">` (or `name="..."`) or matches the
    slug GitHub makes of a heading.

Links with a scheme (`https:`, `mailto:`...), code blocks and spans, and HTML comments aren't
checked, nor anchors into files other than `*.md`. Only Python's standard library.

    scripts/check-links.py    # from any folder; exits 0 when no link is broken
"""

from __future__ import annotations

import html
import os
import re
import subprocess
import sys
import unicodedata
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parent.parent

FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
HTML_COMMENT = re.compile(r"<!--.*?-->", re.DOTALL)
CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`)((?:(?!\n[ \t]*\n).)+?)(?<!`)\1(?!`)", re.DOTALL)
INLINE_LINK = re.compile(
    r"!?\[(?:[^\[\]\\]|\\.|\[[^\[\]]*\])*\]"
    r"\(\s*(?:<([^<>\n]*)>|((?:[^\s()\\]|\\.|\([^\s()]*\))*))"
    r"(?:\s+(?:\"[^\"]*\"|'[^']*'|\([^()]*\)))?\s*\)"
)
REFERENCE_DEFINITION = re.compile(r"^ {0,3}\[[^\]]+\]:[ \t]*(?:<([^<>\n]*)>|(\S+))", re.MULTILINE)
HTML_HREF = re.compile(r"<a\s[^>]*?\bhref\s*=\s*[\"']([^\"']*)[\"']", re.IGNORECASE)
HTML_ANCHOR = re.compile(r"<[a-zA-Z][^>]*?\s(?:id|name)\s*=\s*[\"']([^\"']+)[\"']", re.IGNORECASE)
HEADING = re.compile(r"^ {0,3}#{1,6}(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$")
SCHEME = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*:")


def tracked_docs() -> list[Path]:
    """The `*.md` and `llms.txt` files git tracks, in any folder, that are on disk."""
    listing = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", "*.md", "llms.txt", "*/llms.txt"],
        check=True,
        capture_output=True,
    ).stdout.decode()
    files = (ROOT / name for name in listing.split("\0") if name)
    return sorted(path for path in files if path.is_file())


def blank(match: re.Match[str]) -> str:
    """The match turned into spaces, keeping its line breaks and positions."""
    return re.sub(r"[^\n]", " ", match.group(0))


def without_code_blocks(text: str) -> str:
    """The text with its code blocks' lines and HTML comments blanked out."""
    lines = HTML_COMMENT.sub(blank, text).split("\n")
    fence: str | None = None
    for index, line in enumerate(lines):
        opening = FENCE.match(line)
        if fence is None:
            if opening:
                fence = opening.group(1)
                lines[index] = ""
        else:
            if line.strip().startswith(fence) and set(line.strip()) == {fence[0]}:
                fence = None
            lines[index] = ""
    return "\n".join(lines)


def heading_slug(raw: str) -> str:
    """A heading's slug as GitHub makes it (`github-slugger`), not counting repeats."""
    text = re.sub(r"!\[[^\]]*\]\([^)]*\)", "", raw)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = html.unescape(re.sub(r"<[^>]+>", "", text)).replace("`", "").replace("*", "")
    slug = []
    for char in text.lower():
        category = unicodedata.category(char)
        if char == " ":
            slug.append("-")
        elif char in "-_" or category[0] in "LM" or category in ("Nd", "Nl"):
            slug.append(char)
    return "".join(slug)


def anchors(path: Path, cache: dict[Path, set[str]]) -> set[str]:
    """A `*.md` file's anchors: HTML elements' `id` and `name`, and headings' slugs with their repeat numbers."""
    if path not in cache:
        text = without_code_blocks(path.read_text(encoding="utf-8"))
        found = set(HTML_ANCHOR.findall(text))
        occurrences: dict[str, int] = {}
        for line in text.split("\n"):
            heading = HEADING.match(line)
            if not heading:
                continue
            base = heading_slug(heading.group(1) or "")
            slug = base
            while slug in occurrences:
                occurrences[base] += 1
                slug = f"{base}-{occurrences[base]}"
            occurrences[slug] = 0
            found.add(slug)
        cache[path] = found
    return cache[path]


def exists_with_exact_case(path: Path, listings: dict[Path, set[str]]) -> bool:
    """Whether `path` exists inside the repository, comparing names case-sensitively."""
    current = ROOT
    for part in path.relative_to(ROOT).parts:
        if current not in listings:
            try:
                listings[current] = set(os.listdir(current))
            except (NotADirectoryError, FileNotFoundError):
                listings[current] = set()
        if part not in listings[current]:
            return False
        current = current / part
    return True


def link_targets(text: str) -> list[tuple[int, str]]:
    """A document's link targets with their line numbers, leaving out code blocks and spans."""
    prose = CODE_SPAN.sub(blank, without_code_blocks(text))
    found = []
    for pattern in (INLINE_LINK, REFERENCE_DEFINITION, HTML_HREF):
        for match in pattern.finditer(prose):
            target = next((group for group in match.groups() if group is not None), "")
            found.append((prose.count("\n", 0, match.start()) + 1, target))
    return sorted(found)


def relative_target(target: str) -> str | None:
    """The target unescaped if the link is relative, else `None`."""
    target = re.sub(r"\\(.)", r"\1", target.strip())
    if not target or SCHEME.match(target) or target.startswith("//"):
        return None
    return target


def check_target(
    source: Path,
    target: str,
    anchor_cache: dict[Path, set[str]],
    listings: dict[Path, set[str]],
) -> str | None:
    """Why the relative link `target` in `source` is broken, or `None`."""
    address, _, fragment = target.partition("#")
    address = unquote(address.partition("?")[0])
    if address:
        base = ROOT if address.startswith("/") else source.parent
        resolved = Path(os.path.normpath(base / address.lstrip("/")))
    else:
        resolved = source
    if resolved != ROOT and ROOT not in resolved.parents:
        return "the path leads outside the repository"
    if not exists_with_exact_case(resolved, listings):
        return "no such file or folder"
    if fragment and resolved.is_file() and resolved.suffix == ".md":
        if unquote(fragment) not in anchors(resolved, anchor_cache):
            return f"no anchor #{fragment} in {resolved.relative_to(ROOT)}"
    return None


def main() -> int:
    anchor_cache: dict[Path, set[str]] = {}
    listings: dict[Path, set[str]] = {}
    documents = tracked_docs()
    checked = 0
    broken = 0
    for source in documents:
        for line, raw_target in link_targets(source.read_text(encoding="utf-8")):
            target = relative_target(raw_target)
            if target is None:
                continue
            checked += 1
            reason = check_target(source, target, anchor_cache, listings)
            if reason:
                broken += 1
                print(f"{source.relative_to(ROOT)}:{line}: {target} -- {reason}")
    print(
        f"links: {len(documents)} files, {checked} relative links, {broken} broken",
        file=sys.stderr,
    )
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
