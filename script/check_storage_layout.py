#!/usr/bin/env python3
"""Append-only storage-layout guard against frozen deployed versions.

Each deployed upgradeable release has an immutable directory under `storage-layout/frozen/<version>/`
containing canonical JSON snapshots (`<ContractName>.json`). This script checks that every contract's
current layout (from `forge inspect <Contract> storage-layout --json`) is strictly append-only with
respect to every frozen version:
  1. Every frozen variable remains at the exact same (slot, offset, bytes, encoding, type, label).
  2. Any newly added variable starts strictly after the frozen layout's highest (slot, offset + bytes).

With `--check-immutable-base <git-ref>`, also fails if any existing file under `storage-layout/frozen/`
was modified, deleted, or renamed relative to `<git-ref>` (only adding new version directories is allowed).

Usage:
  python3 script/check_storage_layout.py
  python3 script/check_storage_layout.py --check-immutable-base origin/main
  python3 script/check_storage_layout.py --freeze v2.1 PanopticPoolV2 CollateralTrackerV2
"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

FROZEN_ROOT = Path("storage-layout/frozen")


def inspect_layout(contract: str) -> list[dict]:
    out = subprocess.run(
        ["forge", "inspect", contract, "storage-layout", "--json"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    raw = json.loads(out)
    types = raw.get("types", {})
    entries = []
    for item in raw.get("storage", []):
        tinfo = types[item["type"]]
        entries.append(
            {
                "label": item["label"],
                "slot": int(item["slot"]),
                "offset": int(item["offset"]),
                "bytes": int(tinfo["numberOfBytes"]),
                "encoding": tinfo["encoding"],
                "type": tinfo["label"],
            }
        )
    return entries


def check_append_only(version: str, contract: str, frozen: list[dict], current: list[dict]) -> list[str]:
    errors = []
    if len(current) < len(frozen):
        errors.append(
            f"[{version}] {contract}: storage variable count shrank ({len(current)} < {len(frozen)})"
        )
        return errors

    for i, f_entry in enumerate(frozen):
        c_entry = current[i]
        for field in ("label", "slot", "offset", "bytes", "encoding", "type"):
            if c_entry[field] != f_entry[field]:
                errors.append(
                    f"[{version}] {contract} entry #{i} ({f_entry['label']}): "
                    f"field '{field}' changed from {f_entry[field]!r} to {c_entry[field]!r}"
                )

    if frozen:
        max_slot = max(e["slot"] for e in frozen)
        max_end_offset = max(e["offset"] + e["bytes"] for e in frozen if e["slot"] == max_slot)
        for i in range(len(frozen), len(current)):
            c_entry = current[i]
            if (c_entry["slot"], c_entry["offset"]) < (max_slot, max_end_offset):
                errors.append(
                    f"[{version}] {contract} new variable '{c_entry['label']}' at "
                    f"(slot={c_entry['slot']}, offset={c_entry['offset']}) was inserted before "
                    f"frozen tail (slot={max_slot}, offset={max_end_offset})"
                )
    return errors


def check_immutable_frozen(base_ref: str) -> list[str]:
    res = subprocess.run(
        ["git", "diff", "--name-status", f"{base_ref}...HEAD", "--", str(FROZEN_ROOT)],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        return [f"git diff against {base_ref} failed: {res.stderr.strip()}"]
    errors = []
    for line in res.stdout.splitlines():
        if not line.strip():
            continue
        status, *paths = line.split("\t")
        if status != "A":
            errors.append(
                f"Frozen storage layout file was modified/deleted/renamed ({status}): {' -> '.join(paths)}. "
                "Existing frozen layouts are immutable; add a new version directory instead."
            )
    return errors


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument(
        "--check-immutable-base",
        metavar="GIT_REF",
        help="fail if any existing file under storage-layout/frozen/ was modified, renamed, or deleted vs GIT_REF",
    )
    ap.add_argument(
        "--freeze",
        metavar="VERSION",
        help="create a new frozen version directory (fails if it already exists)",
    )
    ap.add_argument("contracts", nargs="*", help="contract names (used with --freeze)")
    args = ap.parse_args()

    if args.freeze:
        if not args.contracts:
            sys.exit("ERROR: --freeze requires at least one contract name")
        vdir = FROZEN_ROOT / args.freeze
        if vdir.exists():
            sys.exit(f"ERROR: frozen version directory {vdir} already exists and is immutable")
        vdir.mkdir(parents=True)
        for contract in args.contracts:
            layout = inspect_layout(contract)
            out_path = vdir / f"{contract}.json"
            out_path.write_text(
                json.dumps({"version": args.freeze, "contract": contract, "storage": layout}, indent=2) + "\n"
            )
            print(f"Frozen {contract} ({len(layout)} slots) -> {out_path}")
        return

    all_errors = []
    if args.check_immutable_base:
        all_errors.extend(check_immutable_frozen(args.check_immutable_base))

    if not FROZEN_ROOT.exists():
        sys.exit(f"ERROR: {FROZEN_ROOT} does not exist")

    version_dirs = sorted(p for p in FROZEN_ROOT.iterdir() if p.is_dir())
    if not version_dirs:
        sys.exit(f"ERROR: no frozen version directories found under {FROZEN_ROOT}")

    cache: dict[str, list[dict]] = {}
    checked = 0
    for vdir in version_dirs:
        for snap_path in sorted(vdir.glob("*.json")):
            snap = json.loads(snap_path.read_text())
            contract = snap["contract"]
            if contract not in cache:
                cache[contract] = inspect_layout(contract)
            errs = check_append_only(snap["version"], contract, snap["storage"], cache[contract])
            all_errors.extend(errs)
            checked += 1
            if not errs:
                print(f"OK: {contract} is append-only compatible with frozen {snap['version']} ({len(snap['storage'])} -> {len(cache[contract])} vars)")

    if all_errors:
        print("\nSTORAGE LAYOUT GUARD FAILED:", file=sys.stderr)
        for e in all_errors:
            print(f"  - {e}", file=sys.stderr)
        sys.exit(1)

    print(f"\nAll {checked} frozen storage-layout check(s) passed.")


if __name__ == "__main__":
    main()
