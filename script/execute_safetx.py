#!/usr/bin/env python3
"""Confirm (sign) and/or execute queued Safe transactions from the Safe Transaction Service API.

Fetches all unexecuted multisig transactions for a Safe with `nonce >= onchain_nonce`,
in ascending nonce order:
  - Default (confirm + execute when ready):
      * If confirmations < threshold - 1 (or `--sign-only`): signs `safeTxHash` and POSTs
        the confirmation to the Safe Transaction Service API.
      * If confirmations >= threshold - 1 (and signer is a Safe owner, or confirmations >= threshold):
        packs `threshold` signatures sorted by ascending owner address (using a zero-click
        `v=1` msg.sender pre-validated signature for the executor when needed) and sends
        `Safe.execTransaction(...)` on-chain via `cast send`.

Examples:
  # Preview queued transactions and confirmation counts:
  python3 script/execute_safetx.py --rpc-url https://mainnet.unichain.org --dry-run

  # Sign only (post confirmations without executing on-chain):
  python3 script/execute_safetx.py --rpc-url https://mainnet.base.org \
    --ledger --eth-sign --mnemonic-derivation-path "m/44'/60'/0'/0" --sign-only

  # Sign and execute all ready queued transactions sequentially using Ledger Legacy #0:
  python3 script/execute_safetx.py --rpc-url https://mainnet.base.org \
    --ledger --eth-sign --mnemonic-derivation-path "m/44'/60'/0'/0"
"""

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

DEFAULT_SAFE = "0x82BF455e9ebd6a541EF10b683dE1edCaf05cE7A1"
ZERO_ADDR = "0x0000000000000000000000000000000000000000"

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


def _sign_safe_tx_hash(safe_tx_hash, signer_flags, eth_sign=False):
    if eth_sign:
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


def _msg_sender_sig(sender):
    """Safe pre-validated signature for msg.sender: r=sender (32B), s=0 (32B), v=1 (1B)."""
    return "0x" + f"{int(sender, 16):064x}" + ("00" * 32) + "01"


def _pack_signatures(owner_to_sig, threshold):
    ordered = sorted(owner_to_sig.items(), key=lambda kv: int(kv[0], 16))[:threshold]
    return "0x" + "".join(sig.removeprefix("0x") for _, sig in ordered)


def _fetch_queued_txs(tx_service_url, safe, onchain_nonce, api_key):
    url = (
        f"{tx_service_url.rstrip('/')}/safes/{safe}/multisig-transactions/"
        f"?executed=false&nonce__gte={onchain_nonce}&ordering=nonce&limit=100"
    )
    status, resp = _api_request(url, api_key=api_key)
    if status != 200 or not isinstance(resp, dict):
        sys.exit(f"ERROR: failed to fetch queued txs from {url} (HTTP {status}): {resp}")

    # Group by nonce; if multiple txs exist at the same nonce (e.g. a replacement tx), prefer the newest submission
    by_nonce = {}
    for tx in resp.get("results", []):
        if tx.get("isExecuted"):
            continue
        n = int(tx["nonce"])
        if n < onchain_nonce:
            continue
        prev = by_nonce.get(n)
        if prev is None or tx.get("submissionDate", "") > prev.get("submissionDate", ""):
            by_nonce[n] = tx

    return [by_nonce[n] for n in sorted(by_nonce)]


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--safe", default=DEFAULT_SAFE, help=f"Safe address (default: {DEFAULT_SAFE})")
    parser.add_argument("--rpc-url", required=True, help="RPC URL for the target chain")
    parser.add_argument("--tx-service-url", default=None, help="Safe Transaction Service base URL override")
    parser.add_argument(
        "--api-key",
        default=os.environ.get("SAFE_API_KEY"),
        help="Safe API key (or set SAFE_API_KEY env var)",
    )
    parser.add_argument("--min-nonce", type=int, default=None, help="skip nonces below this value")
    parser.add_argument("--max-nonce", type=int, default=None, help="stop after this nonce")
    parser.add_argument("--gas-limit", type=int, default=None, help="explicit gas limit for cast send")
    parser.add_argument(
        "--optimistic",
        action="store_true",
        help="broadcast txs back-to-back with incrementing EOA nonces (--async) without waiting for each block; defaults --gas-limit to 16700000",
    )
    parser.add_argument("--sign-only", action="store_true", help="only post confirmations, do not execute on-chain")
    parser.add_argument("--dry-run", action="store_true", help="print queued txs and planned actions without signing/sending")

    signer_group = parser.add_argument_group("signer options (passed to cast wallet / cast send)")
    signer_group.add_argument("--ledger", action="store_true", help="sign/send with Ledger hardware wallet")
    signer_group.add_argument("--trezor", action="store_true", help="sign/send with Trezor hardware wallet")
    signer_group.add_argument("--account", default=None, help="Foundry keystore account name")
    signer_group.add_argument("--private-key", default=None, help="raw private key")
    signer_group.add_argument("--mnemonic-derivation-path", default=None, help="HD derivation path (e.g. m/44'/60'/0'/0)")
    signer_group.add_argument(
        "--eth-sign",
        action="store_true",
        help="use eth_sign (v+4) when posting off-chain confirmations (recommended for Ledger/Trezor)",
    )

    args = parser.parse_args()
    safe = _checksum(args.safe)
    chain_id = int(_cast("chain-id", "--rpc-url", args.rpc_url))

    tx_service_url = args.tx_service_url
    if tx_service_url is None and chain_id in CHAIN_TX_SERVICE_SLUGS:
        tx_service_url = f"https://api.safe.global/tx-service/{CHAIN_TX_SERVICE_SLUGS[chain_id]}/api/v1"
    if tx_service_url is None:
        sys.exit(f"ERROR: no built-in Safe TX Service URL for chainId {chain_id}; pass --tx-service-url")

    onchain_nonce = int(_cast("call", safe, "nonce()(uint256)", "--rpc-url", args.rpc_url).split()[0])
    threshold = int(_cast("call", safe, "getThreshold()(uint256)", "--rpc-url", args.rpc_url).split()[0])

    signer_flags = _signer_flags(args)
    sender = None
    is_owner = False
    if signer_flags:
        sender = _checksum(_cast("wallet", "address", *signer_flags))
        is_owner = _cast("call", safe, "isOwner(address)(bool)", sender, "--rpc-url", args.rpc_url).lower() == "true"
    elif not args.dry_run:
        sys.exit("ERROR: specify a signer (--ledger, --trezor, --account, or --private-key)")

    txs = _fetch_queued_txs(tx_service_url, safe, onchain_nonce, args.api_key)
    if args.min_nonce is not None:
        txs = [t for t in txs if int(t["nonce"]) >= args.min_nonce]
    if args.max_nonce is not None:
        txs = [t for t in txs if int(t["nonce"]) <= args.max_nonce]

    print(f"\033[96mChain ID:\033[0m       {chain_id}")
    print(f"\033[96mSafe:\033[0m           {safe} (nonce={onchain_nonce}, threshold={threshold})")
    print(f"\033[96mTX Service:\033[0m     {tx_service_url}")
    if sender:
        print(f"\033[96mSigner:\033[0m         {sender} (owner={is_owner})")
    print(f"\033[96mQueued txs:\033[0m     {len(txs)}")

    if not txs:
        print("Nothing queued.")
        return

    eoa_nonce = None
    expected_safe_nonce = onchain_nonce
    if args.optimistic and not args.dry_run and not args.sign_only and sender:
        eoa_nonce = int(_cast("nonce", sender, "--rpc-url", args.rpc_url).split()[0])
        print(f"\033[96mOptimistic mode:\033[0m EOA starting nonce={eoa_nonce}, gas_limit={args.gas_limit or 16_700_000}")

    for tx in txs:
        nonce = int(tx["nonce"])
        safe_tx_hash = tx["safeTxHash"]
        origin = tx.get("origin") or ""
        owner_to_sig = {
            c["owner"].lower(): c["signature"]
            for c in tx.get("confirmations", [])
            if c.get("signature")
        }
        already_signed = sender is not None and sender.lower() in owner_to_sig
        effective_count = len(owner_to_sig) + (1 if (is_owner and not already_signed and not args.sign_only) else 0)
        can_execute = (not args.sign_only) and effective_count >= threshold

        action = (
            "EXECUTE (with msg.sender v=1 sig)"
            if (can_execute and is_owner and not already_signed and len(owner_to_sig) < threshold)
            else ("EXECUTE" if can_execute else ("SKIP (already signed)" if already_signed else "SIGN & CONFIRM"))
        )
        print(
            f"\n  [nonce {nonce}] confs={len(owner_to_sig)}/{threshold}  "
            f"action=\033[93m{action}\033[0m  {origin}"
        )
        print(f"    hash={safe_tx_hash}  to={tx['to']}  op={tx['operation']}")

        if args.dry_run:
            continue

        if can_execute:
            if args.optimistic:
                if nonce != expected_safe_nonce:
                    sys.exit(
                        f"ERROR: Safe nonce gap: expected {expected_safe_nonce}, got {nonce}"
                    )
            else:
                # Wait briefly for load-balanced RPCs to reflect the previous mined tx
                live_nonce = int(_cast("call", safe, "nonce()(uint256)", "--rpc-url", args.rpc_url).split()[0])
                deadline = time.time() + 15
                while live_nonce < nonce and time.time() < deadline:
                    time.sleep(1.5)
                    live_nonce = int(_cast("call", safe, "nonce()(uint256)", "--rpc-url", args.rpc_url).split()[0])
                if nonce != live_nonce:
                    sys.exit(
                        f"ERROR: cannot execute nonce {nonce} while on-chain Safe nonce is {live_nonce} "
                        "(execute earlier nonces first)"
                    )

            exec_sigs = dict(owner_to_sig)
            if len(exec_sigs) < threshold and is_owner and sender.lower() not in exec_sigs:
                exec_sigs[sender.lower()] = _msg_sender_sig(sender)

            packed_sigs = _pack_signatures(exec_sigs, threshold)
            cmd = [
                "cast",
                "send",
                safe,
                "execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)(bool)",
                _checksum(tx["to"]),
                str(tx["value"]),
                tx.get("data") or "0x",
                str(tx["operation"]),
                str(tx["safeTxGas"]),
                str(tx["baseGas"]),
                str(tx["gasPrice"]),
                _checksum(tx.get("gasToken") or ZERO_ADDR),
                _checksum(tx.get("refundReceiver") or ZERO_ADDR),
                packed_sigs,
                "--rpc-url",
                args.rpc_url,
                *signer_flags,
            ]
            gas_limit = args.gas_limit if args.gas_limit is not None else (16_700_000 if args.optimistic else None)
            if gas_limit is not None:
                cmd.extend(["--gas-limit", str(gas_limit)])
            if args.optimistic:
                cmd.extend(["--nonce", str(eoa_nonce), "--async"])

            print("    Sending execTransaction (confirm on hardware wallet if prompted)...")
            res = subprocess.run(cmd, text=True)
            if res.returncode != 0:
                sys.exit(f"ERROR: execTransaction failed at nonce {nonce}")
            if args.optimistic:
                print(f"    \033[92mBROADCASTED Safe nonce {nonce} (EOA nonce {eoa_nonce})\033[0m")
                eoa_nonce += 1
                expected_safe_nonce += 1
            else:
                print(f"    \033[92mEXECUTED nonce {nonce}\033[0m")
        elif not already_signed:
            if not is_owner:
                sys.exit(f"ERROR: signer {sender} is not an owner of Safe {safe}")
            sig = _sign_safe_tx_hash(safe_tx_hash, signer_flags, eth_sign=args.eth_sign)
            url = f"{tx_service_url.rstrip('/')}/multisig-transactions/{safe_tx_hash}/confirmations/"
            status, resp = _api_request(url, method="POST", body={"signature": sig}, api_key=args.api_key)
            if status in (200, 201, 202):
                print(f"    \033[92mCONFIRMED (HTTP {status})\033[0m")
            else:
                sys.exit(f"ERROR: Safe API returned HTTP {status} confirming {safe_tx_hash}: {resp}")

    print("\n\033[95mDone.\033[0m")


if __name__ == "__main__":
    main()
