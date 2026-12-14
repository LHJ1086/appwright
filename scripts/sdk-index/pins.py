#!/usr/bin/env python3
"""Read and update the SDK pins in SDKCatalog.swift, the one place the pinned version lives.

usage: pins.py read [<name> [<field>]] [--file F]    JSON of all pins; one pin; or one field
               (name: iphoneos|testing; field: sdkVersion|indexSHA256|resourceName; exit 1 if absent)
       pins.py resources [--file F]                  the resourceName of every pin that exists, one per line
       pins.py update <name> --sdk-version V --sha256 H --resource-name R [--file F]

A pin is a `static let <name> = Pin(sdkName:…, sdkVersion:…, indexSHA256:…, resourceName:…)` literal.
`update` rewrites only the sdkVersion, indexSHA256 and resourceName literals of one pin. Both
commands fail, leaving the file untouched, on any `= Pin(` they can't parse in exactly that shape.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

DEFAULT_FILE = Path(__file__).resolve().parents[2] / "host/EditRunKit/Sources/EditRunKit/SDK/Index/SDKCatalog.swift"
NAMES = ("iphoneos", "testing")
FIELDS = {"sdkVersion": "sdk_version", "indexSHA256": "index_sha256", "resourceName": "resource_name"}
PIN_START_RE = re.compile(r"static let (\w+) = Pin\(")
PIN_RE = re.compile(
    r'(?P<head>static let (?P<var>\w+) = Pin\(\s*sdkName: "(?P<sdk_name>[A-Za-z0-9._-]+)",\s*'
    r'sdkVersion: ")(?P<sdk_version>[0-9.]+)'
    r'(?P<mid1>",\s*indexSHA256: ")(?P<index_sha256>[0-9a-f]{64})'
    r'(?P<mid2>",\s*resourceName: ")(?P<resource_name>[A-Za-z0-9._-]+)'
    r'(?P<tail>"\s*\))')
VERSION_RE = re.compile(r"[0-9]+(?:\.[0-9]+)*")
SHA_RE = re.compile(r"[0-9a-f]{64}")
RESOURCE_RE = re.compile(r"[A-Za-z0-9._-]+")


class PinError(Exception):
    pass


@dataclass(frozen=True)
class Pin:
    sdk_name: str
    sdk_version: str
    index_sha256: str
    resource_name: str


def _matches(text: str) -> dict[str, re.Match]:
    """Every pin literal by variable name; fails if any `= Pin(` isn't in the recognised shape."""
    starts = [m.start() for m in PIN_START_RE.finditer(text)]
    found = {m.group("var"): m for m in PIN_RE.finditer(text)}
    if len(found) != len(starts) or len({m.start() for m in found.values()}) != len(starts):
        raise PinError("a Pin(...) literal is not in the shape pins.py recognises "
                       "(sdkName, sdkVersion, indexSHA256, resourceName; plain string literals)")
    return found


def read_pins(path: Path = DEFAULT_FILE) -> dict[str, Optional[Pin]]:
    return read_pins_text(Path(path).read_text())


def read_pins_text(text: str) -> dict[str, Optional[Pin]]:
    found = _matches(text)
    return {name: (Pin(m.group("sdk_name"), m.group("sdk_version"), m.group("index_sha256"),
                       m.group("resource_name")) if (m := found.get(name)) else None)
            for name in NAMES}


def update_pin(path: Path, name: str, sdk_version: str, index_sha256: str, resource_name: str) -> None:
    for label, value, rx in (("sdk version", sdk_version, VERSION_RE), ("sha256", index_sha256, SHA_RE),
                             ("resource name", resource_name, RESOURCE_RE)):
        if not rx.fullmatch(value):
            raise PinError(f"bad {label}")
    path = Path(path)
    text = path.read_text()
    m = _matches(text).get(name)
    if m is None:
        raise PinError(f"no pin named {name} in {path.name}")
    new = (text[:m.start("sdk_version")] + sdk_version + m.group("mid1") + index_sha256 + m.group("mid2")
           + resource_name + text[m.start("tail"):])
    path.write_text(new)


def _json_pin(pin: Optional[Pin]):
    return None if pin is None else {"sdkName": pin.sdk_name, "sdkVersion": pin.sdk_version,
                                     "indexSHA256": pin.index_sha256, "resourceName": pin.resource_name}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    rd = sub.add_parser("read")
    rd.add_argument("name", nargs="?", choices=NAMES)
    rd.add_argument("field", nargs="?", choices=tuple(FIELDS))
    sub.add_parser("resources")
    up = sub.add_parser("update")
    up.add_argument("name", choices=NAMES)
    up.add_argument("--sdk-version", required=True)
    up.add_argument("--sha256", required=True)
    up.add_argument("--resource-name", required=True)
    for p in (rd, up, sub.choices["resources"]):
        p.add_argument("--file", type=Path, default=DEFAULT_FILE)
    args = ap.parse_args(argv)
    try:
        if args.cmd == "update":
            update_pin(args.file, args.name, args.sdk_version, args.sha256, args.resource_name)
            return 0
        pins = read_pins(args.file)
        if args.cmd == "resources":
            if pins["iphoneos"] is None:
                raise PinError("no iphoneos pin")
            print("\n".join(p.resource_name for p in pins.values() if p))
        elif args.name is None:
            print(json.dumps({k: _json_pin(v) for k, v in pins.items()}, indent=1))
        elif pins[args.name] is None:
            raise PinError(f"no pin named {args.name}")
        elif args.field is None:
            print(json.dumps(_json_pin(pins[args.name]), indent=1))
        else:
            print(getattr(pins[args.name], FIELDS[args.field]))
    except PinError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
