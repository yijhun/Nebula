#!/usr/bin/env python3
"""Fail if the English table in Localization.swift repeats a key.

A repeated key in a Swift dictionary literal compiles, then crashes the app
the first time an English string is looked up (that is, at launch in
English). Run by apple/build-app.sh and CI.
"""
import re
import sys
from collections import Counter
from pathlib import Path

path = Path(__file__).resolve().parent / "Notepro" / "Localization.swift"
src = path.read_text(encoding="utf-8")
start = src.index("let EN: [String: String] = [")
body = src[start:src.index("\n]", start)]
# A key is a string literal followed by a colon: "key": "value".
keys = re.findall(r'"((?:[^"\\]|\\.)*)"\s*:\s*"', body)
dups = [k for k, n in Counter(keys).items() if n > 1]
if dups:
    print(f"{path.name}: repeated English keys (the app would crash at launch):")
    for k in dups:
        print(f"  {k}")
    sys.exit(1)
print(f"{path.name}: {len(keys)} English keys, none repeated")
