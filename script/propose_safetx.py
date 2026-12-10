#!/usr/bin/env python3
"""Propose Safe Transaction Builder batch JSONs directly to the Safe Transaction Service API.

Reads one or more batch JSON files (or a chain directory like `safe-txns/base`), packs each
multi-transaction batch into `MultiSendCallOnly.multiSend(bytes)`, computes `safeTxHash`
on-chain via `safe.getTransactionHash(...)`, signs with `cast wallet sign` (Ledger, Trezor,
Foundry keystore `--account`, or `--private-key`), and POSTs to the Safe Transaction Service
with auto-incrementing sequential nonces.

When given a chain directory (e.g. `safe-txns/base` or `safe-txns/mainnet`), batches are
automatically ordered in dependency order:
  - Mainnet / Robinhood: beacon-v3/batch_*.json -> beacon-v4/batch_*.json
  - New chains:          v4/batch_*.json -> v3/batch_*.json
Pass `--include-timelock` to prepend `timelock/batch_*.json`, or pass explicit JSON files.

Examples:
  # Preview batches, nonces, and hashes without signing or posting:
  python3 script/propose_safetx.py safe-txns/unichain --rpc-url https://mainnet.unichain.org --dry-run

  # Propose all v4 + v3 batches on Base using a Foundry keystore account:
  SAFE_API_KEY=... python3 script/propose_safetx.py safe-txns/base --rpc-url $BASE_RPC --account my-signer

  # Propose using Ledger (uses eth_sign + v+4 so Ledger can sign without raw hash signing):
  SAFE_API_KEY=... python3 script/propose_safetx.py safe-txns/mainnet --rpc-url $ETH_RPC --ledger --eth-sign

  # Custom Safe Transaction Service URL (e.g. Robinhood Chain):
  python3 script/propose_safetx.py safe-txns/robinhood --rpc-url $RH_RPC --tx-service-url https://... --account my-signer
"""

import argparse
import glob
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_SAFE = "0x82BF455e9ebd6a541EF10b683dE1edCaf05cE7A1"
ZERO_ADDR = "0x0000000000000000000000000000000000000000"
MULTISEND_CANDIDATES = [
    "0x40A2aCCbd92BCA938b02010E17A5b8929b49130D",  # Safe v1.3.0 MultiSendCallOnly
    "0x9641d764fc13c8B624c04430C7356C1C7C8102e2",  # Safe v1.4.1 MultiSendCallOnly
]

# Official Safe Transaction Service Gateway slugs (https://api.safe.global/tx-service/<slug>/api/v1)
CHAIN_TX_SERVICE_SLUGS = {
    1: "eth",
    56: "bnb",
    130: "unichain",
    4663: "robinhood",
    8453: "base",
    42161: "arb1",
    57073: "ink",
}


def _cast(*args):
    return subprocess.run(["cast", *args], check=True, capture_output=True, text=True).stdout.strip()


def _checksum(addr):
    return _cast("to-check-sum-address", addr)


def _natural_key(path):
    return [int(t) if t.isdigit() else t for t in re.split(r"(\d+)", str(path))]


def _discover_batches(inputs, include_timelock=False):
    files = []
    for raw in inputs:
        p = Path(raw)
        if p.is_file():
            files.append(p)
        elif p.is_dir():
            # Chain directory: enforce exact dependency order
            subdirs = []
            if include_timelock and (p / "timelock").is_dir():
                subdirs.append(p / "timelock")
            if (p / "beacon-v3").is_dir() or (p / "beacon-v4").is_dir():
                if (p / "beacon-v3").is_dir():
                    subdirs.append(p / "beacon-v3")
                if (p / "beacon-v4").is_dir():
                    subdirs.append(p / "beacon-v4")
            elif (p / "v4").is_dir() or (p / "v3").is_dir():
                if (p / "v4").is_dir():
                    subdirs.append(p / "v4")
                if (p / "v3").is_dir():
                    subdirs.append(p / "v3")
            else:
                subdirs.append(p)

            for sd in subdirs:
                found = sorted(sd.glob("*.json"), key=_natural_key)
                files.extend(found)
        else:
            matches = sorted((Path(m) for m in glob.glob(raw)), key=_natural_key)
            if not matches:
                sys.exit(f"ERROR: path not found: {raw}")
            files.extend(matches)

    if not files:
        sys.exit("ERROR: no batch JSON files found")
    return files


def _encode_subtx(tx):
    if tx.get("data") is not None:
        return tx["data"]
    method = tx["contractMethod"]
    types = ",".join(inp["type"] for inp in method["inputs"])
    sig = f"{method['name']}({types})"
    values = [str(tx["contractInputsValues"][inp["name"]]) for inp in method["inputs"]]
    return _cast("calldata", sig, *values)


def _pack_batch(batch, multisend_addr):
    txs = batch["transactions"]
    if len(txs) == 1:
        tx = txs[0]
        return _checksum(tx["to"]), int(tx.get("value", "0")), _encode_subtx(tx), 0

    packed = bytearray()
    for tx in txs:
        cd_hex = _encode_subtx(tx).removeprefix("0x")
        cd = bytes.fromhex(cd_hex)
        to_bytes = bytes.fromhex(_checksum(tx["to"])[2:])
        val = int(tx.get("value", "0"))
        packed += b"\x00" + to_bytes + val.to_bytes(32, "big") + len(cd).to_bytes(32, "big") + cd

    data = _cast("calldata", "multiSend(bytes)", "0x" + packed.hex())
    return _checksum(multisend_addr), 0, data, 1


def _resolve_multisend(rpc_url, override):
    if override:
        return _checksum(override)
    for addr in MULTISEND_CANDIDATES:
        code = _cast("code", addr, "--rpc-url", rpc_url)
        if code not in ("0x", ""):
            return _checksum(addr)
    sys.exit("ERROR: no canonical MultiSendCallOnly deployed on this chain; pass --multisend")


def _api_request(url, method="GET", body=None, api_key=None):
    headers = {"Accept": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        err_body = e.read().decode("utf-8", errors="replace")
        return e.code, err_body


def _resolve_next_nonce(safe, rpc_url, tx_service_url, api_key):
    onchain_nonce = int(_cast("call", safe, "nonce()(uint256)", "--rpc-url", rpc_url).split()[0])
    next_nonce = onchain_nonce

    if tx_service_url:
        url = f"{tx_service_url.rstrip('/')}/safes/{safe}/multisig-transactions/?limit=1"
        status, resp = _api_request(url, api_key=api_key)
        if status == 200 and isinstance(resp, dict) and resp.get("results"):
            latest_queued = int(resp["results"][0]["nonce"])
            if latest_queued >= onchain_nonce:
                next_nonce = latest_queued + 1
                print(
                    f"\033[93mNote: found queued tx at nonce {latest_queued} on Safe API "
                    f"(on-chain nonce={onchain_nonce}); starting at nonce {next_nonce}\033[0m"
                )
        elif status != 200:
            print(
                f"\033[93mWarning: could not query Safe API for pending nonce (HTTP {status}); "
                f"using on-chain nonce {onchain_nonce} (override with --nonce if timelock tx is pending)\033[0m"
            )
    return next_nonce


def _signer_flags(args):
    flags = []
    if args.ledger:
        flags.append("--ledger")
    if args.trezor:
        flags.append("--trezor")
    if args.account:
        flags.extend(["--account", args.account])
    if args.private_key:
        flags.extend(["--private-key", args.private_key])
    if args.mnemonic_derivation_path:
        flags.extend(["--mnemonic-derivation-path", args.mnemonic_derivation_path])
    return flags


def _signer_address(signer_flags):
    return _checksum(_cast("wallet", "address", *signer_flags))


def _sign_safe_tx_hash(safe_tx_hash, signer_flags, eth_sign=False):
    if eth_sign:
        # eth_sign prefixes "\x19Ethereum Signed Message:\n32" -> Safe expects v += 4 (27->31, 28->32)
        sig = _cast("wallet", "sign", *signer_flags, safe_tx_hash)
        sig_bytes = bytearray.fromhex(sig.removeprefix("0x"))
        if sig_bytes[64] in (0, 1):
            sig_bytes[64] += 27
        sig_bytes[64] += 4
        return "0x" + sig_bytes.hex()
    sig = _cast("wallet", "sign", "--no-hash", *signer_flags, safe_tx_hash)
    sig_bytes = bytearray.fromhex(sig.removeprefix("0x"))
    if sig_bytes[64] in (0, 1):
        sig_bytes[64] += 27
    return "0x" + sig_bytes.hex()


def _simulate_batch(safe, to, data, rpc_url):
    res = subprocess.run(
        [
            "cast",
            "call",
            safe,
            "simulateAndRevert(address,bytes)",
            to,
            data,
            "--rpc-url",
            rpc_url,
        ],
        capture_output=True,
        text=True,
    )
    combined = res.stdout + "\n" + res.stderr
    # Safe.simulateAndRevert always reverts with abi.encode(bool success, bytes returnData)
    m = re.search(r"0x([0-9a-fA-F]{128,})", combined)
    if not m:
        return False, combined.strip()
    success_word = int(m.group(1)[:64], 16)
    return success_word == 1, ("OK" if success_word == 1 else f"reverted: 0x{m.group(1)[:128]}")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "paths",
        nargs="+",
        help="batch JSON file(s) or chain directory (e.g. safe-txns/base)",
    )
    parser.add_argument("--safe", default=DEFAULT_SAFE, help=f"Safe address (default: {DEFAULT_SAFE})")
    parser.add_argument("--rpc-url", required=True, help="RPC URL for the target chain")
    parser.add_argument(
        "--tx-service-url",
        default=None,
        help="Safe Transaction Service base URL (defaults to api.safe.global for known chains)",
    )
    parser.add_argument(
        "--api-key",
        default=os.environ.get("SAFE_API_KEY"),
        help="Safe API key (or set SAFE_API_KEY env var; required for api.safe.global)",
    )
    parser.add_argument("--nonce", type=int, default=None, help="starting Safe nonce (auto-detected by default)")
    parser.add_argument("--multisend", default=None, help="MultiSendCallOnly address override")
    parser.add_argument("--include-timelock", action="store_true", help="include timelock/ when given a chain directory")
    parser.add_argument("--simulate", action="store_true", help="simulate each batch via Safe.simulateAndRevert first")
    parser.add_argument("--dry-run", action="store_true", help="prepare and print batches without signing or posting")

    # Signer options passed through to `cast wallet`
    signer_group = parser.add_argument_group("signer options (passed to cast wallet)")
    signer_group.add_argument("--ledger", action="store_true", help="sign with Ledger hardware wallet")
    signer_group.add_argument("--trezor", action="store_true", help="sign with Trezor hardware wallet")
    signer_group.add_argument("--account", default=None, help="Foundry keystore account name")
    signer_group.add_argument("--private-key", default=None, help="raw private key (prefer --account or --ledger)")
    signer_group.add_argument("--mnemonic-derivation-path", default=None, help="HD derivation path for hardware wallet")
    signer_group.add_argument(
        "--eth-sign",
        action="store_true",
        help="use eth_sign (v+4) instead of raw --no-hash EIP-712 digest (recommended for Ledger/Trezor)",
    )

    args = parser.parse_args()
    safe = _checksum(args.safe)
    chain_id = int(_cast("chain-id", "--rpc-url", args.rpc_url))

    tx_service_url = args.tx_service_url
    if tx_service_url is None and chain_id in CHAIN_TX_SERVICE_SLUGS:
        tx_service_url = f"https://api.safe.global/tx-service/{CHAIN_TX_SERVICE_SLUGS[chain_id]}/api/v1"
    if tx_service_url is None and not args.dry_run:
        sys.exit(f"ERROR: no built-in Safe TX Service URL for chainId {chain_id}; pass --tx-service-url")

    files = _discover_batches(args.paths, include_timelock=args.include_timelock)
    multisend = _resolve_multisend(args.rpc_url, args.multisend)

    signer_flags = _signer_flags(args)
    sender = None
    if not args.dry_run:
        if not signer_flags:
            sys.exit("ERROR: specify a signer (--ledger, --trezor, --account, or --private-key)")
        sender = _signer_address(signer_flags)
        is_owner = _cast("call", safe, "isOwner(address)(bool)", sender, "--rpc-url", args.rpc_url)
        if is_owner.lower() != "true":
            sys.exit(f"ERROR: signer {sender} is not an owner of Safe {safe} on chain {chain_id}")

    nonce = (
        args.nonce
        if args.nonce is not None
        else _resolve_next_nonce(safe, args.rpc_url, tx_service_url, args.api_key)
    )

    print(f"\033[96mChain ID:\033[0m        {chain_id}")
    print(f"\033[96mSafe:\033[0m            {safe}")
    print(f"\033[96mMultiSend:\033[0m       {multisend}")
    print(f"\033[96mTX Service:\033[0m      {tx_service_url or '(none)'}")
    print(f"\033[96mStarting Nonce:\033[0m  {nonce}")
    if sender:
        print(f"\033[96mSigner:\033[0m          {sender} ({'eth_sign' if args.eth_sign else 'eip712'})")
    print(f"\033[96mBatches ({len(files)}):\033[0m")

    for path in files:
        batch = json.loads(path.read_text())
        batch_chain = int(batch.get("chainId", chain_id))
        if batch_chain != chain_id:
            sys.exit(f"ERROR: {path} is for chainId {batch_chain}, but --rpc-url is chainId {chain_id}")

        to, value, data, operation = _pack_batch(batch, multisend)
        safe_tx_hash = _cast(
            "call",
            safe,
            "getTransactionHash(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,uint256)(bytes32)",
            to,
            str(value),
            data,
            str(operation),
            "0",
            "0",
            "0",
            ZERO_ADDR,
            ZERO_ADDR,
            str(nonce),
            "--rpc-url",
            args.rpc_url,
        )

        name = batch.get("meta", {}).get("name", path.name)
        print(f"\n  [nonce {nonce}] \033[92m{path}\033[0m — {name}")
        print(f"    txs={len(batch['transactions'])}  op={operation}  to={to}  hash={safe_tx_hash}")

        if args.simulate:
            ok, msg = _simulate_batch(safe, to, data, args.rpc_url)
            print(f"    simulate: {'\033[92mPASS\033[0m' if ok else '\033[91mFAIL\033[0m'} ({msg})")
            if not ok:
                sys.exit("ERROR: simulation failed; aborting")

        if not args.dry_run:
            sig = _sign_safe_tx_hash(safe_tx_hash, signer_flags, eth_sign=args.eth_sign)
            payload = {
                "to": to,
                "value": str(value),
                "data": data,
                "operation": operation,
                "safeTxGas": "0",
                "baseGas": "0",
                "gasPrice": "0",
                "gasToken": ZERO_ADDR,
                "refundReceiver": ZERO_ADDR,
                "nonce": nonce,
                "contractTransactionHash": safe_tx_hash,
                "sender": sender,
                "signature": sig,
                "origin": f"panoptic-v2-core:{path}",
            }
            url = f"{tx_service_url.rstrip('/')}/safes/{safe}/multisig-transactions/"
            status, resp = _api_request(url, method="POST", body=payload, api_key=args.api_key)
            if status in (200, 201, 202):
                print(f"    \033[92mPROPOSED (HTTP {status})\033[0m")
            else:
                sys.exit(f"ERROR: Safe API returned HTTP {status} for {path}: {resp}")

        nonce += 1

    print(f"\n\033[95mDone ({len(files)} batch(es){' — dry run' if args.dry_run else ' proposed'}).\033[0m")


if __name__ == "__main__":
    main()
