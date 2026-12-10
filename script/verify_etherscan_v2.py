"""Verify a build config's logic contracts through the Etherscan v2 API on any chain Etherscan lists.

Why not `forge verify-contract`: Foundry refuses chain ids it does not know (e.g. Robinhood Chain 4663) even
with a configured URL, and it takes optimizer runs from the cached artifact rather than the flag. This script
asks forge only for the standard-JSON input, sets `optimizer.runs` per contract from the config, submits to
https://api.etherscan.io/v2/api?chainid=<id> and polls the result. Constructor args are resolved exactly as
build_release.py / verify_etherscan.py do.

Usage:
  ETHERSCAN_API_KEY=... python3 script/verify_etherscan_v2.py build-config-RiskEngine.json --chain-id 4663
  ... --contracts RiskEngineProxy RiskEngineStub
  ... --beacon-proxy 0xPoolOrTracker --chain-id 1 --rpc-url $RPC_URL
  ... --wait 900            poll for a verdict for up to 15 minutes (default 600 s)
  ... --guid <guid>         only check an earlier submission's status, without submitting again
"""
import argparse, json, os, subprocess, sys, time, urllib.parse, urllib.request

COMPILER = "v0.8.28+commit.7893614a"
EVM = "cancun"
BEACON_SLOT = "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50"
BEACON_PROXY_PATH = "contracts/proxies/BeaconProxyWithImmutableArgs.sol"
BEACON_PROXY_NAME = "BeaconProxyWithImmutableArgs"
BEACON_PROXY_RUNS = 9999999


def _format_abi_arg(type_name, value):
    if type_name.startswith("(") and type_name.endswith(")"):
        inner, depth, parts, cur = type_name[1:-1], 0, [], ""
        for ch in inner:
            depth += ch == "("
            depth -= ch == ")"
            if ch == "," and depth == 0:
                parts.append(cur); cur = ""
            else:
                cur += ch
        parts.append(cur)
        return "(" + ",".join(_format_abi_arg(t, v) for t, v in zip(parts, value)) + ")"
    if type_name.endswith("[]"):
        return "[" + ",".join(_format_abi_arg(type_name[:-2], v) for v in value) + "]"
    if type_name == "bytes32":
        if isinstance(value, str) and value.startswith("0x"):
            return value
        if isinstance(value, (bytes, bytearray)):
            return "0x" + bytes(value).ljust(32, b"\x00").hex()
        raise TypeError(f"unsupported bytes32 value: {value!r}")
    return str(value)


def _resolve_arg(config, val):
    if isinstance(val, str):
        if val.startswith("@"):
            return config["logicContracts"][val[1:]]["deployment"]["address"]
        if val.startswith("$"):
            return config["env"][val[1:]]
        return val
    if isinstance(val, list):
        return [_resolve_arg(config, item) for item in val]
    return val


def constructor_args(config, options):
    if "constructorArgs" not in options:
        return ""
    values = _resolve_arg(config, list(options["constructorArgs"][0]))
    types = options["constructorArgs"][1]
    sig = "f(" + ",".join(types) + ")"
    out = subprocess.run(["cast", "abi-encode", sig, *[_format_abi_arg(t, v) for t, v in zip(types, values)]],
                         check=True, capture_output=True, text=True).stdout.strip()
    return out[2:]


def standard_json(path, name, runs, libraries=None):
    out = subprocess.run(["forge", "verify-contract", "0x0000000000000000000000000000000000000001", f"{path}:{name}",
                          "--compiler-version", "0.8.28", "--evm-version", EVM, "--optimizer-runs", str(runs),
                          "--chain-id", "1", "--show-standard-json-input"], check=True, capture_output=True, text=True).stdout
    j = json.loads(out[out.index("{"):])
    j["settings"]["optimizer"] = {"enabled": True, "runs": runs}
    j["settings"]["evmVersion"] = EVM
    if libraries:
        j["settings"]["libraries"] = libraries
    return j


def resolve_libraries(config, opt):
    """Build solc standard-JSON settings.libraries map from logicContracts / externalLinks."""
    if not opt.get("links"):
        return None
    libs = {}
    for lib in opt["links"]:
        if lib in config["logicContracts"]:
            lib_opt = config["logicContracts"][lib]
            lib_addr = lib_opt["deployment"]["address"]
        else:
            lib_opt = config["externalLinks"][lib]
            lib_addr = lib_opt["address"]
        lib_path = lib_opt["path"].removeprefix("./")
        lib_artifact = lib_opt.get("artifactName", lib)
        libs.setdefault(lib_path, {})[lib_artifact] = lib_addr
    return libs


def inject_metadata_env(config):
    """Populate MD_PROPERTIES, MD_INDICES, MD_POINTERS when dataContracts and metadata package exist."""
    metadata_path = os.path.join("metadata", "out", "MetadataPackage.json")
    if os.path.exists(metadata_path) and config.get("dataContracts"):
        metadata = json.load(open(metadata_path))
        config.setdefault("env", {})["MD_PROPERTIES"] = [prop.encode() for prop in metadata["properties"]]
        config["env"]["MD_INDICES"] = [[int(idx) for idx in prop_indices] for prop_indices in metadata["indices"]]
        config["env"]["MD_POINTERS"] = [
            [
                (pointer["size"] << 208)
                + (pointer["start"] << 160)
                + int(config["dataContracts"][pointer["codeIndex"]]["address"], 16)
                for pointer in prop_pointers
            ]
            for prop_pointers in metadata["pointers"]
        ]
        config["env"]["MD_FACTORY_INIT_DATA"] = subprocess.run(
            [
                "cast",
                "calldata",
                "initialize(bytes32[],uint256[][],uint256[][])",
                _format_abi_arg("bytes32[]", config["env"]["MD_PROPERTIES"]),
                _format_abi_arg("uint256[][]", config["env"]["MD_INDICES"]),
                _format_abi_arg("uint256[][]", config["env"]["MD_POINTERS"]),
            ],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()


def api(chain_id, key, deadline=None, **params):
    url = f"https://api.etherscan.io/v2/api?chainid={chain_id}"
    data = urllib.parse.urlencode({**params, "apikey": key}).encode()
    r = {}
    for _ in range(6):
        timeout = 120
        if deadline is not None:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return {"status": "0", "result": "Pending (deadline expired)"}
            timeout = min(timeout, max(1.0, rem))
        r = json.loads(urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=timeout).read().decode(), strict=False)
        if "rate limit" in str(r.get("result", "")).lower():
            sleep_s = 2.0
            if deadline is not None:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return {"status": "0", "result": "Pending (deadline expired)"}
                sleep_s = min(sleep_s, rem)
            time.sleep(sleep_s)
            continue
        return r
    return r


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def _cast(*args):
    return subprocess.run(["cast", *args], check=True, capture_output=True, text=True).stdout.strip()


def _addr_bytes(val):
    return bytes.fromhex(val.removeprefix("0x").rjust(40, "0"))[-20:]


def reconstruct_beacon_proxy_constructor_args(proxy_addr, rpc_url):
    """Reconstruct ABI-encoded `(address beacon, bytes args)` for a deployed BeaconProxyWithImmutableArgs."""
    beacon_slot = _cast("storage", proxy_addr, BEACON_SLOT, "--rpc-url", rpc_url)
    beacon = _cast("to-check-sum-address", "0x" + beacon_slot[-40:])
    if int(beacon, 16) == 0:
        raise ValueError(f"{proxy_addr} has zero ERC-1967 beacon slot; not a BeaconProxy")

    # Detect PanopticPool vs CollateralTracker via SFPM()
    is_pool = False
    try:
        sfpm = _cast("call", proxy_addr, "SFPM()(address)", "--rpc-url", rpc_url)
        is_pool = int(sfpm, 16) != 0
    except subprocess.CalledProcessError:
        is_pool = False

    if is_pool:
        ct0 = _cast("call", proxy_addr, "collateralToken0()(address)", "--rpc-url", rpc_url)
        ct1 = _cast("call", proxy_addr, "collateralToken1()(address)", "--rpc-url", rpc_url)
        re = _cast("call", proxy_addr, "riskEngine()(address)", "--rpc-url", rpc_url)
        pm = _cast("call", proxy_addr, "poolManager()(address)", "--rpc-url", rpc_url)
        pid = int(_cast("call", proxy_addr, "poolId()(uint64)", "--rpc-url", rpc_url).split()[0])
        pk_hex = _cast("call", proxy_addr, "poolKey()(bytes)", "--rpc-url", rpc_url).removeprefix("0x")
        packed = (
            _addr_bytes(ct0)
            + _addr_bytes(ct1)
            + _addr_bytes(re)
            + _addr_bytes(pm)
            + pid.to_bytes(8, "big")
            + bytes.fromhex(pk_hex)
        )
    else:
        pp = _cast("call", proxy_addr, "panopticPool()(address)", "--rpc-url", rpc_url)
        is0 = _cast("call", proxy_addr, "underlyingIsToken0()(bool)", "--rpc-url", rpc_url).lower() == "true"
        ut = _cast("call", proxy_addr, "underlyingToken()(address)", "--rpc-url", rpc_url)
        t0 = _cast("call", proxy_addr, "token0()(address)", "--rpc-url", rpc_url)
        t1 = _cast("call", proxy_addr, "token1()(address)", "--rpc-url", rpc_url)
        re = _cast("call", proxy_addr, "riskEngine()(address)", "--rpc-url", rpc_url)
        pm = _cast("call", proxy_addr, "poolManager()(address)", "--rpc-url", rpc_url)
        fee = int(_cast("call", proxy_addr, "poolFee()(uint24)", "--rpc-url", rpc_url).split()[0])
        packed = (
            _addr_bytes(pp)
            + (b"\x01" if is0 else b"\x00")
            + _addr_bytes(ut)
            + _addr_bytes(t0)
            + _addr_bytes(t1)
            + _addr_bytes(re)
            + _addr_bytes(pm)
            + fee.to_bytes(3, "big")
        )

    encoded = _cast("abi-encode", "f(address,bytes)", beacon, "0x" + packed.hex())
    return beacon, packed, encoded[2:]


def verify_one(chain_id, api_key, label, addr, path, artifact, runs, args_hex_or_fn, wait_s, config_hint, libraries=None):
    log(f"{label} @ {addr} on chain {chain_id}: asking Etherscan whether it is already verified")
    status = api(chain_id, api_key, module="contract", action="getsourcecode", address=addr)
    src = status.get("result", [{}])[0] if isinstance(status.get("result"), list) else {}
    if src.get("SourceCode"):
        print(f"{label} @ {addr} ... already verified as {src.get('ContractName')}")
        return True, False
    log(f"  not verified yet; building the standard-JSON input for {path}:{artifact} "
        f"(solc {COMPILER}, {EVM}, {runs} runs)")
    try:
        sj = standard_json(path, artifact, runs, libraries=libraries)
    except subprocess.CalledProcessError as e:
        print(f"{label} @ {addr} ... FAILED: forge could not produce the standard JSON:\n{(e.stderr or e.stdout).strip()}\n"
              "  (forge needs a solc 0.8.28 artifact in its cache: run "
              f"`FOUNDRY_PROFILE=prod forge build --use 0.8.28 {path}` first)")
        return False, False
    args_hex = args_hex_or_fn() if callable(args_hex_or_fn) else args_hex_or_fn
    log(f"  submitting {len(sj['sources'])} source files and {len(args_hex) // 2} bytes of constructor arguments")
    r = api(chain_id, api_key, module="contract", action="verifysourcecode", codeformat="solidity-standard-json-input",
            sourceCode=json.dumps(sj), contractaddress=addr, contractname=f"{path}:{artifact}",
            compilerversion=COMPILER, constructorArguements=args_hex)
    if r.get("status") != "1":
        print(f"{label} @ {addr} ... SUBMIT FAILED: {r.get('result')}")
        return False, False
    guid = r["result"]; verdict = "Pending"
    deadline = time.monotonic() + max(0, wait_s)
    attempt = 0
    log(f"  accepted, guid {guid}; polling up to {wait_s} s")
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            break
        time.sleep(min(10.0, rem))
        if deadline - time.monotonic() <= 0:
            break
        attempt += 1
        try:
            s = api(chain_id, api_key, deadline=deadline, module="contract", action="checkverifystatus", guid=guid)
            verdict = str(s.get("result"))
        except Exception as e:
            verdict = f"Pending ({e})"
        log(f"  poll {attempt}: {verdict}")
        if "Pending" not in verdict:
            break
    ok = verdict.startswith("Pass") or "Already Verified" in verdict
    if "Pending" in verdict:
        print(f"{label} @ {addr} ... STILL QUEUED at Etherscan (not a failure). Do not resubmit; check it with:\n"
              f"  python3 {sys.argv[0]} {config_hint} --chain-id {chain_id} --guid {guid}")
        return True, True
    print(f"{label} @ {addr} ... {'OK' if ok else 'FAILED'}: {verdict}")
    return ok, False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("config", nargs="?", help="build-config JSON file (omit when using --beacon-proxy or --guid)")
    ap.add_argument("--chain-id", type=int, required=True)
    ap.add_argument("--contracts", nargs="*"); ap.add_argument("--api-key", default=os.environ.get("ETHERSCAN_API_KEY"))
    ap.add_argument("--env", action="append", default=[], metavar="KEY=VALUE",
                    help="override config.env entry (repeatable, e.g. --env UNIV4_POOL_MANAGER=0x...)")
    ap.add_argument("--beacon-proxy", nargs="+", metavar="ADDR",
                    help="verify one or more dynamically deployed BeaconProxyWithImmutableArgs instances (requires --rpc-url)")
    ap.add_argument("--rpc-url", help="RPC URL for reading ERC-1967 beacon slot and CWIA getters (required with --beacon-proxy)")
    ap.add_argument("--optimizer-runs", type=int, default=BEACON_PROXY_RUNS,
                    help=f"optimizer runs for --beacon-proxy (default {BEACON_PROXY_RUNS}, matching PanopticFactoryV3/V4)")
    ap.add_argument("--wait", type=int, default=600, help="seconds to poll for a verdict before giving up (default 600)")
    ap.add_argument("--guid", help="only check the status of an earlier submission, without submitting again")
    a = ap.parse_args()
    if not a.api_key:
        sys.exit("set ETHERSCAN_API_KEY or pass --api-key")
    if a.guid:
        s = api(a.chain_id, a.api_key, module="contract", action="checkverifystatus", guid=a.guid)
        log(f"guid {a.guid} on chain {a.chain_id}: {s.get('result')}")
        sys.exit(0)
    if a.beacon_proxy:
        if not a.rpc_url:
            sys.exit("--beacon-proxy requires --rpc-url to reconstruct CWIA constructor args")
        rpc_chain_id = int(_cast("chain-id", "--rpc-url", a.rpc_url))
        if rpc_chain_id != a.chain_id:
            sys.exit(f"ERROR: --rpc-url reports chain {rpc_chain_id}, which does not match --chain-id {a.chain_id}")
        failures = 0; pending = 0
        for raw_addr in a.beacon_proxy:
            try:
                proxy_addr = _cast("to-check-sum-address", raw_addr)
                beacon, packed, args_hex = reconstruct_beacon_proxy_constructor_args(proxy_addr, a.rpc_url)
            except (subprocess.CalledProcessError, ValueError) as e:
                print(f"{BEACON_PROXY_NAME} @ {raw_addr} ... FAILED to reconstruct constructor args: {e}")
                failures += 1
                continue
            log(f"Reconstructed {len(packed)}-byte CWIA args for {proxy_addr} (beacon {beacon})")
            ok, is_pending = verify_one(
                a.chain_id, a.api_key, BEACON_PROXY_NAME, proxy_addr,
                BEACON_PROXY_PATH, BEACON_PROXY_NAME, a.optimizer_runs, args_hex, a.wait,
                f"--beacon-proxy {proxy_addr}"
            )
            failures += not ok; pending += is_pending
            time.sleep(1)
        print(f"\n{failures} failure(s), {pending} still queued")
        sys.exit(1 if failures else 0)
    if not a.config:
        sys.exit("provide a build-config JSON file, --beacon-proxy, or --guid")
    config = json.load(open(a.config))
    for item in a.env:
        if "=" not in item:
            sys.exit(f"ERROR: --env expects KEY=VALUE, got {item!r}")
        k, v = item.split("=", 1)
        config.setdefault("env", {})[k] = v
    inject_metadata_env(config)
    failures = 0; pending = 0
    for cname, opt in config["logicContracts"].items():
        if a.contracts and cname not in a.contracts:
            continue
        addr = opt["deployment"]["address"]; artifact = opt.get("artifactName", cname); path = opt["path"].removeprefix("./")
        ok, is_pending = verify_one(
            a.chain_id, a.api_key, cname, addr, path, artifact, opt["optimizeRuns"],
            lambda c=config, o=opt: constructor_args(c, o),
            a.wait, a.config, libraries=resolve_libraries(config, opt)
        )
        failures += not ok; pending += is_pending
        time.sleep(1)
    print(f"\n{failures} failure(s), {pending} still queued")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
