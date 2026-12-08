"""Generate Safe Transaction Builder JSON for upgrading RiskEngine proxies or PanopticBeacons.

Reads a build config with an `upgrades` list and the deployment-info produced by
`build_release.py` for that config, then writes Safe batches that:

  1. deploy the new implementation through the CREATE3 deployer (mint + deploy),
  2. call `accrueInterest()` on both collateral trackers of every pool listed under the target
     (`upgrades[].pools`), so the interval since each tracker's last interaction is priced by the
     implementation/engine that was live during it rather than by the new one, and
  3. for RiskEngine proxies (`upgrades[].proxy`): call `ProxyAdmin.upgradeAndCall(proxy, newImplementation, "")`;
     for PanopticBeacons (`upgrades[].beacon`): call `PanopticBeacon.upgradeToWithCodehash(newImplementation, codehash)`.

Without `--timelock` two files are written, one Safe transaction each, because two different Safes
have to send them:

  - deploy.json    step 1, sent by the deploying Safe (the address embedded in the CREATE3 salt; the
                   deployer rejects a mint from anyone else)
  - upgrade.json   steps 2 and 3, atomic, sent by the Safe that owns the ProxyAdmin / Beacon

With `--timelock ADDR --delay SECONDS` the ProxyAdmin / Beacon owner is assumed to be an
OpenZeppelin `TimelockController` (`PanopticTimelock`). Three files are written:

  - deploy.json    Safe deploys the implementation (MUST run before schedule.json for PanopticBeacon)
  - schedule.json  Safe calls TimelockController.scheduleBatch(...) with the accrue + upgrade calls
  - execute.json   Safe calls TimelockController.executeBatch(...) after the delay

The accrue calls ride inside the timelock batch so they execute in the same transaction as the
upgrade, immediately before it. `accrueInterest()` is permissionless and idempotent within a
block, so scheduling it ahead of time is harmless.

`upgrades[].pools` needs `--rpc-url`: the trackers are read from each pool, and each pool is
checked to be bound to the proxy or beacon it is listed under. It is a list of pools, or a map from
chain id to that chain's pools (`{"1": [...], "4663": [...]}`) when the same implementation goes to
several chains; `--chain-id` selects the entry.

For `PanopticBeacon` upgrades, `PanopticTimelock` requires the new implementation to already be
deployed on-chain with matching `codehash` at `scheduleBatch` time (no blind upgrades). `codehash`
is read on-chain via `--rpc-url` (or taken from `upgrades[].codehash` and cross-checked on-chain).

Usage:
  python3 gen_upgrade_safetx.py generate build-config-RiskEngine-upgrade.json deployment-info-RiskEngine-upgrade.json safe-txns-upgrade
  python3 gen_upgrade_safetx.py generate build-config-beacon-upgrade.json deployment-info-beacon-upgrade.json safe-txns-beacon --timelock 0x00000000000070C2f16d658cad7EB7Ce1CD69A6C --delay 604800 --rpc-url $RPC
  python3 gen_upgrade_safetx.py check build-config-RiskEngine-upgrade.json --rpc-url $RPC
"""

import argparse
import json
import os
import subprocess
import sys

DEPLOYER = "0x000000000000b361194cfe6312EE3210d53C15AA"
IMPL_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
ADMIN_SLOT = "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103"
BEACON_SLOT = "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50"

MINT_METHOD = {
    "inputs": [
        {"internalType": "address", "name": "to", "type": "address"},
        {"internalType": "uint256", "name": "id", "type": "uint256"},
        {"internalType": "uint8", "name": "nonce", "type": "uint8"},
    ],
    "name": "mint",
    "payable": False,
}

DEPLOY_METHOD = {
    "inputs": [
        {"internalType": "uint256", "name": "id", "type": "uint256"},
        {"internalType": "bytes", "name": "initcode", "type": "bytes"},
    ],
    "name": "deploy",
    "payable": True,
}

ACCRUE_METHOD = {"inputs": [], "name": "accrueInterest", "payable": False}
ACCRUE_CALLDATA = "0xa6afed95"  # accrueInterest()

UPGRADE_METHOD = {
    "inputs": [
        {"internalType": "address", "name": "proxy", "type": "address"},
        {"internalType": "address", "name": "implementation", "type": "address"},
        {"internalType": "bytes", "name": "data", "type": "bytes"},
    ],
    "name": "upgradeAndCall",
    "payable": True,
}

BEACON_UPGRADE_METHOD = {
    "inputs": [
        {"internalType": "address", "name": "newImplementation", "type": "address"},
        {"internalType": "bytes32", "name": "expectedCodehash", "type": "bytes32"},
    ],
    "name": "upgradeToWithCodehash",
    "payable": False,
}

SCHEDULE_BATCH_METHOD = {
    "inputs": [
        {"internalType": "address[]", "name": "targets", "type": "address[]"},
        {"internalType": "uint256[]", "name": "values", "type": "uint256[]"},
        {"internalType": "bytes[]", "name": "payloads", "type": "bytes[]"},
        {"internalType": "bytes32", "name": "predecessor", "type": "bytes32"},
        {"internalType": "bytes32", "name": "salt", "type": "bytes32"},
        {"internalType": "uint256", "name": "delay", "type": "uint256"},
    ],
    "name": "scheduleBatch",
    "payable": False,
}

EXECUTE_BATCH_METHOD = {
    "inputs": [
        {"internalType": "address[]", "name": "targets", "type": "address[]"},
        {"internalType": "uint256[]", "name": "values", "type": "uint256[]"},
        {"internalType": "bytes[]", "name": "payloads", "type": "bytes[]"},
        {"internalType": "bytes32", "name": "predecessor", "type": "bytes32"},
        {"internalType": "bytes32", "name": "salt", "type": "bytes32"},
    ],
    "name": "executeBatch",
    "payable": True,
}

ZERO32 = "0x" + "00" * 32


def _cast(*args):
    return subprocess.run(["cast", *args], check=True, capture_output=True, text=True).stdout.strip()


def _checksum(addr):
    return _cast("to-check-sum-address", addr)


def proxy_admin_of(proxy):
    """RiskEngineProxy deploys its ProxyAdmin in the constructor => CREATE(proxy, nonce 1)."""
    out = _cast("compute-address", proxy, "--nonce", "1")
    return out.split()[-1]


def upgrade_calldata(proxy, implementation):
    return _cast("calldata", "upgradeAndCall(address,address,bytes)", proxy, implementation, "0x")


def beacon_upgrade_calldata(implementation, expected_codehash):
    return _cast("calldata", "upgradeToWithCodehash(address,bytes32)", implementation, expected_codehash)


def _tx(to, method, values):
    return {"to": to, "value": "0", "data": None, "contractMethod": method, "contractInputsValues": values}


def _deploy_txs(contract):
    salt_int = str(int(contract["salt"], 16))
    recipient = contract["salt"][:42]
    return [
        _tx(DEPLOYER, MINT_METHOD, {"to": recipient, "id": salt_int, "nonce": str(contract["nonce"])}),
        _tx(DEPLOYER, DEPLOY_METHOD, {"id": salt_int, "initcode": contract["initcode"]}),
    ]


def _write(path, chain_id, name, transactions, notes):
    payload = {"chainId": str(chain_id), "meta": {"name": name, "notes": notes}, "transactions": transactions}
    with open(path, "w") as f:
        json.dump(payload, f, indent=2)
    print(f"\033[92m{path}\033[0m: {name} ({len(transactions)} transactions)")
    for n in notes:
        print(f"  - {n}")


def _resolve_upgrades(config, deployment_info, rpc_url=None, chain_id=1):
    by_name = {c["contractName"]: c for c in deployment_info["logicContracts"]} if deployment_info else {}
    resolved = []
    for up in config.get("upgrades", []):
        name = up["implementation"]
        if deployment_info is not None and name not in by_name:
            sys.exit(f"ERROR: upgrades[].implementation '{name}' not found in deployment-info")
        impl_addr = _checksum(
            by_name[name]["address"] if deployment_info else config["logicContracts"][name]["deployment"]["address"]
        )
        is_beacon = "beacon" in up
        if is_beacon and "proxy" in up:
            sys.exit(f"ERROR: upgrades[] entry for '{name}' cannot set both 'beacon' and 'proxy'")
        if not is_beacon and "proxy" not in up:
            sys.exit(f"ERROR: upgrades[] entry for '{name}' must set either 'proxy' or 'beacon'")

        target_addr = _checksum(up["beacon"] if is_beacon else up["proxy"])
        # `pools` is either a list (mainnet) or a map from chain id to the pools bound to the target on that chain
        pools = up.get("pools", [])
        if isinstance(pools, dict):
            if str(chain_id) not in pools:
                sys.exit(f"ERROR: upgrades[].pools for {target_addr} has no entry for chain {chain_id}")
            pools = pools[str(chain_id)]
        pools = [_checksum(p) for p in pools]
        if pools and not rpc_url:
            sys.exit(f"ERROR: upgrades[].pools for {target_addr} needs --rpc-url to read the trackers")

        if is_beacon:
            raw_trusted = up.get("trustedRiskEngines", config.get("trustedRiskEngines"))
            trusted_engines = {_checksum(e) for e in raw_trusted} if raw_trusted is not None else None
            if pools and trusted_engines is None:
                print(
                    f"\033[93mWARNING: beacon upgrade '{name}' lists pools without trustedRiskEngines; "
                    "pools with untrusted custom IRiskEngines could brick executeBatch via accrueInterest()\033[0m"
                )
            codehash = up.get("codehash")
            if rpc_url:
                new_code = _cast("code", impl_addr, "--rpc-url", rpc_url)
                if new_code not in ("0x", ""):
                    live_codehash = _cast("codehash", impl_addr, "--rpc-url", rpc_url)
                    if codehash and codehash.lower() != live_codehash.lower():
                        sys.exit(
                            f"ERROR: {name} codehash mismatch: config has {codehash}, on-chain has {live_codehash}"
                        )
                    codehash = live_codehash
            resolved.append(
                {
                    "kind": "beacon",
                    "name": name,
                    "beacon": target_addr,
                    "implementation": impl_addr,
                    "codehash": codehash,
                    "contract": by_name.get(name),
                    "pools": [_resolve_beacon_pool(p, target_addr, rpc_url, trusted_engines) for p in pools],
                }
            )
        else:
            resolved.append(
                {
                    "kind": "proxy",
                    "name": name,
                    "proxy": target_addr,
                    "proxy_admin": proxy_admin_of(target_addr),
                    "implementation": impl_addr,
                    "contract": by_name.get(name),
                    "pools": [_resolve_pool(p, target_addr, rpc_url) for p in pools],
                }
            )
    if not resolved:
        sys.exit("ERROR: config has no `upgrades` entries")
    return resolved


def _resolve_beacon_pool(pool, beacon, rpc_url, trusted_engines=None):
    """The pool's two trackers, after checking the pool/trackers point to `beacon` and riskEngine is trusted."""
    pool_beacon = _checksum("0x" + _cast("storage", pool, BEACON_SLOT, "--rpc-url", rpc_url)[-40:])
    engine = _checksum("0x" + _cast("call", pool, "riskEngine()(address)", "--rpc-url", rpc_url)[-40:])
    if trusted_engines is not None and engine not in trusted_engines:
        sys.exit(
            f"ERROR: pool {pool} uses untrusted riskEngine {engine}; "
            "exclude untrusted riskEngine pools so malicious updateInterestRate() cannot brick executeBatch"
        )
    ct0 = _checksum("0x" + _cast("call", pool, "collateralToken0()(address)", "--rpc-url", rpc_url)[-40:])
    ct1 = _checksum("0x" + _cast("call", pool, "collateralToken1()(address)", "--rpc-url", rpc_url)[-40:])
    ct0_beacon = _checksum("0x" + _cast("storage", ct0, BEACON_SLOT, "--rpc-url", rpc_url)[-40:])
    ct1_beacon = _checksum("0x" + _cast("storage", ct1, BEACON_SLOT, "--rpc-url", rpc_url)[-40:])
    if beacon not in (pool_beacon, ct0_beacon, ct1_beacon):
        sys.exit(
            f"ERROR: neither pool {pool} (beacon {pool_beacon}) nor its trackers "
            f"(beacons {ct0_beacon}, {ct1_beacon}) point to beacon {beacon}"
        )
    return {"pool": pool, "trackers": [ct0, ct1]}


def _resolve_pool(pool, proxy, rpc_url):
    """The pool's two trackers, after checking the pool is bound to `proxy`."""
    engine = _checksum("0x" + _cast("call", pool, "riskEngine()(address)", "--rpc-url", rpc_url)[-40:])
    if engine != proxy:
        sys.exit(f"ERROR: pool {pool} is bound to {engine}, not to the proxy {proxy} it is listed under")
    ct0 = _checksum("0x" + _cast("call", pool, "collateralToken0()(address)", "--rpc-url", rpc_url)[-40:])
    ct1 = _checksum("0x" + _cast("call", pool, "collateralToken1()(address)", "--rpc-url", rpc_url)[-40:])
    return {"pool": pool, "trackers": [ct0, ct1]}


def _accrue_targets(upgrades):
    """Every tracker to accrue, in config order, each once."""
    out = []
    for up in upgrades:
        for p in up["pools"]:
            for ct in p["trackers"]:
                if ct not in out:
                    out.append(ct)
    return out


def _onchain_checks(upgrades, rpc_url, expected_timelock=None):
    ok = True
    for up in upgrades:
        new_code = _cast("code", up["implementation"], "--rpc-url", rpc_url)
        has_code = new_code not in ("0x", "")

        if up["kind"] == "beacon":
            live_impl = _checksum("0x" + _cast("call", up["beacon"], "implementation()(address)", "--rpc-url", rpc_url)[-40:])
            owner = _checksum("0x" + _cast("call", up["beacon"], "owner()(address)", "--rpc-url", rpc_url)[-40:])
            expected_sfpm = _checksum("0x" + _cast("call", up["beacon"], "EXPECTED_SFPM()(address)", "--rpc-url", rpc_url)[-40:])
            codehash_str = _cast("codehash", up["implementation"], "--rpc-url", rpc_url) if has_code else "(no code yet)"

            print(f"\n\033[96m{up['name']}\033[0m  beacon {up['beacon']}")
            print(f"  Beacon owner         : {owner}")
            print(f"  Beacon EXPECTED_SFPM : {expected_sfpm}")
            print(f"  current impl         : {live_impl}")
            print(f"  new impl             : {up['implementation']}  {codehash_str}")
            for p in up["pools"]:
                print(f"  pool {p['pool']}: accrue trackers {p['trackers'][0]}, {p['trackers'][1]}")
            if not up["pools"]:
                print("  \033[93mWARNING: no pools listed for this beacon; no tracker will be accrued before the upgrade\033[0m")
            if live_impl == up["implementation"]:
                print("  \033[93mWARNING: beacon already points at the new implementation\033[0m")
            if expected_timelock and owner != expected_timelock:
                print(
                    f"  \033[91mERROR: Beacon owner {owner} != --timelock {expected_timelock} "
                    "(generate separate batches per timelock/owner)\033[0m"
                )
                ok = False
            continue

        admin_slot = _cast("storage", up["proxy"], ADMIN_SLOT, "--rpc-url", rpc_url)
        impl_slot = _cast("storage", up["proxy"], IMPL_SLOT, "--rpc-url", rpc_url)
        live_admin = _checksum("0x" + admin_slot[-40:])
        live_impl = _checksum("0x" + impl_slot[-40:])
        owner = _checksum("0x" + _cast("call", live_admin, "owner()(address)", "--rpc-url", rpc_url)[-40:])

        print(f"\n\033[96m{up['name']}\033[0m  proxy {up['proxy']}")
        print(f"  ProxyAdmin (derived) : {up['proxy_admin']}")
        print(f"  ProxyAdmin (on-chain): {live_admin}  {'OK' if live_admin == up['proxy_admin'] else 'MISMATCH'}")
        print(f"  ProxyAdmin owner     : {owner}")
        print(f"  current impl         : {live_impl}")
        print(f"  new impl             : {up['implementation']}  {'(code present)' if has_code else '(no code yet)'}")
        for p in up["pools"]:
            print(f"  pool {p['pool']}: accrue trackers {p['trackers'][0]}, {p['trackers'][1]}")
        if not up["pools"]:
            print("  \033[93mWARNING: no pools listed for this proxy; no tracker will be accrued before the upgrade\033[0m")

        if live_admin != up["proxy_admin"]:
            ok = False
        if expected_timelock and owner != expected_timelock:
            print(
                f"  \033[91mERROR: ProxyAdmin owner {owner} != --timelock {expected_timelock} "
                "(generate separate batches per timelock/owner)\033[0m"
            )
            ok = False
        if live_impl == up["implementation"]:
            print("  \033[93mWARNING: proxy already points at the new implementation\033[0m")
    return ok


def _upgrade_target_and_tx(up):
    if up["kind"] == "beacon":
        if not up["codehash"]:
            sys.exit(
                f"ERROR: beacon upgrade '{up['name']}' requires expected codehash "
                "(deploy the implementation first and pass --rpc-url, or set upgrades[].codehash)"
            )
        return (
            up["beacon"],
            _tx(up["beacon"], BEACON_UPGRADE_METHOD,
                {"newImplementation": up["implementation"], "expectedCodehash": up["codehash"]}),
            beacon_upgrade_calldata(up["implementation"], up["codehash"]),
            f"{up['name']}: PanopticBeacon {up['beacon']}.upgradeToWithCodehash({up['implementation']}, {up['codehash']})",
        )
    return (
        up["proxy_admin"],
        _tx(up["proxy_admin"], UPGRADE_METHOD,
            {"proxy": up["proxy"], "implementation": up["implementation"], "data": "0x"}),
        upgrade_calldata(up["proxy"], up["implementation"]),
        f"{up['name']}: ProxyAdmin {up['proxy_admin']}.upgradeAndCall({up['proxy']}, {up['implementation']}, 0x)",
    )


def cmd_generate(args):
    config = json.load(open(args.config))
    deployment_info = json.load(open(args.deployment_info))
    if args.rpc_url and int(_cast("chain-id", "--rpc-url", args.rpc_url)) != args.chain_id:
        sys.exit(f"ERROR: --rpc-url is not chain {args.chain_id}")
    upgrades = _resolve_upgrades(config, deployment_info, args.rpc_url, args.chain_id)
    os.makedirs(args.output_dir, exist_ok=True)

    timelock = _checksum(args.timelock) if args.timelock else None
    if args.rpc_url and not _onchain_checks(upgrades, args.rpc_url, expected_timelock=timelock):
        sys.exit("\nERROR: on-chain ownership/ProxyAdmin check failed, refusing to generate")

    # Guard against deploy-only pass leaving stale schedule/execute/upgrade files in output_dir
    missing_codehash = any(up["kind"] == "beacon" and not up["codehash"] for up in upgrades)
    if missing_codehash:
        stale = [
            fn for fn in ("schedule.json", "execute.json", "upgrade.json")
            if os.path.exists(os.path.join(args.output_dir, fn))
        ]
        if stale:
            sys.exit(
                f"ERROR: {args.output_dir} already contains stale upgrade file(s) ({', '.join(stale)}) "
                "while beacon codehash is not yet on-chain. Use a fresh output directory or remove stale files first."
            )

    deploy_txs, deploy_notes = [], []
    seen = set()
    for up in upgrades:
        if up["implementation"] in seen:
            continue
        seen.add(up["implementation"])
        deploy_txs.extend(_deploy_txs(up["contract"]))
        deploy_notes.append(f"deploy {up['name']} -> {up['implementation']}")

    has_beacon = any(up["kind"] == "beacon" for up in upgrades)
    label = "PanopticBeacon" if has_beacon and all(up["kind"] == "beacon" for up in upgrades) else "Upgrade"

    # Always write deploy.json first so beacon operators can deploy before scheduling if codehash isn't live yet.
    deployers = sorted({_checksum(up["contract"]["salt"][:42]) for up in upgrades})
    deploy_order_note = (
        "MUST run BEFORE schedule.json (PanopticTimelock rejects blind beacon upgrades)"
        if (args.timelock and has_beacon)
        else ("run any time before execute.json" if args.timelock else "run before upgrade.json")
    )
    _write(
        f"{args.output_dir}/deploy.json",
        args.chain_id,
        f"{label} step 1: deploy implementation",
        deploy_txs,
        deploy_notes + [f"send from the deploying Safe {', '.join(deployers)}", deploy_order_note],
    )

    # accrue every listed tracker in the same transaction as, and before, the upgrade: the interval since the
    # tracker's last interaction is then compounded at the rate of the implementation/engine that was live during it
    accrue_targets = _accrue_targets(upgrades)
    accrue_txs = [_tx(ct, ACCRUE_METHOD, {}) for ct in accrue_targets]
    accrue_notes = [f"accrueInterest() on {ct} before the upgrade" for ct in accrue_targets]

    resolved_calls = [_upgrade_target_and_tx(up) for up in upgrades]
    upgrade_targets = [c[0] for c in resolved_calls]
    upgrade_txs = [c[1] for c in resolved_calls]
    upgrade_payloads = [c[2] for c in resolved_calls]
    upgrade_notes = [c[3] for c in resolved_calls]

    if not args.timelock:
        _write(
            f"{args.output_dir}/upgrade.json",
            args.chain_id,
            f"{label} step 2: accrue + upgrade (atomic)",
            accrue_txs + upgrade_txs,
            accrue_notes + upgrade_notes
            + ["send from the Safe that owns the ProxyAdmin/Beacon", "only valid once deploy.json has run"],
        )
        return

    timelock = _checksum(args.timelock)
    targets = json.dumps(accrue_targets + upgrade_targets, separators=(",", ":"))
    values = json.dumps(["0"] * (len(accrue_targets) + len(upgrades)), separators=(",", ":"))
    payloads = json.dumps(
        [ACCRUE_CALLDATA] * len(accrue_targets) + upgrade_payloads,
        separators=(",", ":"),
    )
    salt = args.salt
    all_notes = accrue_notes + upgrade_notes

    _write(
        f"{args.output_dir}/schedule.json",
        args.chain_id,
        f"{label} step 2: schedule in timelock",
        [_tx(timelock, SCHEDULE_BATCH_METHOD,
             {"targets": targets, "values": values, "payloads": payloads,
              "predecessor": ZERO32, "salt": salt, "delay": str(args.delay)})],
        all_notes + [f"timelock {timelock}, delay {args.delay}s, salt {salt}"],
    )
    _write(
        f"{args.output_dir}/execute.json",
        args.chain_id,
        f"{label} step 3: execute after delay",
        [_tx(timelock, EXECUTE_BATCH_METHOD,
             {"targets": targets, "values": values, "payloads": payloads,
              "predecessor": ZERO32, "salt": salt})],
        all_notes + [
            "only valid once the timelock delay has elapsed and deploy.json has run",
            "if any new pools were deployed on the beacon/proxy after scheduleBatch, call accrueInterest() on their trackers right before executeBatch",
        ],
    )


def cmd_check(args):
    config = json.load(open(args.config))
    deployment_info = json.load(open(args.deployment_info)) if args.deployment_info else None
    upgrades = _resolve_upgrades(config, deployment_info, args.rpc_url, int(_cast("chain-id", "--rpc-url", args.rpc_url)))
    ok = _onchain_checks(upgrades, args.rpc_url)
    sys.exit(0 if ok else 1)


parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
sub = parser.add_subparsers(dest="cmd", required=True)

g = sub.add_parser("generate", help="write Safe batch JSON for the upgrade")
g.add_argument("config")
g.add_argument("deployment_info")
g.add_argument("output_dir")
g.add_argument("--chain-id", type=int, default=1)
g.add_argument("--rpc-url", help="cross-check ProxyAdmin and current implementation on-chain before generating; required when upgrades[].pools is set")
g.add_argument("--timelock", help="TimelockController that owns the ProxyAdmin; emits deploy/schedule/execute files")
g.add_argument("--delay", type=int, default=0, help="timelock delay in seconds (must be >= timelock minDelay)")
g.add_argument("--salt", default=ZERO32, help="timelock operation salt (bytes32); change to re-schedule identical calls")
g.set_defaults(func=cmd_generate)

c = sub.add_parser("check", help="print live proxy/ProxyAdmin/implementation state")
c.add_argument("config")
c.add_argument("--deployment-info", default=None)
c.add_argument("--rpc-url", required=True)
c.set_defaults(func=cmd_check)

args = parser.parse_args()
if args.cmd == "generate" and args.timelock and args.delay <= 0:
    sys.exit("ERROR: --delay must be > 0 when --timelock is set")
args.func(args)
