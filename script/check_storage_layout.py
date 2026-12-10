#!/usr/bin/env python3
"""Append-only storage-layout guard against frozen deployed versions.

Each deployed upgradeable release has an immutable directory under `storage-layout/frozen/<version>/`
containing canonical JSON snapshots (`<ContractName>.json`). This script checks that every contract's
current layout (from `forge inspect <Contract> storage-layout --json`) is strictly append-only with
respect to every frozen version:
  1. Every frozen variable remains at the exact same (slot, offset, bytes, encoding, type, label)
     and its full recursive type graph (`key`, `value`, `base`, `members`) is preserved.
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
import re
import subprocess
import sys
from pathlib import Path

FROZEN_ROOT = Path("storage-layout/frozen")
AST_ID_SUFFIX_RE = re.compile(r"(\([A-Za-z_$][A-Za-z0-9_$.]*\))\d+")


def _normalize_type_key(type_key: str) -> str:
    """Strip volatile solc AST numeric IDs from type keys while preserving full structure."""
    return AST_ID_SUFFIX_RE.sub(r"\1", type_key)


def _normalize_types(raw_types: dict, referenced: set[str]) -> dict:
    """Normalize referenced solc type records (including key, value, base, and struct members)."""
    visited: set[str] = set()
    queue = list(referenced)
    out: dict[str, dict] = {}

    while queue:
        tk = queue.pop()
        if tk in visited or tk not in raw_types:
            continue
        visited.add(tk)
        info = raw_types[tk]
        rec: dict = {
            "encoding": info["encoding"],
            "label": info["label"],
            "numberOfBytes": int(info["numberOfBytes"]),
        }
        for ref_field in ("key", "value", "base"):
            if ref_field in info:
                rec[ref_field] = _normalize_type_key(info[ref_field])
                queue.append(info[ref_field])
        if "members" in info:
            members = []
            for m in info["members"]:
                queue.append(m["type"])
                members.append(
                    {
                        "label": m["label"],
                        "slot": int(m["slot"]),
                        "offset": int(m["offset"]),
                        "type": _normalize_type_key(m["type"]),
                    }
                )
            rec["members"] = members
        out[_normalize_type_key(tk)] = rec

    return dict(sorted(out.items()))


def inspect_layout(contract: str) -> tuple[list[dict], dict]:
    out = subprocess.run(
        ["forge", "inspect", contract, "storage-layout", "--json"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    raw = json.loads(out)
    raw_types = raw.get("types", {})
    entries = []
    referenced: set[str] = set()
    for item in raw.get("storage", []):
        tk = item["type"]
        referenced.add(tk)
        tinfo = raw_types[tk]
        entries.append(
            {
                "label": item["label"],
                "slot": int(item["slot"]),
                "offset": int(item["offset"]),
                "bytes": int(tinfo["numberOfBytes"]),
                "encoding": tinfo["encoding"],
                "type": tinfo["label"],
                "typeKey": _normalize_type_key(tk),
            }
        )
    norm_types = _normalize_types(raw_types, referenced)
    return entries, norm_types


def _compare_type_graph(
    version: str,
    contract: str,
    var_label: str,
    frozen_types: dict,
    current_types: dict,
    type_key: str,
    seen: set[str],
) -> list[str]:
    if type_key in seen:
        return []
    seen.add(type_key)
    errors = []
    f_rec = frozen_types.get(type_key)
    c_rec = current_types.get(type_key)
    if f_rec is None:
        return []
    if c_rec is None:
        return [f"[{version}] {contract} ({var_label}): referenced type '{type_key}' missing in current layout"]

    for field in ("encoding", "label", "numberOfBytes", "key", "value", "base"):
        if f_rec.get(field) != c_rec.get(field):
            errors.append(
                f"[{version}] {contract} ({var_label}) type '{type_key}': "
                f"field '{field}' changed from {f_rec.get(field)!r} to {c_rec.get(field)!r}"
            )

    if "members" in f_rec or "members" in c_rec:
        f_members = f_rec.get("members", [])
        c_members = c_rec.get("members", [])
        if f_members != c_members:
            errors.append(
                f"[{version}] {contract} ({var_label}) struct '{type_key}': "
                f"members changed from {f_members!r} to {c_members!r}"
            )
        for m in f_members:
            errors.extend(
                _compare_type_graph(version, contract, var_label, frozen_types, current_types, m["type"], seen)
            )

    for ref_field in ("key", "value", "base"):
        if ref_field in f_rec:
            errors.extend(
                _compare_type_graph(
                    version, contract, var_label, frozen_types, current_types, f_rec[ref_field], seen
                )
            )
    return errors


def check_append_only(
    version: str,
    contract: str,
    frozen: list[dict],
    frozen_types: dict,
    current: list[dict],
    current_types: dict,
) -> list[str]:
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
        if "typeKey" in f_entry:
            if c_entry.get("typeKey") != f_entry["typeKey"]:
                errors.append(
                    f"[{version}] {contract} entry #{i} ({f_entry['label']}): "
                    f"typeKey changed from {f_entry['typeKey']!r} to {c_entry.get('typeKey')!r}"
                )
            elif frozen_types:
                errors.extend(
                    _compare_type_graph(
                        version,
                        contract,
                        f_entry["label"],
                        frozen_types,
                        current_types,
                        f_entry["typeKey"],
                        set(),
                    )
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
            layout, types = inspect_layout(contract)
            out_path = vdir / f"{contract}.json"
            out_path.write_text(
                json.dumps(
                    {"version": args.freeze, "contract": contract, "storage": layout, "types": types},
                    indent=2,
                )
                + "\n"
            )
            print(f"Frozen {contract} ({len(layout)} vars, {len(types)} types) -> {out_path}")
        return

    all_errors = []
    if args.check_immutable_base:
        all_errors.extend(check_immutable_frozen(args.check_immutable_base))

    if not FROZEN_ROOT.exists():
        sys.exit(f"ERROR: {FROZEN_ROOT} does not exist")

    version_dirs = sorted(p for p in FROZEN_ROOT.iterdir() if p.is_dir())
    if not version_dirs:
        sys.exit(f"ERROR: no frozen version directories found under {FROZEN_ROOT}")

    cache: dict[str, tuple[list[dict], dict]] = {}
    checked = 0
    for vdir in version_dirs:
        for snap_path in sorted(vdir.glob("*.json")):
            snap = json.loads(snap_path.read_text())
            contract = snap["contract"]
            if contract not in cache:
                cache[contract] = inspect_layout(contract)
            cur_layout, cur_types = cache[contract]
            errs = check_append_only(
                snap["version"],
                contract,
                snap["storage"],
                snap.get("types", {}),
                cur_layout,
                cur_types,
            )
            all_errors.extend(errs)
            checked += 1
            if not errs:
                print(
                    f"OK: {contract} is append-only compatible with frozen {snap['version']} "
                    f"({len(snap['storage'])} -> {len(cur_layout)} vars, {len(snap.get('types', {}))} frozen types verified)"
                )

    if all_errors:
        print("\nSTORAGE LAYOUT GUARD FAILED:", file=sys.stderr)
        for e in all_errors:
            print(f"  - {e}", file=sys.stderr)
        sys.exit(1)

    print(f"\nAll {checked} frozen storage-layout check(s) passed.")


if __name__ == "__main__":
    main()
