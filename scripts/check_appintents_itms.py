#!/usr/bin/env python3
"""
Pre-upload ITMS-90626 AppIntents / Siri Support Metadata Validator.

App Store Connect rejects uploads with ITMS-90626 ("Invalid Siri Support")
when ANY AppIntent, AppEntity, AppEnum, parameter, or AppShortcut metadata
(even with `isDiscoverable = false`) contains Apple platform or product names
such as 'mac', 'iphone', 'ipad', 'ios', 'siri', 'apple', 'imessage', etc.

Checks both:
  1. Swift source annotations in `Intents.swift` (`title`, `IntentDescription`,
     `@Parameter`, `@Property`, `Summary`, `DisplayRepresentation`, `phrases`)
  2. Compiled `Metadata.appintents/extract.actionsdata` JSON bundles when given.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import sys

FORBIDDEN_RE = re.compile(
    r"\b("
    r"mac|macos|macbook|imac|"
    r"iphone|ipad|ipados|ipod|ios|watchos|tvos|visionos|"
    r"apple|siri|shortcuts|airpods|homepod|carplay|imessage|facetime|icloud|testflight"
    r")\b",
    re.IGNORECASE,
)


def check_text(where: str, text: str, errors: list[str]) -> None:
    for m in FORBIDDEN_RE.finditer(text):
        errors.append(f"ITMS-90626 violation in {where}: {text!r} contains forbidden term {m.group(0)!r}")


def scan_actionsdata(path: Path) -> list[str]:
    errors: list[str] = []
    doc = json.loads(path.read_text(encoding="utf-8"))

    def walk(node: object, trail: str) -> None:
        if isinstance(node, dict):
            if "alternatives" in node and isinstance(node.get("key"), str):
                check_text(f"{path.name}:{trail}", node["key"], errors)
            if isinstance(node.get("formatString"), str):
                check_text(f"{path.name}:{trail}.formatString", node["formatString"], errors)
            ident = node.get("identifier") or node.get("name") or node.get("actionIdentifier")
            for k, v in node.items():
                if k in ("mangledTypeName", "mangledTypeNameV2", "fullyQualifiedTypeName", "effectiveBundleIdentifiers"):
                    continue
                sub = f"{trail}.{k}" if not ident else f"{trail}[{ident}].{k}"
                walk(v, sub)
        elif isinstance(node, list):
            for idx, item in enumerate(node):
                walk(item, f"{trail}[{idx}]")

    walk(doc, "root")
    return errors


def scan_intents_swift(path: Path) -> list[str]:
    errors: list[str] = []
    lines = path.read_text(encoding="utf-8").splitlines()
    meta_line_re = re.compile(
        r"(static\s+let\s+title|IntentDescription|@Parameter|@Property|Summary\(|DisplayRepresentation|shortTitle|phrases)"
    )
    in_phrases = False
    for lineno, line in enumerate(lines, start=1):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue
        if "phrases:" in stripped and "[" in stripped:
            in_phrases = True
        if in_phrases or meta_line_re.search(stripped):
            for lit in re.findall(r'"([^"\\]*(?:\\.[^"\\]*)*)"', stripped):
                check_text(f"{path.name}:{lineno}", lit, errors)
        if in_phrases and "]" in stripped:
            in_phrases = False
    return errors


def main() -> int:
    targets = [Path(a) for a in sys.argv[1:]]
    if not targets:
        repo = Path(__file__).resolve().parents[1]
        targets = [repo / "apps/ios-companion/Sources/Intents.swift"]

    all_errors: list[str] = []
    for t in targets:
        if t.is_dir():
            for ad in sorted(t.rglob("extract.actionsdata")):
                all_errors.extend(scan_actionsdata(ad))
        elif t.name == "extract.actionsdata":
            all_errors.extend(scan_actionsdata(t))
        elif t.suffix == ".swift":
            all_errors.extend(scan_intents_swift(t))
        else:
            print(f"Unknown target for ITMS-90626 check: {t}", file=sys.stderr)
            return 2

    if all_errors:
        for e in all_errors:
            print(f"[ITMS-90626 FAIL] {e}", file=sys.stderr)
        return 1

    print(f"[ITMS-90626 OK] {len(targets)} target(s) clean (0 forbidden Siri/AppIntents terms)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
