#!/usr/bin/env python3
"""Fails when a UI string has no Spanish / French / Japanese translation.

Every user-facing string is written as L.t(english, chinese). This script
extracts each English literal from the sources (interpolations become %@) and
checks that all three tables in Translations.swift carry it: plain strings in
`es` / `fr` / `ja`, sentences with values in `esTemplates` / `frTemplates` /
`jaTemplates`. Run by scripts/run-tests.sh, so a new string can't ship
half-localized.
"""
import glob
import io
import json
import re
import sys

# Text sent to the language model rather than shown in the UI.
EXEMPT_PREFIXES = ("User glossary — ",)


def parse_string(src, i):
    """src[i] is an opening quote. Returns (template, has_interpolation), or None for a multi-line literal."""
    if src.startswith('"""', i):
        return None
    i += 1
    out, interp = [], False
    while True:
        c = src[i]
        if c == "\\":
            n = src[i + 1]
            if n == "(":
                depth, i = 1, i + 2
                while depth:
                    ch = src[i]
                    if ch == '"':
                        i += 1
                        while src[i] != '"':
                            i += 2 if src[i] == "\\" else 1
                    elif ch == "(":
                        depth += 1
                    elif ch == ")":
                        depth -= 1
                    i += 1
                out.append("%@")
                interp = True
                continue
            out.append({"n": "\n", "t": "\t"}.get(n, n))
            i += 2
            continue
        if c == '"':
            return "".join(out), interp
        out.append(c)
        i += 1


def ui_strings():
    found = {}
    for path in sorted(glob.glob("Sources/VoxKit/*.swift")):
        if path.endswith("Translations.swift"):
            continue
        src = io.open(path, encoding="utf-8").read()
        for m in re.finditer(r"\bL\.t\(\s*", src):
            if src[m.end()] != '"':
                continue
            parsed = parse_string(src, m.end())
            if parsed is None or parsed[0].startswith(EXEMPT_PREFIXES):
                continue
            line = src.count("\n", 0, m.start()) + 1
            found.setdefault(parsed[0], (parsed[1], "%s:%d" % (path.split("/")[-1], line)))
    return found


def table(src, name):
    body = re.search(r"static let %s: \[String: String\] = \[(.*?)\n    \]" % name, src, re.S).group(1)
    return {json.loads('"%s"' % k) for k in re.findall(r'^\s*"((?:[^"\\]|\\.)*)":\s*"', body, re.M)}


def main():
    strings = ui_strings()
    src = io.open("Sources/VoxKit/Translations.swift", encoding="utf-8").read()
    missing = 0
    for lang in ("es", "fr", "ja"):
        plain, templates = table(src, lang), table(src, lang + "Templates")
        for english, (interp, where) in strings.items():
            if english not in (templates if interp else plain):
                missing += 1
                print("  ✗ [%s] %s  %s" % (lang, where, json.dumps(english, ensure_ascii=False)))
    if missing:
        print("❌ %d missing translation(s) — add them to Sources/VoxKit/Translations.swift" % missing)
        sys.exit(1)
    print("✓ all %d UI strings are translated into es / fr / ja" % len(strings))


if __name__ == "__main__":
    main()
