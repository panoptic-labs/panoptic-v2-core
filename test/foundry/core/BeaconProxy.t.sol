// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CREATE3} from "solady/utils/CREATE3.sol";
import {ClonesWithImmutableArgs} from "clones-with-immutable-args/ClonesWithImmutableArgs.sol";

import {BeaconProxyWithImmutableArgs} from "@contracts/proxies/BeaconProxyWithImmutableArgs.sol";
import {PanopticBeacon} from "@contracts/proxies/PanopticBeacon.sol";
import {PanopticTimelock} from "@contracts/proxies/PanopticTimelock.sol";
import {PanopticFactoryV3} from "@contracts/PanopticFactoryV3.sol";
import {PanopticFactoryV4} from "@contracts/PanopticFactoryV4.sol";
import {PanopticPoolV2} from "@contracts/PanopticPool.sol";
import {CollateralTrackerV2} from "@contracts/CollateralTracker.sol";
import {RiskEngineV2} from "@contracts/RiskEngine.sol";
import {IRiskEngine} from "@contracts/interfaces/IRiskEngine.sol";
import {ISemiFungiblePositionManager} from "@contracts/interfaces/ISemiFungiblePositionManager.sol";
import {SemiFungiblePositionManagerV3} from "@contracts/SemiFungiblePositionManagerV3.sol";
import {SemiFungiblePositionManagerV4} from "@contracts/SemiFungiblePositionManagerV4.sol";

import {Errors} from "@libraries/Errors.sol";
import {TokenId} from "@types/TokenId.sol";
import {PositionBalance} from "@types/PositionBalance.sol";
import {Pointer} from "@types/Pointer.sol";
import {OraclePack} from "@types/OraclePack.sol";
import {LeftRightUnsigned, LeftRightSigned} from "@types/LeftRight.sol";
import {RiskEngineParams} from "../testUtils/RiskEngineParams.sol";
import {ERC20S} from "../testUtils/ERC20S.sol";
import {V4RouterSimple} from "../testUtils/V4RouterSimple.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IUniswapV3Factory} from "v3-core/interfaces/IUniswapV3Factory.sol";
import {IUniswapV3Pool} from "v3-core/interfaces/IUniswapV3Pool.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {IERC20Partial} from "@tokens/interfaces/IERC20Partial.sol";

/// @dev Trivial upgraded PanopticPool implementation preserving identical storage layout.
contract PanopticPoolV2Upgraded is PanopticPoolV2 {
    constructor(ISemiFungiblePositionManager _sfpm) PanopticPoolV2(_sfpm) {}

    function version() external pure returns (uint256) {
        return 2;
    }
}

/// @dev Trivial upgraded CollateralTracker implementation preserving identical storage layout.
contract CollateralTrackerV2Upgraded is CollateralTrackerV2 {
    function version() external pure returns (uint256) {
        return 2;
    }
}

/// @dev Bricked implementation that reverts on every call (simulates a broken upgrade).
contract BrickedImplementation {
    error Bricked();

    fallback() external payable {
        revert Bricked();
    }
}

/// @dev Malformed implementation returning 64 bytes for SFPM().
contract MalformedSFPMReturnImpl {
    function SFPM() external pure returns (address, address) {
        return (address(1), address(2));
    }
}

/// @dev Spoofed tracker returning maxDeposit == type(uint104).max but reverting on borrowIndex().
contract PartialTrackerOnlyMaxDeposit {
    function maxDeposit(address) external pure returns (uint256) {
        return type(uint104).max;
    }
}

/// @dev Spoofed tracker returning borrowIndex() == 0 but omitting maxDeposit(address).
contract PartialTrackerOnlyBorrowIndex {
    function borrowIndex() external pure returns (uint80) {
        return 0;
    }
}

/// @dev Valid paused tracker returning maxDeposit(address) == 0 and borrowIndex() == 0.
contract PausedCollateralTrackerV2 is CollateralTrackerV2 {
    function version() external pure returns (uint256) {
        return 3;
    }
}

/// @dev Spoofed tracker exposing both tracker markers AND a non-zero SFPM().
contract SpoofedTrackerWithSFPM {
    function SFPM() external pure returns (address) {
        return address(0xBEEF);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint104).max;
    }

    function borrowIndex() external pure returns (uint80) {
        return 0;
    }
}

/// @dev Malformed beacon returning a configurable (zero or EOA) implementation address.
contract MalformedBeacon {
    address public immutable IMPL;

    constructor(address _impl) {
        IMPL = _impl;
    }

    function implementation() external view returns (address) {
        return IMPL;
    }
}

/// @dev Tracker mock omitting SFPM(), returning type(uint104).max for maxDeposit, and 64 bytes for borrowIndex().
contract MalformedBorrowIndexReturnImpl {
    function maxDeposit(address) external pure returns (uint256) {
        return type(uint104).max;
    }

    function borrowIndex() external pure returns (uint80, uint80) {
        return (0, 0);
    }
}

/// @dev Harmless implementation whose fallback succeeds, used to verify BeaconProxy rejects <4-byte calldata before delegating.
contract HarmlessFallbackImpl {
    fallback() external payable {}
}

/// @dev Helper invoked inside an atomic TimelockController batch between accrueInterest() and upgradeToWithCodehash()
///      to assert that accrual ran while the beacon still pointed to the old implementation.
contract PreUpgradeAccrualOrderVerifier {
    function verify(
        PanopticBeacon ctBeacon,
        address expectedOldImpl,
        CollateralTrackerV2 ct,
        uint256 tsBefore,
        uint80 indexBefore
    ) external view {
        require(ctBeacon.implementation() == expectedOldImpl, "beacon upgraded too early");
        require(ct.lastInteractionTimestamp() > tsBefore, "accrual timestamp did not advance");
        require(ct.borrowIndex() > indexBefore, "accrual borrowIndex did not advance");
    }
}

/// @dev Helper exposing `ClonesWithImmutableArgs.addressOfClone3` from a given deployer context.
contract CWIAAddressHelper {
    function addressOfClone3(bytes32 salt) external view returns (address) {
        return ClonesWithImmutableArgs.addressOfClone3(salt);
    }
}

/// @dev Minimal mock Uniswap V3 pool + factory for local V3 factory CEI reentrancy testing.
contract MockV3PoolForCEI {
    address public token0;
    address public token1;
    uint24 public fee;
    int24 public tickSpacing;

    constructor(address _t0, address _t1, uint24 _fee, int24 _ts) {
        token0 = _t0;
        token1 = _t1;
        fee = _fee;
        tickSpacing = _ts;
    }

    function slot0() external pure returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (79228162514264337593543950336, 0, 0, 1, 1, 0, true);
    }

    function increaseObservationCardinalityNext(uint16) external {}
}

contract MockV3FactoryForCEI {
    address public pool;

    function setPool(address _pool) external {
        pool = _pool;
    }

    function getPool(address, address, uint24) external view returns (address) {
        return pool;
    }
}

/// @dev Malicious ERC20 that attempts to reenter `deployNewPool` and re-initialize trackers inside `approve()`.
contract ReentrantApproveToken is ERC20S {
    PanopticFactoryV3 internal targetFactory;
    address internal token0;
    address internal token1;
    uint24 internal fee;
    IUniswapV3Pool internal v3Pool;
    IRiskEngine internal targetRiskEngine;
    bool internal armed;
    bool public approveCalled;
    bool public reenterDeployReverted;
    bool public reenterTrackerInitReverted;

    constructor() ERC20S("Evil", "EVIL", 18) {}

    function arm(
        PanopticFactoryV3 _factory,
        address _t0,
        address _t1,
        uint24 _fee,
        IUniswapV3Pool _v3Pool,
        IRiskEngine _re
    ) external {
        targetFactory = _factory;
        token0 = _t0;
        token1 = _t1;
        fee = _fee;
        v3Pool = _v3Pool;
        targetRiskEngine = _re;
        armed = true;
    }

    function approve(address spender, uint256 amount) public override returns (bool) {
        if (armed) {
            armed = false;
            approveCalled = true;
            try targetFactory.deployNewPool(token0, token1, fee, targetRiskEngine, 1) {
                reenterDeployReverted = false;
            } catch {
                reenterDeployReverted = true;
            }

            PanopticPoolV2 registered = targetFactory.getPanopticPool(v3Pool, targetRiskEngine);
            try registered.collateralToken0().initialize() {
                reenterTrackerInitReverted = false;
            } catch {
                reenterTrackerInitReverted = true;
            }
        }
        return super.approve(spender, amount);
    }
}

/// @dev Minimal helper that deploys a V4 PanopticPool + 2 CollateralTrackers using legacy CWIA clones for gas comparison.
contract LegacyCWIADeployer {
    using ClonesWithImmutableArgs for address;

    function deployCWIAPool(
        address poolImpl,
        address ctImpl,
        SemiFungiblePositionManagerV4 sfpm,
        IPoolManager pm,
        PoolKey calldata key,
        IRiskEngine re,
        bytes32 salt32
    ) external returns (PanopticPoolV2 pp, CollateralTrackerV2 ct0, CollateralTrackerV2 ct1) {
        uint64 poolId = sfpm.initializeAMMPool(key, re.vegoid());
        address predicted = ClonesWithImmutableArgs.addressOfClone3(salt32);
        ct0 = CollateralTrackerV2(
            ctImpl.clone2(
                abi.encodePacked(
                    predicted,
                    true,
                    key.currency0,
                    key.currency0,
                    key.currency1,
                    re,
                    pm,
                    key.fee
                )
            )
        );
        ct1 = CollateralTrackerV2(
            ctImpl.clone2(
                abi.encodePacked(
                    predicted,
                    false,
                    key.currency1,
                    key.currency0,
                    key.currency1,
                    re,
                    pm,
                    key.fee
                )
            )
        );
        pp = PanopticPoolV2(
            poolImpl.clone3(abi.encodePacked(ct0, ct1, re, pm, poolId, abi.encode(key)), salt32)
        );
        ct0.initialize();
        ct1.initialize();
        pp.initialize();
    }
}

contract BeaconProxyTest is Test {
    bytes32 internal constant ERC1967_BEACON_SLOT =
        bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    int24 internal constant TICK_SPACING = 10;

    // Mainnet V3 constants (used by fork tests)
    IUniswapV3Factory internal constant V3_FACTORY =
        IUniswapV3Factory(0x1F98431c8aD98523631AE4a59f267346ea31F984);
    IUniswapV3Pool internal constant USDC_WETH_5 =
        IUniswapV3Pool(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);

    address internal beaconOwner = makeAddr("beaconOwner");
    address internal alice = makeAddr("beaconProxyTestUser");
    address internal attacker = makeAddr("attacker");

    // V4 local fixtures
    PoolManager internal manager;
    V4RouterSimple internal routerV4;
    SemiFungiblePositionManagerV4 internal sfpmV4;
    UpgradeableBeacon internal poolV4Beacon;
    UpgradeableBeacon internal collateralBeacon;
    PanopticFactoryV4 internal factoryV4;
    RiskEngineV2 internal riskEngine;

    ERC20S internal token0;
    ERC20S internal token1;
    PoolKey internal poolKey;

    function setUp() public {
        manager = new PoolManager(address(0));
        routerV4 = new V4RouterSimple(IPoolManager(address(manager)));
        sfpmV4 = new SemiFungiblePositionManagerV4(
            IPoolManager(address(manager)),
            10 ** 13,
            10 ** 13,
            0
        );

        address poolV4Impl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address collateralImpl = address(new CollateralTrackerV2());

        poolV4Beacon = new UpgradeableBeacon(poolV4Impl, beaconOwner);
        collateralBeacon = new UpgradeableBeacon(collateralImpl, beaconOwner);

        factoryV4 = new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(poolV4Beacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        riskEngine = new RiskEngineV2(
            address(0),
            address(0),
            bytes32(0),
            RiskEngineParams.blueChip(10_000_000, 10_000_000)
        );

        ERC20S a = new ERC20S("Token A", "TKA", 18);
        ERC20S b = new ERC20S("Token B", "TKB", 18);
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);

        poolKey = PoolKey(
            Currency.wrap(address(token0)),
            Currency.wrap(address(token1)),
            500,
            TICK_SPACING,
            IHooks(address(0))
        );
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        // Seed V4 pool liquidity for swaps/mints
        token0.mint(address(this), 1_000_000 ether);
        token1.mint(address(this), 1_000_000 ether);
        token0.approve(address(routerV4), type(uint256).max);
        token1.approve(address(routerV4), type(uint256).max);
        routerV4.modifyLiquidity(address(0), poolKey, -600, 600, 10_000 ether);
    }

    /*//////////////////////////////////////////////////////////////
                       1. BYTE-FOR-BYTE GETTER PARITY
    //////////////////////////////////////////////////////////////*/

    function test_GetterParity_CollateralTracker_V3AndV4AndNativeETH() public {
        address fakePool = makeAddr("fakePool");
        address fakeToken1 = makeAddr("fakeToken1");
        uint24 extremeFee = 1_000_000; // 100%

        // V4 native ETH (underlying = address(0), token0 = address(0), non-zero poolManager)
        CollateralTrackerV2 ctV4 = CollateralTrackerV2(
            address(
                new BeaconProxyWithImmutableArgs(
                    address(collateralBeacon),
                    abi.encodePacked(
                        fakePool,
                        true,
                        address(0),
                        address(0),
                        fakeToken1,
                        address(riskEngine),
                        address(manager),
                        extremeFee
                    )
                )
            )
        );

        assertEq(address(ctV4.panopticPool()), fakePool);
        assertEq(ctV4.asset(), address(0));
        assertEq(address(ctV4.poolManager()), address(manager));

        // V3 tracker (poolManager = address(0), underlyingIsToken0 = false)
        CollateralTrackerV2 ctV3 = CollateralTrackerV2(
            address(
                new BeaconProxyWithImmutableArgs(
                    address(collateralBeacon),
                    abi.encodePacked(
                        fakePool,
                        false,
                        address(token1),
                        address(token0),
                        address(token1),
                        address(riskEngine),
                        address(0),
                        uint24(10000)
                    )
                )
            )
        );

        assertEq(address(ctV3.panopticPool()), fakePool);
        assertEq(ctV3.asset(), address(token1));
        assertEq(address(ctV3.poolManager()), address(0));
    }

    function test_GetterParity_PanopticPoolV3_Exact32BytePoolKey() public {
        address fakeCt0 = makeAddr("ct0");
        address fakeCt1 = makeAddr("ct1");
        address fakeV3Pool = makeAddr("v3Pool");
        uint64 poolId = (uint64(uint16(uint24(int24(200)))) << 48) | uint64(0x123456789abc);

        PanopticPoolV2 ppV3 = PanopticPoolV2(
            address(
                new BeaconProxyWithImmutableArgs(
                    address(poolV4Beacon),
                    abi.encodePacked(
                        fakeCt0,
                        fakeCt1,
                        address(riskEngine),
                        address(0),
                        poolId,
                        abi.encode(fakeV3Pool)
                    )
                )
            )
        );

        assertEq(address(ppV3.collateralToken0()), fakeCt0);
        assertEq(address(ppV3.collateralToken1()), fakeCt1);
        assertEq(address(ppV3.riskEngine()), address(riskEngine));
        assertEq(ppV3.poolManager(), address(0));
        assertEq(ppV3.poolId(), poolId);
        assertEq(ppV3.tickSpacing(), 200);
        assertEq(ppV3.poolKey().length, 32, "V3 poolKey must be exactly 32 bytes");
        assertEq(ppV3.poolKey(), abi.encode(fakeV3Pool));
    }

    function test_GetterParity_PanopticPoolV4_NativeETHAndNonZeroHooks() public {
        address fakeCt0 = makeAddr("ct0");
        address fakeCt1 = makeAddr("ct1");
        address fakeHooks = makeAddr("hooks");
        int24 extremeTickSpacing = 32767;
        uint24 extremeFee = 1_000_000;
        uint64 poolId = (uint64(uint16(uint24(extremeTickSpacing))) << 48) | uint64(0xdeadbeef1234);

        PoolKey memory nativeKey = PoolKey(
            Currency.wrap(address(0)), // native ETH
            Currency.wrap(address(token1)),
            extremeFee,
            extremeTickSpacing,
            IHooks(fakeHooks)
        );

        PanopticPoolV2 ppV4 = PanopticPoolV2(
            address(
                new BeaconProxyWithImmutableArgs(
                    address(poolV4Beacon),
                    abi.encodePacked(
                        fakeCt0,
                        fakeCt1,
                        address(riskEngine),
                        address(manager),
                        poolId,
                        abi.encode(nativeKey)
                    )
                )
            )
        );

        assertEq(address(ppV4.collateralToken0()), fakeCt0);
        assertEq(address(ppV4.collateralToken1()), fakeCt1);
        assertEq(address(ppV4.riskEngine()), address(riskEngine));
        assertEq(ppV4.poolManager(), address(manager));
        assertEq(ppV4.poolId(), poolId);
        assertEq(ppV4.tickSpacing(), extremeTickSpacing);
        assertEq(ppV4.poolKey().length, 160, "V4 poolKey must be exactly 160 bytes");
        assertEq(ppV4.poolKey(), abi.encode(nativeKey));
    }

    /*//////////////////////////////////////////////////////////////
                        2. CONSTRUCTOR GUARDRAILS
    //////////////////////////////////////////////////////////////*/

    function test_Guardrails_InvalidArgsLengthReverts() public {
        vm.expectRevert(Errors.LengthMismatch.selector);
        new BeaconProxyWithImmutableArgs(address(poolV4Beacon), "");

        bytes memory tooLong = new bytes(255);
        vm.expectRevert(Errors.LengthMismatch.selector);
        new BeaconProxyWithImmutableArgs(address(poolV4Beacon), tooLong);
    }

    function test_Guardrails_ZeroOrNonContractBeaconReverts() public {
        bytes memory validArgs = new bytes(120);

        vm.expectRevert();
        new BeaconProxyWithImmutableArgs(address(0), validArgs);

        address eoa = makeAddr("eoa");
        vm.expectRevert();
        new BeaconProxyWithImmutableArgs(eoa, validArgs);
    }

    function test_Guardrails_FactoryZeroBeaconReverts() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(0),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        vm.expectRevert(Errors.ZeroAddress.selector);
        new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(poolV4Beacon),
            address(0),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        // Collateral beacon in the pool slot (missing SFPM()) must revert
        vm.expectRevert(Errors.NotPanopticPool.selector);
        new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(collateralBeacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        // V3 pool beacon passed to V4 factory (mismatched SFPM()) must revert
        SemiFungiblePositionManagerV3 sfpmV3 = new SemiFungiblePositionManagerV3(
            IUniswapV3Factory(address(new MockV3FactoryForCEI())),
            10 ** 13,
            0
        );
        PanopticBeacon v3PoolBeacon = new PanopticBeacon(
            address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV3)))),
            beaconOwner
        );
        vm.expectRevert(Errors.NotPanopticPool.selector);
        new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(v3PoolBeacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        // V4 pool beacon passed to V3 factory (mismatched SFPM()) must revert
        IUniswapV3Factory mockV3Fac = IUniswapV3Factory(address(new MockV3FactoryForCEI()));
        vm.expectRevert(Errors.NotPanopticPool.selector);
        new PanopticFactoryV3(
            sfpmV3,
            mockV3Fac,
            address(poolV4Beacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        // Pool beacon in the collateral beacon slot must revert
        vm.expectRevert(Errors.NotPanopticPool.selector);
        new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(poolV4Beacon),
            address(poolV4Beacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        // EOA / non-contract PoolManager or UniswapV3Factory must revert
        address eoaManager = makeAddr("eoaManager");
        vm.expectRevert(Errors.ZeroAddress.selector);
        new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(eoaManager),
            address(poolV4Beacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );
    }

    function test_Guardrails_ShortCalldataCannotForgeSelectorFromArgs() public {
        // 1) Positive & negative control with a harmless fallback that succeeds whenever reached
        UpgradeableBeacon harmlessBeacon = new UpgradeableBeacon(
            address(new HarmlessFallbackImpl()),
            beaconOwner
        );
        address harmlessProxy = address(
            new BeaconProxyWithImmutableArgs(address(harmlessBeacon), new bytes(32))
        );
        (bool h0, ) = harmlessProxy.call("");
        (bool h1, ) = harmlessProxy.call(hex"12");
        (bool h2, ) = harmlessProxy.call(hex"1234");
        (bool h3, ) = harmlessProxy.call(hex"123456");
        (bool h4, ) = harmlessProxy.call(hex"12345678");
        assertFalse(h0, "0-byte call must revert before reaching fallback");
        assertFalse(h1, "1-byte call must revert before reaching fallback");
        assertFalse(h2, "2-byte call must revert before reaching fallback");
        assertFalse(h3, "3-byte call must revert before reaching fallback");
        assertTrue(h4, "4-byte positive control must reach fallback and succeed");

        // 2) Craft a fake panopticPool address whose leading 4 bytes match CollateralTrackerV2.initialize.selector
        address selectorPool = address(
            uint160(uint256(bytes32(CollateralTrackerV2.initialize.selector)) >> 96)
        );
        address ctProxy = address(
            new BeaconProxyWithImmutableArgs(
                address(collateralBeacon),
                abi.encodePacked(
                    selectorPool,
                    true,
                    address(token0),
                    address(token0),
                    address(token1),
                    address(riskEngine),
                    address(manager),
                    uint24(500)
                )
            )
        );

        // Empty (0-byte) and 1..3-byte calls must revert rather than executing initialize() via args
        (bool ok0, ) = ctProxy.call("");
        assertFalse(ok0, "0-byte calldata must revert");
        (bool ok3, ) = ctProxy.call(hex"123456");
        assertFalse(ok3, "3-byte calldata must revert");

        // Verify initialize() was NOT executed (still succeeds when called properly)
        CollateralTrackerV2(ctProxy).initialize();
    }

    function test_Guardrails_PlainETHTransferReverts() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok, ) = address(pp).call{value: 1 ether}("");
        assertFalse(ok, "plain ETH transfer with empty calldata must revert");
    }

    /*//////////////////////////////////////////////////////////////
                        3. ERC-1967 BEACON SLOT
    //////////////////////////////////////////////////////////////*/

    function test_ERC1967BeaconSlot_V4PoolAndTrackers() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();

        assertEq(
            vm.load(address(pp), ERC1967_BEACON_SLOT),
            bytes32(uint256(uint160(address(poolV4Beacon))))
        );
        assertEq(
            vm.load(address(ct0), ERC1967_BEACON_SLOT),
            bytes32(uint256(uint160(address(collateralBeacon))))
        );
        assertEq(
            vm.load(address(ct1), ERC1967_BEACON_SLOT),
            bytes32(uint256(uint160(address(collateralBeacon))))
        );
    }

    /*//////////////////////////////////////////////////////////////
                       4. MULTICALL RE-ENTRY TEST
    //////////////////////////////////////////////////////////////*/

    function test_MulticallReEntry_V4() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();

        _fundAndDeposit(alice, ct0, ct1, 100 ether);

        TokenId tokenId = TokenId.wrap(0).addPoolId(pp.poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);

        TokenId[] memory posList = new TokenId[](1);
        posList[0] = tokenId;
        uint128[] memory posSizes = new uint128[](1);
        posSizes[0] = 1 ether;
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            PanopticPoolV2.dispatch,
            (posList, posList, posSizes, tickLimits, false, 0)
        );
        calls[1] = abi.encodeCall(PanopticPoolV2.assertMinCollateralValues, (0, 0));

        vm.prank(alice);
        pp.multicall(calls);

        (, , PositionBalance[] memory posBalances, , ) = pp.getFullPositionsData(
            alice,
            false,
            posList
        );
        assertEq(posBalances[0].positionSize(), 1 ether, "position must be minted via multicall");
        assertEq(address(pp.collateralToken0()), address(ct0));
        assertEq(address(pp.collateralToken1()), address(ct1));
    }

    /*//////////////////////////////////////////////////////////////
                  5. LIVE UPGRADE END-TO-END (V4 + NATIVE ETH)
    //////////////////////////////////////////////////////////////*/

    function test_LiveUpgrade_V4_PreservesStateAndUpgradesLogic() public {
        // Use a native-ETH pool (currency0 = address(0)) to also exercise payable fallback
        PoolKey memory nativeKey = PoolKey(
            Currency.wrap(address(0)),
            Currency.wrap(address(token1)),
            500,
            TICK_SPACING,
            IHooks(address(0))
        );
        manager.initialize(nativeKey, SQRT_PRICE_1_1);

        uint256 gasBeforeDeploy = gasleft();
        PanopticPoolV2 pp = factoryV4.deployNewPool(nativeKey, IRiskEngine(address(riskEngine)), 0);
        uint256 deployGas = gasBeforeDeploy - gasleft();
        emit log_named_uint("V4 deployNewPool gas (beacon proxy)", deployGas);

        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();

        // Deposit native ETH + ERC20
        vm.deal(alice, 200 ether);
        token1.mint(alice, 200 ether);
        vm.startPrank(alice);
        {
            uint256 gasBeforeDeposit = gasleft();
            ct0.deposit{value: 100 ether}(100 ether, alice);
            emit log_named_uint(
                "V4 native ETH deposit gas (beacon proxy)",
                gasBeforeDeposit - gasleft()
            );
        }

        token1.approve(address(ct1), type(uint256).max);
        ct1.deposit(100 ether, alice);

        // Mint an option position
        TokenId tokenId = TokenId.wrap(0).addPoolId(pp.poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);
        TokenId[] memory posList = new TokenId[](1);
        posList[0] = tokenId;
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
        {
            uint128[] memory posSizes = new uint128[](1);
            posSizes[0] = 1 ether;
            uint256 gasBeforeDispatch = gasleft();
            pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
            emit log_named_uint(
                "V4 dispatch mint gas (beacon proxy)",
                gasBeforeDispatch - gasleft()
            );
        }
        vm.stopPrank();

        // Snapshot pre-upgrade state
        uint256 shares0Before = ct0.balanceOf(alice);
        uint256 shares1Before = ct1.balanceOf(alice);
        uint256 posBeforeRaw;
        {
            (, , PositionBalance[] memory posBefore, , ) = pp.getFullPositionsData(
                alice,
                false,
                posList
            );
            assertEq(posBefore[0].positionSize(), 1 ether);
            posBeforeRaw = PositionBalance.unwrap(posBefore[0]);
        }
        bytes32 oracleBefore = vm.load(address(pp), bytes32(uint256(0)));

        // Non-owner cannot upgrade either beacon + owner upgrades both beacons
        {
            address newPoolImpl = address(
                new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
            );
            address newCtImpl = address(new CollateralTrackerV2Upgraded());

            vm.prank(attacker);
            vm.expectRevert(
                abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker)
            );
            poolV4Beacon.upgradeTo(newPoolImpl);

            vm.prank(attacker);
            vm.expectRevert(
                abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker)
            );
            collateralBeacon.upgradeTo(newCtImpl);

            vm.startPrank(beaconOwner);
            poolV4Beacon.upgradeTo(newPoolImpl);
            collateralBeacon.upgradeTo(newCtImpl);
            vm.stopPrank();
        }

        // Verify upgraded logic is active
        assertEq(PanopticPoolV2Upgraded(address(pp)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct0)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct1)).version(), 2);

        // Verify all storage and CWIA immutable args are 100% intact
        assertEq(ct0.balanceOf(alice), shares0Before);
        assertEq(ct1.balanceOf(alice), shares1Before);
        assertEq(vm.load(address(pp), bytes32(uint256(0))), oracleBefore);
        {
            (, , PositionBalance[] memory posAfter, , ) = pp.getFullPositionsData(
                alice,
                false,
                posList
            );
            assertEq(PositionBalance.unwrap(posAfter[0]), posBeforeRaw);
        }
        assertEq(address(pp.collateralToken0()), address(ct0));
        assertEq(address(pp.collateralToken1()), address(ct1));
        assertEq(pp.poolKey(), abi.encode(nativeKey));

        // Verify post-upgrade burn + withdraw succeed
        vm.startPrank(alice);
        {
            TokenId[] memory emptyFinal = new TokenId[](0);
            uint128[] memory zeroSizes = new uint128[](1);
            zeroSizes[0] = 0;
            pp.dispatch(posList, emptyFinal, zeroSizes, tickLimits, false, 0);
            assertEq(pp.numberOfLegs(alice), 0);

            uint256 ethBefore = alice.balance;
            ct0.withdraw(10 ether, alice, alice);
            assertEq(alice.balance, ethBefore + 10 ether);
        }
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                      6. CREATE3 VANITY MINING PARITY
    //////////////////////////////////////////////////////////////*/

    function test_CREATE3VanityMiningParity_V4() public {
        (uint96 bestSalt, uint256 highestRarity) = factoryV4.minePoolAddress(
            alice,
            poolKey,
            address(riskEngine),
            0,
            256,
            2
        );
        assertGe(highestRarity, 1);

        bytes32 salt32 = bytes32(
            abi.encodePacked(
                uint80(uint160(alice) >> 80),
                uint40(uint256(PoolId.unwrap(poolKey.toId())) >> 120),
                uint40(uint160(address(riskEngine)) >> 120),
                bestSalt
            )
        );

        address predictedSolady = CREATE3.getDeployed(salt32, address(factoryV4));

        // Verify parity with ClonesWithImmutableArgs.addressOfClone3
        CWIAAddressHelper helper = new CWIAAddressHelper();
        // Compare both formulas directly from the same deployer (`helper`)
        assertEq(
            helper.addressOfClone3(salt32),
            CREATE3.getDeployed(salt32, address(helper)),
            "Solady CREATE3 must match CWIA addressOfClone3"
        );

        vm.prank(alice);
        PanopticPoolV2 deployed = factoryV4.deployNewPool(
            poolKey,
            IRiskEngine(address(riskEngine)),
            bestSalt
        );
        assertEq(address(deployed), predictedSolady, "deployed pool must match predicted CREATE3");
    }

    /*//////////////////////////////////////////////////////////////
                    7. LIVE UPGRADE & MULTICALL (V3 FORK)
    //////////////////////////////////////////////////////////////*/

    function test_V3_EndToEnd_BeaconUpgrade_Multicall_And_CREATE3() public {
        // Only run when a mainnet fork is active (V3 factory has code)
        if (address(V3_FACTORY).code.length == 0) return;

        SemiFungiblePositionManagerV3 sfpmV3 = new SemiFungiblePositionManagerV3(
            V3_FACTORY,
            10 ** 13,
            0
        );
        UpgradeableBeacon poolV3Beacon = new UpgradeableBeacon(
            address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV3)))),
            beaconOwner
        );
        PanopticFactoryV3 factoryV3 = new PanopticFactoryV3(
            sfpmV3,
            V3_FACTORY,
            address(poolV3Beacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        address t0 = USDC_WETH_5.token0();
        address t1 = USDC_WETH_5.token1();
        uint24 fee = USDC_WETH_5.fee();

        (uint96 bestSalt, ) = factoryV3.minePoolAddress(
            alice,
            address(USDC_WETH_5),
            address(riskEngine),
            0,
            64,
            1
        );
        bytes32 salt32 = bytes32(
            abi.encodePacked(
                uint80(uint160(alice) >> 80),
                uint40(uint160(address(USDC_WETH_5)) >> 120),
                uint40(uint160(address(riskEngine)) >> 120),
                bestSalt
            )
        );
        address predicted = CREATE3.getDeployed(salt32, address(factoryV3));

        vm.prank(alice);
        PanopticPoolV2 ppV3 = factoryV3.deployNewPool(
            t0,
            t1,
            fee,
            IRiskEngine(address(riskEngine)),
            bestSalt
        );
        assertEq(address(ppV3), predicted);
        assertEq(
            vm.load(address(ppV3), ERC1967_BEACON_SLOT),
            bytes32(uint256(uint160(address(poolV3Beacon))))
        );
        assertEq(ppV3.poolKey().length, 32);
        assertEq(ppV3.poolKey(), abi.encode(USDC_WETH_5));

        // Deposit & multicall mint on V3
        {
            CollateralTrackerV2 ct0 = ppV3.collateralToken0();
            CollateralTrackerV2 ct1 = ppV3.collateralToken1();
            deal(t0, alice, 1_000_000e6);
            deal(t1, alice, 100 ether);
            vm.startPrank(alice);
            IERC20Partial(t0).approve(address(ct0), type(uint256).max);
            IERC20Partial(t1).approve(address(ct1), type(uint256).max);
            ct0.deposit(500_000e6, alice);
            ct1.deposit(50 ether, alice);
            vm.stopPrank();
        }

        TokenId[] memory posList = new TokenId[](1);
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
        {
            (, int24 currentTick, , , , , ) = USDC_WETH_5.slot0();
            int24 ts = ppV3.tickSpacing();
            int24 strike = (currentTick / ts) * ts;
            posList[0] = TokenId.wrap(0).addPoolId(ppV3.poolId()).addLeg(
                0,
                1,
                0,
                0,
                0,
                0,
                strike,
                2
            );
            uint128[] memory posSizes = new uint128[](1);
            posSizes[0] = 1e6;

            bytes[] memory calls = new bytes[](2);
            calls[0] = abi.encodeCall(
                PanopticPoolV2.dispatch,
                (posList, posList, posSizes, tickLimits, false, 0)
            );
            calls[1] = abi.encodeCall(PanopticPoolV2.assertMinCollateralValues, (0, 0));
            vm.prank(alice);
            ppV3.multicall(calls);
        }

        uint256 posBeforeRaw;
        {
            (, , PositionBalance[] memory posBefore, , ) = ppV3.getFullPositionsData(
                alice,
                false,
                posList
            );
            assertEq(posBefore[0].positionSize(), 1e6);
            posBeforeRaw = PositionBalance.unwrap(posBefore[0]);
        }

        // Upgrade V3 pool beacon
        address newPoolV3Impl = address(
            new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV3)))
        );
        vm.prank(beaconOwner);
        poolV3Beacon.upgradeTo(newPoolV3Impl);

        assertEq(PanopticPoolV2Upgraded(address(ppV3)).version(), 2);
        {
            (, , PositionBalance[] memory posAfter, , ) = ppV3.getFullPositionsData(
                alice,
                false,
                posList
            );
            assertEq(PositionBalance.unwrap(posAfter[0]), posBeforeRaw);
        }

        // Burn post-upgrade
        vm.startPrank(alice);
        TokenId[] memory emptyFinal = new TokenId[](0);
        uint128[] memory zeroSizes = new uint128[](1);
        zeroSizes[0] = 0;
        ppV3.dispatch(posList, emptyFinal, zeroSizes, tickLimits, false, 0);
        assertEq(ppV3.numberOfLegs(alice), 0);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
              8. TIMELOCK CONTROLLER ATOMIC BATCH UPGRADE
    //////////////////////////////////////////////////////////////*/

    function test_TimelockController_AtomicBatchUpgrade_And_Cancel() public {
        TimelockController timelock;
        {
            address[] memory proposers = new address[](1);
            proposers[0] = beaconOwner;
            address[] memory executors = new address[](1);
            executors[0] = address(0); // open execution once delay elapses
            timelock = new TimelockController(7 days, proposers, executors, address(0));
        }

        // Transfer both beacons' ownership to the TimelockController
        vm.startPrank(beaconOwner);
        poolV4Beacon.transferOwnership(address(timelock));
        collateralBeacon.transferOwnership(address(timelock));
        vm.stopPrank();

        assertEq(poolV4Beacon.owner(), address(timelock));
        assertEq(collateralBeacon.owner(), address(timelock));

        // Deploy pool, deposit collateral, and mint an active position
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();
        _fundAndDeposit(alice, ct0, ct1, 100 ether);

        TokenId[] memory posList = new TokenId[](1);
        posList[0] = TokenId.wrap(0).addPoolId(pp.poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
        {
            uint128[] memory posSizes = new uint128[](1);
            posSizes[0] = 1 ether;
            vm.prank(alice);
            pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
        }

        uint256 shares0Before = ct0.balanceOf(alice);
        address newPoolImpl = address(
            new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address newCtImpl = address(new CollateralTrackerV2Upgraded());

        // Direct upgradeTo by former owner or attacker must revert
        vm.prank(beaconOwner);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, beaconOwner)
        );
        poolV4Beacon.upgradeTo(newPoolImpl);

        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker)
        );
        collateralBeacon.upgradeTo(newCtImpl);

        // Schedule, test early-execution revert, cancel, re-schedule, and execute atomic batch
        {
            address[] memory targets = new address[](2);
            targets[0] = address(poolV4Beacon);
            targets[1] = address(collateralBeacon);
            uint256[] memory values = new uint256[](2);
            bytes[] memory payloads = new bytes[](2);
            payloads[0] = abi.encodeCall(UpgradeableBeacon.upgradeTo, (newPoolImpl));
            payloads[1] = abi.encodeCall(UpgradeableBeacon.upgradeTo, (newCtImpl));

            // Non-proposer cannot schedule
            vm.prank(attacker);
            vm.expectRevert();
            timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("v2"), 7 days);

            // Proposer schedules atomic batch with 7-day delay
            bytes32 salt1 = bytes32("v2-upgrade-cancel");
            vm.prank(beaconOwner);
            timelock.scheduleBatch(targets, values, payloads, bytes32(0), salt1, 7 days);

            // Executing before delay elapses must revert
            vm.warp(block.timestamp + 7 days - 1);
            vm.expectRevert();
            timelock.executeBatch(targets, values, payloads, bytes32(0), salt1);

            // Proposer cancels the queued batch; execution after delay must still revert
            bytes32 opId = timelock.hashOperationBatch(
                targets,
                values,
                payloads,
                bytes32(0),
                salt1
            );
            vm.prank(beaconOwner);
            timelock.cancel(opId);
            vm.warp(block.timestamp + 2);
            vm.expectRevert();
            timelock.executeBatch(targets, values, payloads, bytes32(0), salt1);

            // Re-schedule with a fresh salt, wait full 7-day delay, and execute from an unprivileged address
            bytes32 salt2 = bytes32("v2-upgrade-exec");
            vm.prank(beaconOwner);
            timelock.scheduleBatch(targets, values, payloads, bytes32(0), salt2, 7 days);

            vm.warp(block.timestamp + 7 days);
            vm.prank(alice);
            timelock.executeBatch(targets, values, payloads, bytes32(0), salt2);
        }

        // Verify both beacons and all live proxies upgraded atomically with state intact
        assertEq(poolV4Beacon.implementation(), newPoolImpl);
        assertEq(collateralBeacon.implementation(), newCtImpl);
        assertEq(PanopticPoolV2Upgraded(address(pp)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct0)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct1)).version(), 2);
        assertEq(ct0.balanceOf(alice), shares0Before);

        // Verify post-upgrade burn succeeds
        vm.prank(alice);
        pp.dispatch(posList, new TokenId[](0), new uint128[](1), tickLimits, false, 0);
        assertEq(pp.numberOfLegs(alice), 0);
    }

    /*//////////////////////////////////////////////////////////////
              9. FACTORY CEI & INIT-ORDER REENTRANCY GUARD
    //////////////////////////////////////////////////////////////*/

    function test_FactoryCEI_MaliciousTokenApproveReentrancyBlocked() public {
        ReentrantApproveToken evil = new ReentrantApproveToken();
        ERC20S other = new ERC20S("Other", "OTH", 18);
        (address t0, address t1) = address(evil) < address(other)
            ? (address(evil), address(other))
            : (address(other), address(evil));

        MockV3FactoryForCEI mockV3Factory = new MockV3FactoryForCEI();
        MockV3PoolForCEI mockV3Pool = new MockV3PoolForCEI(t0, t1, 500, TICK_SPACING);
        mockV3Factory.setPool(address(mockV3Pool));

        SemiFungiblePositionManagerV3 sfpmV3 = new SemiFungiblePositionManagerV3(
            IUniswapV3Factory(address(mockV3Factory)),
            10 ** 13,
            0
        );
        UpgradeableBeacon poolV3Beacon = new UpgradeableBeacon(
            address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV3)))),
            beaconOwner
        );
        PanopticFactoryV3 factoryV3 = new PanopticFactoryV3(
            sfpmV3,
            IUniswapV3Factory(address(mockV3Factory)),
            address(poolV3Beacon),
            address(collateralBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        evil.arm(
            factoryV3,
            t0,
            t1,
            500,
            IUniswapV3Pool(address(mockV3Pool)),
            IRiskEngine(address(riskEngine))
        );

        PanopticPoolV2 pp = factoryV3.deployNewPool(
            t0,
            t1,
            500,
            IRiskEngine(address(riskEngine)),
            0
        );

        assertTrue(evil.approveCalled(), "approve callback must have fired");
        assertTrue(evil.reenterDeployReverted(), "reentrant deployNewPool must revert");
        assertTrue(evil.reenterTrackerInitReverted(), "tracker must already be initialized");
        assertEq(
            address(
                factoryV3.getPanopticPool(
                    IUniswapV3Pool(address(mockV3Pool)),
                    IRiskEngine(address(riskEngine))
                )
            ),
            address(pp)
        );
    }

    /*//////////////////////////////////////////////////////////////
                10. GAS COMPARISON: CWIA CLONE VS BEACON PROXY
    //////////////////////////////////////////////////////////////*/

    function test_GasComparison_CWIA_vs_BeaconProxy() public {
        // Snapshot clean fixture so both CWIA and BeaconProxy execute from identical cold/unmutated state
        uint256 baseSnap = vm.snapshotState();

        LegacyCWIADeployer legacy = new LegacyCWIADeployer();
        (PanopticPoolV2 cwiaPool, CollateralTrackerV2 cwiaCt0, CollateralTrackerV2 cwiaCt1) = legacy
            .deployCWIAPool(
                poolV4Beacon.implementation(),
                collateralBeacon.implementation(),
                sfpmV4,
                IPoolManager(address(manager)),
                poolKey,
                IRiskEngine(address(riskEngine)),
                bytes32("cwia-gas-bench")
            );
        uint256[4] memory cwiaGas = _benchmarkFlows(alice, cwiaPool, cwiaCt0, cwiaCt1);

        // Restore identical fresh state before measuring beacon proxy with the same user & amounts
        vm.revertToState(baseSnap);
        PanopticPoolV2 beaconPool = factoryV4.deployNewPool(
            poolKey,
            IRiskEngine(address(riskEngine)),
            0
        );
        uint256[4] memory beaconGas = _benchmarkFlows(
            alice,
            beaconPool,
            beaconPool.collateralToken0(),
            beaconPool.collateralToken1()
        );

        emit log_named_uint("CWIA   deposit  gas", cwiaGas[0]);
        emit log_named_uint("Beacon deposit  gas", beaconGas[0]);
        emit log_named_int("Delta  deposit  gas", int256(beaconGas[0]) - int256(cwiaGas[0]));

        emit log_named_uint("CWIA   mint     gas", cwiaGas[1]);
        emit log_named_uint("Beacon mint     gas", beaconGas[1]);
        emit log_named_int("Delta  mint     gas", int256(beaconGas[1]) - int256(cwiaGas[1]));

        emit log_named_uint("CWIA   burn     gas", cwiaGas[2]);
        emit log_named_uint("Beacon burn     gas", beaconGas[2]);
        emit log_named_int("Delta  burn     gas", int256(beaconGas[2]) - int256(cwiaGas[2]));

        emit log_named_uint("CWIA   withdraw gas", cwiaGas[3]);
        emit log_named_uint("Beacon withdraw gas", beaconGas[3]);
        emit log_named_int("Delta  withdraw gas", int256(beaconGas[3]) - int256(cwiaGas[3]));
    }

    function _benchmarkFlows(
        address user,
        PanopticPoolV2 pp,
        CollateralTrackerV2 ct0,
        CollateralTrackerV2 ct1
    ) internal returns (uint256[4] memory g) {
        token0.mint(user, 200 ether);
        token1.mint(user, 200 ether);
        vm.startPrank(user);
        token0.approve(address(ct0), type(uint256).max);
        token1.approve(address(ct1), type(uint256).max);

        uint256 before = gasleft();
        ct0.deposit(100 ether, user);
        g[0] = before - gasleft();
        ct1.deposit(100 ether, user);

        TokenId[] memory posList = new TokenId[](1);
        posList[0] = TokenId.wrap(0).addPoolId(pp.poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);
        uint128[] memory posSizes = new uint128[](1);
        posSizes[0] = 1 ether;
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];

        before = gasleft();
        pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
        g[1] = before - gasleft();

        before = gasleft();
        pp.dispatch(posList, new TokenId[](0), new uint128[](1), tickLimits, false, 0);
        g[2] = before - gasleft();

        before = gasleft();
        ct0.withdraw(10 ether, user, user);
        g[3] = before - gasleft();
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
      11. MULTI-POSITION INDEPENDENT UPGRADE PARITY (POOL & TRACKER)
    //////////////////////////////////////////////////////////////*/

    function test_MultiPositionUpgradeParity_PoolThenTrackerIndependently() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();
        _fundAndDeposit(alice, ct0, ct1, 500 ether);

        (TokenId[] memory posList, int24[3][] memory tickLimits) = _mintMultiPositions(pp, alice);

        // Advance time & poke oracle so oracle/interest state is non-trivial
        vm.warp(block.timestamp + 1 hours);
        vm.roll(block.number + 300);
        pp.pokeOracle();

        bytes memory snapBefore = _snapshotAccountState(pp, ct0, ct1, alice, posList);
        assertEq(pp.numberOfLegs(alice), 4);

        // 1) Upgrade ONLY PanopticPool beacon
        address newPoolImpl = address(
            new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        vm.prank(beaconOwner);
        poolV4Beacon.upgradeTo(newPoolImpl);

        assertEq(PanopticPoolV2Upgraded(address(pp)).version(), 2);
        assertEq(
            _snapshotAccountState(pp, ct0, ct1, alice, posList),
            snapBefore,
            "state must be byte-for-byte identical after pool-only upgrade"
        );

        // 2) Upgrade ONLY CollateralTracker beacon
        address newCtImpl = address(new CollateralTrackerV2Upgraded());
        vm.prank(beaconOwner);
        collateralBeacon.upgradeTo(newCtImpl);

        assertEq(CollateralTrackerV2Upgraded(address(ct0)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct1)).version(), 2);
        assertEq(
            _snapshotAccountState(pp, ct0, ct1, alice, posList),
            snapBefore,
            "state must be byte-for-byte identical after tracker-only upgrade"
        );

        // 3) Close all 3 positions and withdraw collateral cleanly post-upgrade
        vm.startPrank(alice);
        pp.dispatch(posList, new TokenId[](0), new uint128[](3), tickLimits, false, 0);
        assertEq(pp.numberOfLegs(alice), 0);

        uint256 t0Before = token0.balanceOf(alice);
        uint256 t1Before = token1.balanceOf(alice);
        ct0.withdraw(50 ether, alice, alice);
        ct1.withdraw(50 ether, alice, alice);
        assertEq(token0.balanceOf(alice), t0Before + 50 ether);
        assertEq(token1.balanceOf(alice), t1Before + 50 ether);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
       12. BRICKED UPGRADE LOCKS POOL -> FOLLOW-UP UPGRADE RECOVERS
    //////////////////////////////////////////////////////////////*/

    function test_BadUpgradeBricksSystem_FollowUpUpgradeRecovers() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();
        _fundAndDeposit(alice, ct0, ct1, 200 ether);

        uint64 pid = pp.poolId();
        TokenId[] memory posList = new TokenId[](2);
        posList[0] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 0, 0, -100, 4);
        posList[1] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 1, 0, 100, 4);

        int24[3][] memory tickLimits = new int24[3][](2);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(0)];
        tickLimits[1] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(0)];

        {
            uint128[] memory posSizes = new uint128[](2);
            posSizes[0] = 1 ether;
            posSizes[1] = 1 ether;
            vm.prank(alice);
            pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
        }

        bytes memory snapBefore = _snapshotAccountState(pp, ct0, ct1, alice, posList);

        // 1) Bad upgrade bricks PanopticPool beacon -> Alice cannot dispatch or withdraw
        address bricked = address(new BrickedImplementation());
        vm.prank(beaconOwner);
        poolV4Beacon.upgradeTo(bricked);

        vm.startPrank(alice);
        vm.expectRevert(BrickedImplementation.Bricked.selector);
        pp.dispatch(posList, new TokenId[](0), new uint128[](2), tickLimits, false, 0);

        vm.expectRevert(BrickedImplementation.Bricked.selector);
        pp.getFullPositionsData(alice, true, posList);

        // CollateralTracker.withdraw queries panopticPool.numberOfLegs(), so Alice is locked out
        vm.expectRevert(BrickedImplementation.Bricked.selector);
        ct0.withdraw(10 ether, alice, alice);
        vm.stopPrank();

        // 2) Bad upgrade bricks CollateralTracker beacon too -> deposit/withdraw/balanceOf all revert
        vm.prank(beaconOwner);
        collateralBeacon.upgradeTo(bricked);

        vm.startPrank(alice);
        vm.expectRevert(BrickedImplementation.Bricked.selector);
        ct0.balanceOf(alice);

        vm.expectRevert(BrickedImplementation.Bricked.selector);
        ct0.deposit(1 ether, alice);
        vm.stopPrank();

        // 3) Follow-up recovery upgrade restores working implementations on both beacons
        address fixedPoolImpl = address(
            new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address fixedCtImpl = address(new CollateralTrackerV2Upgraded());
        vm.startPrank(beaconOwner);
        poolV4Beacon.upgradeTo(fixedPoolImpl);
        collateralBeacon.upgradeTo(fixedCtImpl);
        vm.stopPrank();

        // State is 100% preserved and Alice can close all positions and withdraw freely
        assertEq(PanopticPoolV2Upgraded(address(pp)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct0)).version(), 2);
        assertEq(
            _snapshotAccountState(pp, ct0, ct1, alice, posList),
            snapBefore,
            "state must be fully preserved after recovery from bricked upgrade"
        );

        vm.startPrank(alice);
        pp.dispatch(posList, new TokenId[](0), new uint128[](2), tickLimits, false, 0);
        assertEq(pp.numberOfLegs(alice), 0);

        uint256 t0Before = token0.balanceOf(alice);
        ct0.withdraw(50 ether, alice, alice);
        assertEq(token0.balanceOf(alice), t0Before + 50 ether);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
      13. RUNTIME EIP-170 CHECK ON BEACON & UPGRADED IMPLEMENTATIONS
    //////////////////////////////////////////////////////////////*/

    function test_EIP170_RuntimeSizeLimit_AllBeaconAndUpgradedContracts() public {
        uint256 eip170 = 24_576;

        // Deploy real PanopticTimelock + PanopticBeacons
        address[] memory proposers = new address[](1);
        proposers[0] = beaconOwner;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        PanopticTimelock timelock = new PanopticTimelock(7 days, proposers, executors, address(0));

        address poolImplV1 = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address poolImplV2 = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address ctImplV1 = address(new CollateralTrackerV2());
        address ctImplV2 = address(new CollateralTrackerV2Upgraded());

        PanopticBeacon poolBeacon = new PanopticBeacon(poolImplV1, address(timelock));
        PanopticBeacon ctBeacon = new PanopticBeacon(ctImplV1, address(timelock));
        PanopticFactoryV4 fac = new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(poolBeacon),
            address(ctBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );
        PanopticPoolV2 pp = fac.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);

        assertLe(poolImplV1.code.length, eip170, "PanopticPoolV2 v1 exceeds EIP-170");
        assertLe(poolImplV2.code.length, eip170, "PanopticPoolV2 upgraded impl exceeds EIP-170");
        assertLe(ctImplV1.code.length, eip170, "CollateralTrackerV2 v1 exceeds EIP-170");
        assertLe(ctImplV2.code.length, eip170, "CollateralTrackerV2Upgraded exceeds EIP-170");
        assertLe(address(poolBeacon).code.length, eip170, "PanopticBeacon exceeds EIP-170");
        assertLe(address(timelock).code.length, eip170, "PanopticTimelock exceeds EIP-170");
        assertLe(address(fac).code.length, eip170, "PanopticFactoryV4 exceeds EIP-170");
        assertLe(address(pp).code.length, eip170, "BeaconProxyWithImmutableArgs exceeds EIP-170");
        assertLe(
            address(pp.collateralToken0()).code.length,
            eip170,
            "CollateralTracker proxy exceeds EIP-170"
        );
    }

    /*//////////////////////////////////////////////////////////////
      14. PANOPTIC BEACON SECURITY: CODEHASH, SFPM, MARKER & 2-STEP
    //////////////////////////////////////////////////////////////*/

    function test_PanopticBeacon_Security_Codehash_SFPM_TrackerMarker_Ownable2Step() public {
        address poolV4Impl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address ctImpl = address(new CollateralTrackerV2());

        // Deploy a distinct SFPM (simulating V3 SFPM)
        SemiFungiblePositionManagerV3 sfpmV3 = new SemiFungiblePositionManagerV3(
            IUniswapV3Factory(address(new MockV3FactoryForCEI())),
            10 ** 13,
            0
        );
        address poolV3Impl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV3)))
        );
        address bricked = address(new BrickedImplementation());

        // Constructor rejects arbitrary / bricked contract
        vm.expectRevert(
            abi.encodeWithSelector(PanopticBeacon.BeaconInvalidCollateralTracker.selector, bricked)
        );
        new PanopticBeacon(bricked, beaconOwner);

        PanopticBeacon poolBeacon = new PanopticBeacon(poolV4Impl, beaconOwner);
        PanopticBeacon ctBeacon = new PanopticBeacon(ctImpl, beaconOwner);
        assertEq(poolBeacon.EXPECTED_SFPM(), address(sfpmV4));
        assertEq(ctBeacon.EXPECTED_SFPM(), address(0));

        // 1) Raw upgradeTo(address) is disabled
        address newPoolV4Impl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        vm.prank(beaconOwner);
        vm.expectRevert(PanopticBeacon.UseUpgradeToWithCodehash.selector);
        poolBeacon.upgradeTo(newPoolV4Impl);

        // 2) Codehash validation: zero, wrong hash, empty address all revert
        vm.startPrank(beaconOwner);
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconCodehashMismatch.selector,
                newPoolV4Impl,
                bytes32(0),
                newPoolV4Impl.codehash
            )
        );
        poolBeacon.upgradeToWithCodehash(newPoolV4Impl, bytes32(0));

        bytes32 wrongHash = keccak256("wrong");
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconCodehashMismatch.selector,
                newPoolV4Impl,
                wrongHash,
                newPoolV4Impl.codehash
            )
        );
        poolBeacon.upgradeToWithCodehash(newPoolV4Impl, wrongHash);

        address emptyAddr = makeAddr("emptyCreate3Slot");
        vm.expectRevert(
            abi.encodeWithSelector(
                UpgradeableBeacon.BeaconInvalidImplementation.selector,
                emptyAddr
            )
        );
        poolBeacon.upgradeToWithCodehash(emptyAddr, keccak256("anything"));

        // 3) Pool beacon rejects V3 pool impl (SFPM mismatch!), CollateralTracker, and arbitrary contract
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconSFPMMismatch.selector,
                poolV3Impl,
                address(sfpmV4),
                address(sfpmV3)
            )
        );
        poolBeacon.upgradeToWithCodehash(poolV3Impl, poolV3Impl.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconSFPMMismatch.selector,
                ctImpl,
                address(sfpmV4),
                address(0)
            )
        );
        poolBeacon.upgradeToWithCodehash(ctImpl, ctImpl.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconSFPMMismatch.selector,
                bricked,
                address(sfpmV4),
                address(0)
            )
        );
        poolBeacon.upgradeToWithCodehash(bricked, bricked.codehash);

        // 4) CollateralTracker beacon rejects PanopticPool impl and arbitrary contract
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                poolV4Impl
            )
        );
        ctBeacon.upgradeToWithCodehash(poolV4Impl, poolV4Impl.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(PanopticBeacon.BeaconInvalidCollateralTracker.selector, bricked)
        );
        ctBeacon.upgradeToWithCodehash(bricked, bricked.codehash);

        // 5) Valid upgrades succeed with exact codehash + matching type
        address newCtImpl = address(new CollateralTrackerV2Upgraded());
        poolBeacon.upgradeToWithCodehash(newPoolV4Impl, newPoolV4Impl.codehash);
        ctBeacon.upgradeToWithCodehash(newCtImpl, newCtImpl.codehash);
        assertEq(poolBeacon.implementation(), newPoolV4Impl);
        assertEq(ctBeacon.implementation(), newCtImpl);

        // 6) Ownable2Step prevents 1-step typo bricking
        address typoAddr = makeAddr("typoOwner");
        address realNewOwner = makeAddr("realNewOwner");
        poolBeacon.transferOwnership(typoAddr);
        assertEq(poolBeacon.owner(), beaconOwner, "owner must not change before acceptOwnership");
        assertEq(poolBeacon.pendingOwner(), typoAddr);

        // Recover from typo by overwriting pendingOwner
        poolBeacon.transferOwnership(realNewOwner);
        assertEq(poolBeacon.pendingOwner(), realNewOwner);
        vm.stopPrank();

        // Non-pending account cannot accept
        vm.prank(typoAddr);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, typoAddr)
        );
        poolBeacon.acceptOwnership();

        // Real new owner accepts
        vm.prank(realNewOwner);
        poolBeacon.acceptOwnership();
        assertEq(poolBeacon.owner(), realNewOwner);
        assertEq(poolBeacon.pendingOwner(), address(0));
    }

    /*//////////////////////////////////////////////////////////////
      15. PANOPTIC TIMELOCK BLOCKS BLIND CREATE3 UPGRADES AT SCHEDULE
    //////////////////////////////////////////////////////////////*/

    function test_PanopticTimelock_RejectsBlindUpgradeAtScheduleTime() public {
        address[] memory proposers = new address[](1);
        proposers[0] = beaconOwner;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        PanopticTimelock timelock = new PanopticTimelock(7 days, proposers, executors, address(0));

        PanopticBeacon poolBeacon = new PanopticBeacon(
            address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))),
            address(timelock)
        );

        // 1) Blind upgrade targeting an empty CREATE3 slot (extcodesize == 0) is rejected at schedule time
        address emptySlot = CREATE3.getDeployed(bytes32("blind-upgrade-slot"), address(this));
        assertEq(emptySlot.code.length, 0);
        bytes32 fakeHash = keccak256("hidden-drain-bytecode");
        bytes memory blindPayload = abi.encodeCall(
            PanopticBeacon.upgradeToWithCodehash,
            (emptySlot, fakeHash)
        );

        vm.prank(beaconOwner);
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticTimelock.BlindUpgradeNotAllowed.selector,
                emptySlot,
                fakeHash,
                emptySlot.codehash
            )
        );
        timelock.schedule(address(poolBeacon), 0, blindPayload, bytes32(0), bytes32(0), 7 days);

        // Also rejected in scheduleBatch
        address[] memory targets = new address[](1);
        targets[0] = address(poolBeacon);
        uint256[] memory values = new uint256[](1);
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = blindPayload;

        vm.prank(beaconOwner);
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticTimelock.BlindUpgradeNotAllowed.selector,
                emptySlot,
                fakeHash,
                emptySlot.codehash
            )
        );
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);

        // 1b) Funded EOA with code.length == 0 and its actual nonzero codehash (keccak256("")) is also rejected
        {
            address fundedEoa = makeAddr("fundedEoaNoCode");
            vm.deal(fundedEoa, 1 ether);
            assertEq(fundedEoa.code.length, 0);
            assertTrue(
                fundedEoa.codehash != bytes32(0),
                "funded EOA has nonzero keccak256('') codehash"
            );
            bytes memory fundedEoaPayload = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (fundedEoa, fundedEoa.codehash)
            );
            vm.prank(beaconOwner);
            vm.expectRevert(
                abi.encodeWithSelector(
                    PanopticTimelock.BlindUpgradeNotAllowed.selector,
                    fundedEoa,
                    fundedEoa.codehash,
                    fundedEoa.codehash
                )
            );
            timelock.schedule(
                address(poolBeacon),
                0,
                fundedEoaPayload,
                bytes32(0),
                bytes32("eoa"),
                7 days
            );
        }

        // 1c) EIP-7702 delegated EOA (0xef0100 || benignImpl) is rejected by PanopticBeacon and PanopticTimelock
        {
            address eip7702Eoa = makeAddr("eip7702DelegatedEoa");
            vm.etch(eip7702Eoa, abi.encodePacked(hex"ef0100", poolBeacon.implementation()));
            assertEq(eip7702Eoa.code.length, 23);

            vm.expectRevert(
                abi.encodeWithSelector(
                    PanopticBeacon.BeaconEIP7702Implementation.selector,
                    eip7702Eoa
                )
            );
            new PanopticBeacon(eip7702Eoa, address(timelock));

            bytes memory eip7702Payload = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (eip7702Eoa, eip7702Eoa.codehash)
            );
            vm.prank(beaconOwner);
            vm.expectRevert(
                abi.encodeWithSelector(
                    PanopticTimelock.BlindUpgradeNotAllowed.selector,
                    eip7702Eoa,
                    eip7702Eoa.codehash,
                    eip7702Eoa.codehash
                )
            );
            timelock.schedule(
                address(poolBeacon),
                0,
                eip7702Payload,
                bytes32(0),
                bytes32("7702"),
                7 days
            );

            vm.prank(address(timelock));
            vm.expectRevert(
                abi.encodeWithSelector(
                    PanopticBeacon.BeaconEIP7702Implementation.selector,
                    eip7702Eoa
                )
            );
            poolBeacon.upgradeToWithCodehash(eip7702Eoa, eip7702Eoa.codehash);
        }

        // 2) Deployed impl with mismatched codehash is also rejected at schedule time
        address deployedImpl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        payloads[0] = abi.encodeCall(
            PanopticBeacon.upgradeToWithCodehash,
            (deployedImpl, fakeHash)
        );
        vm.prank(beaconOwner);
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticTimelock.BlindUpgradeNotAllowed.selector,
                deployedImpl,
                fakeHash,
                deployedImpl.codehash
            )
        );
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);

        // 3) Deployed impl with exact matching codehash succeeds and executes after 7 days
        payloads[0] = abi.encodeCall(
            PanopticBeacon.upgradeToWithCodehash,
            (deployedImpl, deployedImpl.codehash)
        );
        vm.prank(beaconOwner);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);

        vm.warp(block.timestamp + 7 days);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));
        assertEq(poolBeacon.implementation(), deployedImpl);

        // 4) GRACE_PERIOD expiry: a scheduled op past readyTs + 14 days reverts with OperationExpired
        {
            address expiredImpl = address(
                new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
            );
            payloads[0] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (expiredImpl, expiredImpl.codehash)
            );
            bytes32 expSalt = bytes32("expired-op");
            vm.prank(beaconOwner);
            timelock.scheduleBatch(targets, values, payloads, bytes32(0), expSalt, 7 days);

            bytes32 expId = timelock.hashOperationBatch(
                targets,
                values,
                payloads,
                bytes32(0),
                expSalt
            );
            uint256 expiredAt = timelock.getTimestamp(expId) + timelock.GRACE_PERIOD();
            assertFalse(timelock.isOperationExpired(expId));
            vm.warp(expiredAt);
            assertFalse(timelock.isOperationExpired(expId));
            vm.warp(expiredAt + 1);
            assertTrue(timelock.isOperationExpired(expId));
            vm.expectRevert(
                abi.encodeWithSelector(PanopticTimelock.OperationExpired.selector, expId, expiredAt)
            );
            timelock.executeBatch(targets, values, payloads, bytes32(0), expSalt);
        }
    }

    /*//////////////////////////////////////////////////////////////
      16. COORDINATED 3-BEACON ATOMIC TIMELOCK UPGRADE (V3 + V4 + CT)
    //////////////////////////////////////////////////////////////*/

    function test_CoordinatedThreeBeacon_AtomicTimelockUpgrade_V3AndV4() public {
        // Deploy BeaconTimelock FIRST and pass directly as initialOwner of all 3 beacons
        PanopticTimelock timelock;
        {
            address[] memory proposers = new address[](1);
            proposers[0] = beaconOwner;
            address[] memory executors = new address[](1);
            executors[0] = address(0);
            timelock = new PanopticTimelock(7 days, proposers, executors, address(0));
        }

        SemiFungiblePositionManagerV3 sfpmV3;
        PanopticBeacon sharedCtBeacon;
        PanopticBeacon poolV3Beacon;
        PanopticBeacon v4Beacon;
        PanopticPoolV2 ppV3;
        PanopticPoolV2 ppV4;
        {
            MockV3PoolForCEI v3Pool = new MockV3PoolForCEI(
                address(token0),
                address(token1),
                500,
                10
            );
            MockV3FactoryForCEI v3Factory = new MockV3FactoryForCEI();
            v3Factory.setPool(address(v3Pool));
            sfpmV3 = new SemiFungiblePositionManagerV3(
                IUniswapV3Factory(address(v3Factory)),
                10 ** 13,
                0
            );

            sharedCtBeacon = new PanopticBeacon(
                address(new CollateralTrackerV2()),
                address(timelock)
            );
            poolV3Beacon = new PanopticBeacon(
                address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV3)))),
                address(timelock)
            );
            v4Beacon = new PanopticBeacon(
                address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))),
                address(timelock)
            );

            PanopticFactoryV3 facV3 = new PanopticFactoryV3(
                sfpmV3,
                IUniswapV3Factory(address(v3Factory)),
                address(poolV3Beacon),
                address(sharedCtBeacon),
                new bytes32[](0),
                new uint256[][](0),
                new Pointer[][](0)
            );
            PanopticFactoryV4 facV4 = new PanopticFactoryV4(
                sfpmV4,
                IPoolManager(address(manager)),
                address(v4Beacon),
                address(sharedCtBeacon),
                new bytes32[](0),
                new uint256[][](0),
                new Pointer[][](0)
            );

            ppV3 = facV3.deployNewPool(
                address(token0),
                address(token1),
                500,
                IRiskEngine(address(riskEngine)),
                0
            );
            ppV4 = facV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        }

        // Fund & deposit into both V3 and V4 trackers; mint position on V4
        _fundAndDeposit(alice, ppV3.collateralToken0(), ppV3.collateralToken1(), 50 ether);
        _fundAndDeposit(alice, ppV4.collateralToken0(), ppV4.collateralToken1(), 100 ether);

        TokenId[] memory posList = new TokenId[](1);
        posList[0] = TokenId.wrap(0).addPoolId(ppV4.poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
        {
            uint128[] memory posSizes = new uint128[](1);
            posSizes[0] = 1 ether;
            vm.prank(alice);
            ppV4.dispatch(posList, posList, posSizes, tickLimits, false, 0);
        }

        // Atomic 3-beacon upgrade batch
        {
            address newV3Impl = address(
                new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV3)))
            );
            address newV4Impl = address(
                new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
            );
            address newCtImpl = address(new CollateralTrackerV2Upgraded());

            address[] memory targets = new address[](3);
            targets[0] = address(poolV3Beacon);
            targets[1] = address(v4Beacon);
            targets[2] = address(sharedCtBeacon);
            uint256[] memory values = new uint256[](3);
            bytes[] memory payloads = new bytes[](3);
            payloads[0] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newV3Impl, newV3Impl.codehash)
            );
            payloads[1] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newV4Impl, newV4Impl.codehash)
            );
            payloads[2] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newCtImpl, newCtImpl.codehash)
            );

            vm.prank(beaconOwner);
            timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);

            vm.warp(block.timestamp + 7 days);
            timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));
        }

        // Verify V3 pool, V4 pool, and all 4 CollateralTrackers upgraded cleanly without breaking either
        assertEq(PanopticPoolV2Upgraded(address(ppV3)).version(), 2);
        assertEq(PanopticPoolV2Upgraded(address(ppV4)).version(), 2);
        assertEq(address(ppV3.SFPM()), address(sfpmV3));
        assertEq(address(ppV4.SFPM()), address(sfpmV4));
        assertEq(CollateralTrackerV2Upgraded(address(ppV3.collateralToken0())).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ppV3.collateralToken1())).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ppV4.collateralToken0())).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ppV4.collateralToken1())).version(), 2);

        // V3 tracker withdrawal and V4 position burn + withdrawal both succeed post-upgrade
        vm.startPrank(alice);
        ppV3.collateralToken0().withdraw(10 ether, alice, alice);
        ppV4.dispatch(posList, new TokenId[](0), new uint128[](1), tickLimits, false, 0);
        ppV4.collateralToken0().withdraw(10 ether, alice, alice);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
      17. PRE-UPGRADE LAZY INTEREST ACCRUAL AFTER IDLE MULTI-DAY GAP
    //////////////////////////////////////////////////////////////*/

    function test_LazyInterestAccrual_PreUpgradeInAtomicBatch_MultiDayIdle() public {
        PanopticTimelock timelock;
        PanopticBeacon ctBeacon;
        PanopticPoolV2 pp;
        {
            address[] memory proposers = new address[](1);
            proposers[0] = beaconOwner;
            address[] memory executors = new address[](1);
            executors[0] = address(0);
            timelock = new PanopticTimelock(7 days, proposers, executors, address(0));

            ctBeacon = new PanopticBeacon(address(new CollateralTrackerV2()), address(timelock));
            PanopticBeacon poolBeacon = new PanopticBeacon(
                address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))),
                address(timelock)
            );
            PanopticFactoryV4 fac = new PanopticFactoryV4(
                sfpmV4,
                IPoolManager(address(manager)),
                address(poolBeacon),
                address(ctBeacon),
                new bytes32[](0),
                new uint256[][](0),
                new Pointer[][](0)
            );
            pp = fac.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        }

        CollateralTrackerV2 ct0 = pp.collateralToken0();
        CollateralTrackerV2 ct1 = pp.collateralToken1();

        // Alice deposits and mints a short option to create non-zero pool utilization (borrow interest)
        _fundAndDeposit(alice, ct0, ct1, 20 ether);
        TokenId[] memory posList = new TokenId[](1);
        posList[0] = TokenId.wrap(0).addPoolId(pp.poolId()).addLeg(0, 1, 0, 0, 0, 0, -100, 4);
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
        {
            uint128[] memory posSizes = new uint128[](1);
            posSizes[0] = 10 ether;
            vm.prank(alice);
            pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
        }

        uint80 indexBeforeIdle = ct0.borrowIndex();
        uint256 lastTsBeforeIdle = ct0.lastInteractionTimestamp();

        // Schedule atomic batch: [ct0.accrueInterest(), ct1.accrueInterest(), orderVerifier.verify(...), ctBeacon.upgradeToWithCodehash(...)]
        address[] memory targets = new address[](4);
        uint256[] memory values = new uint256[](4);
        bytes[] memory payloads = new bytes[](4);
        {
            address oldCtImpl = ctBeacon.implementation();
            address newCtImpl = address(new CollateralTrackerV2Upgraded());
            PreUpgradeAccrualOrderVerifier verifier = new PreUpgradeAccrualOrderVerifier();
            targets[0] = address(ct0);
            targets[1] = address(ct1);
            targets[2] = address(verifier);
            targets[3] = address(ctBeacon);
            payloads[0] = abi.encodeWithSignature("accrueInterest()");
            payloads[1] = abi.encodeWithSignature("accrueInterest()");
            payloads[2] = abi.encodeCall(
                PreUpgradeAccrualOrderVerifier.verify,
                (ctBeacon, oldCtImpl, ct0, lastTsBeforeIdle, indexBeforeIdle)
            );
            payloads[3] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newCtImpl, newCtImpl.codehash)
            );
        }

        vm.prank(beaconOwner);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);

        // Idle multi-day interval (14 days with zero pool interactions)
        vm.warp(block.timestamp + 14 days);
        assertEq(
            ct0.borrowIndex(),
            indexBeforeIdle,
            "lazy interest must not have accrued before batch executes"
        );

        // Execute atomic batch: accrueInterest runs under old impl, then beacon switches to new impl
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));

        assertEq(CollateralTrackerV2Upgraded(address(ct0)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(ct1)).version(), 2);
        assertGt(
            ct0.lastInteractionTimestamp(),
            lastTsBeforeIdle,
            "ct0 lastInteractionTimestamp must advance during pre-upgrade accrueInterest"
        );
        assertGt(
            ct0.borrowIndex(),
            indexBeforeIdle,
            "ct0 borrowIndex must compound across 14-day idle gap during pre-upgrade accrueInterest"
        );

        // Post-upgrade burn & withdraw succeed cleanly
        vm.startPrank(alice);
        pp.dispatch(posList, new TokenId[](0), new uint128[](1), tickLimits, false, 0);
        ct0.withdraw(5 ether, alice, alice);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
      18. 4-DISTINCT-ORACLE-TICK GAS BENCHMARK & DISPATCHFROM PARITY
    //////////////////////////////////////////////////////////////*/

    function _driveFourDistinctSolvencyTicks(PanopticPoolV2 pp) internal {
        // Drive tick separation > MAX_TICKS_DELTA (513) in 3D norm while staying under MAX_TWAP_DELTA_DISPATCH (724)
        routerV4.modifyLiquidity(address(0), poolKey, -1200, 1200, 10_000 ether);
        int24[4] memory ticks = [int24(150), int24(300), int24(450), int24(600)];
        for (uint256 i = 0; i < ticks.length; ++i) {
            vm.warp(block.timestamp + 128);
            routerV4.swapTo(address(0), poolKey, TickMath.getSqrtRatioAtTick(ticks[i]));
            pp.pokeOracle();
        }
        vm.warp(block.timestamp + 128);
        routerV4.swapTo(address(0), poolKey, TickMath.getSqrtRatioAtTick(650));

        (int24 currentTick, , , , OraclePack pack) = pp.getOracleTicks();
        (int24[] memory solvencyTicks, ) = riskEngine.getSolvencyTicks(currentTick, pack, 0);
        assertEq(solvencyTicks.length, 4, "must exercise 4 distinct solvency ticks");
    }

    function test_FourDistinctOracleTicks_GasBenchmark_CWIA_vs_BeaconProxy() public {
        uint256 baseSnap = vm.snapshotState();

        LegacyCWIADeployer legacy = new LegacyCWIADeployer();
        (PanopticPoolV2 cwiaPool, CollateralTrackerV2 cwiaCt0, CollateralTrackerV2 cwiaCt1) = legacy
            .deployCWIAPool(
                poolV4Beacon.implementation(),
                collateralBeacon.implementation(),
                sfpmV4,
                IPoolManager(address(manager)),
                poolKey,
                IRiskEngine(address(riskEngine)),
                bytes32("cwia-4tick-bench")
            );
        _driveFourDistinctSolvencyTicks(cwiaPool);
        uint256[4] memory cwiaGas = _benchmarkFlows(alice, cwiaPool, cwiaCt0, cwiaCt1);

        vm.revertToState(baseSnap);
        PanopticPoolV2 beaconPool = factoryV4.deployNewPool(
            poolKey,
            IRiskEngine(address(riskEngine)),
            0
        );
        _driveFourDistinctSolvencyTicks(beaconPool);
        uint256[4] memory beaconGas = _benchmarkFlows(
            alice,
            beaconPool,
            beaconPool.collateralToken0(),
            beaconPool.collateralToken1()
        );

        emit log_named_uint("4-solvency-tick CWIA   mint gas", cwiaGas[1]);
        emit log_named_uint("4-solvency-tick Beacon mint gas", beaconGas[1]);
        emit log_named_int(
            "4-solvency-tick Delta  mint gas",
            int256(beaconGas[1]) - int256(cwiaGas[1])
        );
        emit log_named_uint("post-mint CWIA   burn gas", cwiaGas[2]);
        emit log_named_uint("post-mint Beacon burn gas", beaconGas[2]);
        emit log_named_int("post-mint Delta  burn gas", int256(beaconGas[2]) - int256(cwiaGas[2]));
    }

    function test_DispatchFrom_LiquidationAndForceExercise_UpgradeParity() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        address bob = makeAddr("forceExerciseTarget");
        address liquidator = makeAddr("liquidator");

        {
            CollateralTrackerV2 ct0 = pp.collateralToken0();
            CollateralTrackerV2 ct1 = pp.collateralToken1();
            // Seed pool liquidity with liquidator's collateral + extra wallet balance for liquidation/exercise settlement
            _fundAndDeposit(liquidator, ct0, ct1, 500 ether);
            token0.mint(liquidator, 100 ether);
            token1.mint(liquidator, 100 ether);
            // Alice deposits modest token1 collateral only and mints a leveraged short token0 (goes deeply underwater when price rises)
            token1.mint(alice, 2 ether);
            vm.startPrank(alice);
            token1.approve(address(ct1), type(uint256).max);
            ct1.deposit(2 ether, alice);
            vm.stopPrank();
            // Bob deposits healthy collateral and mints a long position (will be force-exercised out-of-range)
            _fundAndDeposit(bob, ct0, ct1, 100 ether);
        }

        TokenId[] memory alicePos = new TokenId[](1);
        TokenId[] memory liqPos = new TokenId[](1);
        TokenId[] memory bobPos = new TokenId[](1);
        {
            uint64 pid = pp.poolId();
            alicePos[0] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 0, 0, 0, 2);
            // Liquidator sells a short at strike -200 so Bob can buy a long at strike -200
            liqPos[0] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 0, 0, -200, 2);
            bobPos[0] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 1, 0, 0, -200, 2);

            int24[3][] memory tickLimits = new int24[3][](1);
            tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
            uint128[] memory sizes = new uint128[](1);

            sizes[0] = 3.5 ether;
            vm.prank(alice);
            pp.dispatch(alicePos, alicePos, sizes, tickLimits, false, 0);

            sizes[0] = 20 ether;
            vm.prank(liquidator);
            pp.dispatch(liqPos, liqPos, sizes, tickLimits, false, 0);

            sizes[0] = 1 ether;
            vm.prank(bob);
            pp.dispatch(bobPos, bobPos, sizes, tickLimits, false, 0);
        }

        // Move price strongly upward so Alice becomes deeply insolvent and Bob's long is far out-of-range
        routerV4.modifyLiquidity(address(0), poolKey, -20000, 20000, 10_000 ether);
        routerV4.swapTo(address(0), poolKey, TickMath.getSqrtRatioAtTick(int24(15000)));
        // Advance oracle epochs so TWAP catches up to tick 15000 (required for both liquidation and force-exercise)
        for (uint256 i = 0; i < 120; ++i) {
            vm.warp(block.timestamp + 3600);
            pp.pokeOracle();
            if (pp.getTWAP() >= 14980) break;
        }

        // Upgrade BOTH pool and tracker beacons mid-block while pre-upgrade positions are open
        {
            address newPoolImpl = address(
                new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
            );
            address newCtImpl = address(new CollateralTrackerV2Upgraded());
            vm.startPrank(beaconOwner);
            poolV4Beacon.upgradeTo(newPoolImpl);
            collateralBeacon.upgradeTo(newCtImpl);
            vm.stopPrank();
        }

        assertEq(PanopticPoolV2Upgraded(address(pp)).version(), 2);
        assertEq(CollateralTrackerV2Upgraded(address(pp.collateralToken0())).version(), 2);

        // 1) Same-block post-upgrade liquidation of Alice's pre-upgrade position via dispatchFrom
        vm.prank(liquidator);
        pp.dispatchFrom(liqPos, alice, alicePos, new TokenId[](0), LeftRightUnsigned.wrap(0));
        assertEq(
            pp.numberOfLegs(alice),
            0,
            "Alice's pre-upgrade position must be liquidated post-upgrade"
        );

        // 2) Post-upgrade force-exercise of Bob's out-of-range pre-upgrade long via dispatchFrom
        {
            TokenId bobToken = bobPos[0];
            vm.expectEmit(true, true, true, false, address(pp));
            emit PanopticPoolV2.ForcedExercised(liquidator, bob, bobToken, LeftRightSigned.wrap(0));
            vm.prank(liquidator);
            pp.dispatchFrom(liqPos, bob, bobPos, new TokenId[](0), LeftRightUnsigned.wrap(0));
        }
        assertEq(
            pp.numberOfLegs(bob),
            0,
            "Bob's pre-upgrade position must be force-exercised post-upgrade"
        );
    }

    /*//////////////////////////////////////////////////////////////
      19. MULTICALL WITH EMPTY / SHORT SUB-CALL REVERTS CLEANLY
    //////////////////////////////////////////////////////////////*/

    function test_Multicall_EmptyAndShortSubcallRevertsCleanly() public {
        PanopticPoolV2 pp = factoryV4.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);

        // Empty sub-call: multicall([""])
        bytes[] memory emptyCall = new bytes[](1);
        emptyCall[0] = "";
        vm.expectRevert();
        pp.multicall(emptyCall);

        // Short (< 4 byte) sub-call: multicall([hex"1234"])
        bytes[] memory shortCall = new bytes[](1);
        shortCall[0] = hex"1234";
        vm.expectRevert();
        pp.multicall(shortCall);
    }

    /*//////////////////////////////////////////////////////////////
      20. SINGLE ACCOUNT WITH POSITIONS ACROSS 3 DISTINCT MARKETS
    //////////////////////////////////////////////////////////////*/

    function _deployThreeMarkets()
        internal
        returns (
            PanopticTimelock timelock,
            PanopticBeacon poolBeacon,
            PanopticBeacon ctBeacon,
            PanopticPoolV2[3] memory pools
        )
    {
        address[] memory proposers = new address[](1);
        proposers[0] = beaconOwner;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        timelock = new PanopticTimelock(7 days, proposers, executors, address(0));
        poolBeacon = new PanopticBeacon(
            address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))),
            address(timelock)
        );
        ctBeacon = new PanopticBeacon(address(new CollateralTrackerV2()), address(timelock));
        PanopticFactoryV4 fac = new PanopticFactoryV4(
            sfpmV4,
            IPoolManager(address(manager)),
            address(poolBeacon),
            address(ctBeacon),
            new bytes32[](0),
            new uint256[][](0),
            new Pointer[][](0)
        );

        // Market A: token0 / token1 (500 fee, tickSpacing 10)
        pools[0] = fac.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);

        // Market B: distinct token pair (token0 / token2, 3000 fee, tickSpacing 60)
        ERC20S token2 = new ERC20S("Token C", "TKC", 18);
        (ERC20S b0, ERC20S b1) = address(token0) < address(token2)
            ? (token0, token2)
            : (token2, token0);
        PoolKey memory keyB = PoolKey(
            Currency.wrap(address(b0)),
            Currency.wrap(address(b1)),
            3000,
            60,
            IHooks(address(0))
        );
        manager.initialize(keyB, SQRT_PRICE_1_1);
        b0.mint(address(this), 1_000_000 ether);
        b1.mint(address(this), 1_000_000 ether);
        b0.approve(address(routerV4), type(uint256).max);
        b1.approve(address(routerV4), type(uint256).max);
        routerV4.modifyLiquidity(address(0), keyB, -1200, 1200, 10_000 ether);
        pools[1] = fac.deployNewPool(keyB, IRiskEngine(address(riskEngine)), 0);

        // Market C: native ETH / token1 (500 fee, tickSpacing 10)
        PoolKey memory keyC = PoolKey(
            Currency.wrap(address(0)),
            Currency.wrap(address(token1)),
            500,
            TICK_SPACING,
            IHooks(address(0))
        );
        manager.initialize(keyC, SQRT_PRICE_1_1);
        pools[2] = fac.deployNewPool(keyC, IRiskEngine(address(riskEngine)), 0);

        // Fund & deposit Alice into all 3 markets
        _fundAndDeposit(alice, pools[0].collateralToken0(), pools[0].collateralToken1(), 100 ether);

        b0.mint(alice, 100 ether);
        b1.mint(alice, 100 ether);
        vm.startPrank(alice);
        b0.approve(address(pools[1].collateralToken0()), type(uint256).max);
        b1.approve(address(pools[1].collateralToken1()), type(uint256).max);
        pools[1].collateralToken0().deposit(100 ether, alice);
        pools[1].collateralToken1().deposit(100 ether, alice);
        vm.stopPrank();

        vm.deal(alice, 100 ether);
        token1.mint(alice, 100 ether);
        vm.startPrank(alice);
        pools[2].collateralToken0().deposit{value: 100 ether}(100 ether, alice);
        token1.approve(address(pools[2].collateralToken1()), type(uint256).max);
        pools[2].collateralToken1().deposit(100 ether, alice);
        vm.stopPrank();
    }

    function _snapshotCwiaAllMarkets(
        PanopticPoolV2[3] memory pools
    ) internal pure returns (bytes memory) {
        return
            abi.encode(
                pools[0].poolId(),
                pools[0].poolKey(),
                pools[0].collateralToken0().poolFee(),
                pools[1].poolId(),
                pools[1].poolKey(),
                pools[1].collateralToken0().poolFee(),
                pools[2].poolId(),
                pools[2].poolKey(),
                pools[2].collateralToken0().underlyingToken()
            );
    }

    function test_MultiMarketAccount_UpgradeParity_AcrossDistinctMarkets() public {
        (
            PanopticTimelock timelock,
            PanopticBeacon poolBeacon,
            PanopticBeacon ctBeacon,
            PanopticPoolV2[3] memory pools
        ) = _deployThreeMarkets();

        // Alice opens distinct positions in all 3 markets
        TokenId[] memory posA = new TokenId[](2);
        posA[0] = TokenId.wrap(0).addPoolId(pools[0].poolId()).addLeg(0, 1, 0, 0, 0, 0, -100, 4);
        posA[1] = TokenId.wrap(0).addPoolId(pools[0].poolId()).addLeg(0, 1, 0, 0, 1, 0, 100, 4);

        TokenId[] memory posB = new TokenId[](1);
        posB[0] = TokenId.wrap(0).addPoolId(pools[1].poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);

        TokenId[] memory posC = new TokenId[](1);
        posC[0] = TokenId.wrap(0).addPoolId(pools[2].poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);

        {
            int24[3][] memory tl2 = new int24[3][](2);
            tl2[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
            tl2[1] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
            uint128[] memory sz2 = new uint128[](2);
            sz2[0] = 1 ether;
            sz2[1] = 2 ether;

            int24[3][] memory tl1 = new int24[3][](1);
            tl1[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
            uint128[] memory sz1 = new uint128[](1);
            sz1[0] = 1.5 ether;

            vm.startPrank(alice);
            pools[0].dispatch(posA, posA, sz2, tl2, false, 0);
            pools[1].dispatch(posB, posB, sz1, tl1, false, 0);
            pools[2].dispatch(posC, posC, sz1, tl1, false, 0);
            vm.stopPrank();
        }

        // Advance time & poke oracles so each market has distinct non-trivial state
        vm.warp(block.timestamp + 1 hours);
        pools[0].pokeOracle();
        pools[1].pokeOracle();
        pools[2].pokeOracle();

        // Snapshot full pre-upgrade state & CWIA immutable args for all 3 markets
        bytes[3] memory snaps;
        snaps[0] = _snapshotAccountState(
            pools[0],
            pools[0].collateralToken0(),
            pools[0].collateralToken1(),
            alice,
            posA
        );
        snaps[1] = _snapshotAccountState(
            pools[1],
            pools[1].collateralToken0(),
            pools[1].collateralToken1(),
            alice,
            posB
        );
        snaps[2] = _snapshotAccountState(
            pools[2],
            pools[2].collateralToken0(),
            pools[2].collateralToken1(),
            alice,
            posC
        );
        bytes memory cwiaBefore = _snapshotCwiaAllMarkets(pools);

        // Atomic timelock upgrade of both shared beacons via upgradeToWithCodehash
        {
            address newPoolImpl = address(
                new PanopticPoolV2Upgraded(ISemiFungiblePositionManager(address(sfpmV4)))
            );
            address newCtImpl = address(new CollateralTrackerV2Upgraded());

            address[] memory targets = new address[](2);
            targets[0] = address(poolBeacon);
            targets[1] = address(ctBeacon);
            uint256[] memory values = new uint256[](2);
            bytes[] memory payloads = new bytes[](2);
            payloads[0] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newPoolImpl, newPoolImpl.codehash)
            );
            payloads[1] = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newCtImpl, newCtImpl.codehash)
            );

            vm.prank(beaconOwner);
            timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);

            vm.warp(block.timestamp + 7 days);
            timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));
        }

        // Verify all 3 pools + all 6 trackers upgraded cleanly with zero cross-market contamination
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(PanopticPoolV2Upgraded(address(pools[i])).version(), 2);
            assertEq(
                CollateralTrackerV2Upgraded(address(pools[i].collateralToken0())).version(),
                2
            );
            assertEq(
                CollateralTrackerV2Upgraded(address(pools[i].collateralToken1())).version(),
                2
            );
        }
        assertEq(
            _snapshotCwiaAllMarkets(pools),
            cwiaBefore,
            "CWIA immutable args must remain isolated and intact across all 3 markets"
        );
        assertEq(
            _snapshotAccountState(
                pools[0],
                pools[0].collateralToken0(),
                pools[0].collateralToken1(),
                alice,
                posA
            ),
            snaps[0],
            "Market A state must be byte-for-byte identical post-upgrade"
        );
        assertEq(
            _snapshotAccountState(
                pools[1],
                pools[1].collateralToken0(),
                pools[1].collateralToken1(),
                alice,
                posB
            ),
            snaps[1],
            "Market B state must be byte-for-byte identical post-upgrade"
        );
        assertEq(
            _snapshotAccountState(
                pools[2],
                pools[2].collateralToken0(),
                pools[2].collateralToken1(),
                alice,
                posC
            ),
            snaps[2],
            "Market C state must be byte-for-byte identical post-upgrade"
        );

        // Post-upgrade: Alice closes all positions and withdraws collateral (including native ETH) in all 3 markets
        {
            int24[3][] memory tl2 = new int24[3][](2);
            tl2[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
            tl2[1] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
            int24[3][] memory tl1 = new int24[3][](1);
            tl1[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];

            uint256 ethBefore = alice.balance;
            vm.startPrank(alice);
            pools[0].dispatch(posA, new TokenId[](0), new uint128[](2), tl2, false, 0);
            pools[1].dispatch(posB, new TokenId[](0), new uint128[](1), tl1, false, 0);
            pools[2].dispatch(posC, new TokenId[](0), new uint128[](1), tl1, false, 0);

            assertEq(pools[0].numberOfLegs(alice), 0);
            assertEq(pools[1].numberOfLegs(alice), 0);
            assertEq(pools[2].numberOfLegs(alice), 0);

            pools[0].collateralToken0().withdraw(25 ether, alice, alice);
            pools[1].collateralToken0().withdraw(25 ether, alice, alice);
            pools[2].collateralToken0().withdraw(25 ether, alice, alice);
            vm.stopPrank();

            assertEq(
                alice.balance,
                ethBefore + 25 ether,
                "native ETH withdrawal from Market C must succeed"
            );
        }
    }

    /*//////////////////////////////////////////////////////////////
      21. PARTIAL TIMELOCK BATCH FAILURE ROLLS BACK ATOMICALLY
    //////////////////////////////////////////////////////////////*/

    function test_TimelockBatch_PartialFailureRollsBackAtomically() public {
        address[] memory proposers = new address[](1);
        proposers[0] = beaconOwner;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        PanopticTimelock timelock = new PanopticTimelock(7 days, proposers, executors, address(0));

        address initPoolImpl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address initCtImpl = address(new CollateralTrackerV2());
        PanopticBeacon poolBeacon = new PanopticBeacon(initPoolImpl, address(timelock));
        PanopticBeacon ctBeacon = new PanopticBeacon(initCtImpl, address(timelock));

        // Call 0 is valid (poolBeacon -> newV4PoolImpl), Call 1 is invalid (ctBeacon -> newV4PoolImpl)
        address newV4PoolImpl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address[] memory targets = new address[](2);
        targets[0] = address(poolBeacon);
        targets[1] = address(ctBeacon);
        uint256[] memory values = new uint256[](2);
        bytes[] memory payloads = new bytes[](2);
        payloads[0] = abi.encodeCall(
            PanopticBeacon.upgradeToWithCodehash,
            (newV4PoolImpl, newV4PoolImpl.codehash)
        );
        payloads[1] = abi.encodeCall(
            PanopticBeacon.upgradeToWithCodehash,
            (newV4PoolImpl, newV4PoolImpl.codehash)
        );

        vm.prank(beaconOwner);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("partial"), 7 days);

        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                newV4PoolImpl
            )
        );
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("partial"));

        // Neither beacon may be upgraded when the batch reverts
        assertEq(
            poolBeacon.implementation(),
            initPoolImpl,
            "poolBeacon must roll back when second batch call fails"
        );
        assertEq(
            ctBeacon.implementation(),
            initCtImpl,
            "ctBeacon must remain on initial implementation"
        );
    }

    /*//////////////////////////////////////////////////////////////
      22. MALFORMED / SPOOFED IMPLEMENTATIONS & MALFORMED BEACONS
    //////////////////////////////////////////////////////////////*/

    function test_MalformedContracts_SpoofedImplsAndMalformedBeacons() public {
        address poolImpl = address(
            new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
        );
        address ctImpl = address(new CollateralTrackerV2());
        PanopticBeacon poolBeacon = new PanopticBeacon(poolImpl, beaconOwner);
        PanopticBeacon ctBeacon = new PanopticBeacon(ctImpl, beaconOwner);

        address malformedSfpm = address(new MalformedSFPMReturnImpl());
        address onlyMaxDep = address(new PartialTrackerOnlyMaxDeposit());
        address onlyBorrow = address(new PartialTrackerOnlyBorrowIndex());
        address spoofedWithSfpm = address(new SpoofedTrackerWithSFPM());

        // Constructor rejects partial/malformed tracker contracts
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                malformedSfpm
            )
        );
        new PanopticBeacon(malformedSfpm, beaconOwner);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                onlyMaxDep
            )
        );
        new PanopticBeacon(onlyMaxDep, beaconOwner);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                onlyBorrow
            )
        );
        new PanopticBeacon(onlyBorrow, beaconOwner);

        // Pool beacon rejects 64-byte SFPM() return and partial trackers
        vm.startPrank(beaconOwner);
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconSFPMMismatch.selector,
                malformedSfpm,
                address(sfpmV4),
                address(0)
            )
        );
        poolBeacon.upgradeToWithCodehash(malformedSfpm, malformedSfpm.codehash);

        // Tracker beacon rejects malformed SFPM, partial markers, and spoofed tracker exposing SFPM()
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                malformedSfpm
            )
        );
        ctBeacon.upgradeToWithCodehash(malformedSfpm, malformedSfpm.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                onlyMaxDep
            )
        );
        ctBeacon.upgradeToWithCodehash(onlyMaxDep, onlyMaxDep.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                onlyBorrow
            )
        );
        ctBeacon.upgradeToWithCodehash(onlyBorrow, onlyBorrow.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                spoofedWithSfpm
            )
        );
        ctBeacon.upgradeToWithCodehash(spoofedWithSfpm, spoofedWithSfpm.codehash);

        address malformedBorrowIdx = address(new MalformedBorrowIndexReturnImpl());
        vm.expectRevert(
            abi.encodeWithSelector(
                PanopticBeacon.BeaconInvalidCollateralTracker.selector,
                malformedBorrowIdx
            )
        );
        ctBeacon.upgradeToWithCodehash(malformedBorrowIdx, malformedBorrowIdx.codehash);
        vm.stopPrank();

        // Malformed beacons (returning address(0) or an EOA) are rejected by BeaconProxyWithImmutableArgs
        address zeroImplBeacon = address(new MalformedBeacon(address(0)));
        address eoaImplBeacon = address(new MalformedBeacon(makeAddr("eoaImpl")));
        bytes memory validArgs = new bytes(120);

        vm.expectRevert();
        new BeaconProxyWithImmutableArgs(zeroImplBeacon, validArgs);

        vm.expectRevert();
        new BeaconProxyWithImmutableArgs(eoaImplBeacon, validArgs);
    }

    /*//////////////////////////////////////////////////////////////
      23. PERMANENT OSSIFICATION (RENOUNCE OWNERSHIP VIA TIMELOCK)
    //////////////////////////////////////////////////////////////*/

    function test_Timelock_PermanentOssification_RenounceOwnership() public {
        PanopticTimelock timelock;
        PanopticBeacon poolBeacon;
        PanopticBeacon ctBeacon;
        PanopticPoolV2 pp;
        {
            address[] memory proposers = new address[](1);
            proposers[0] = beaconOwner;
            address[] memory executors = new address[](1);
            executors[0] = address(0);
            timelock = new PanopticTimelock(7 days, proposers, executors, address(0));

            poolBeacon = new PanopticBeacon(
                address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))),
                address(timelock)
            );
            ctBeacon = new PanopticBeacon(address(new CollateralTrackerV2()), address(timelock));
            PanopticFactoryV4 fac = new PanopticFactoryV4(
                sfpmV4,
                IPoolManager(address(manager)),
                address(poolBeacon),
                address(ctBeacon),
                new bytes32[](0),
                new uint256[][](0),
                new Pointer[][](0)
            );
            pp = fac.deployNewPool(poolKey, IRiskEngine(address(riskEngine)), 0);
        }

        _fundAndDeposit(alice, pp.collateralToken0(), pp.collateralToken1(), 100 ether);

        TokenId[] memory posList = new TokenId[](1);
        posList[0] = TokenId.wrap(0).addPoolId(pp.poolId()).addLeg(0, 1, 0, 0, 0, 0, 0, 2);
        int24[3][] memory tickLimits = new int24[3][](1);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(10_000)];
        {
            uint128[] memory posSizes = new uint128[](1);
            posSizes[0] = 1 ether;
            vm.prank(alice);
            pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
        }

        // First schedule & execute transferOwnership(nominee) so pendingOwner() is non-zero before renunciation
        address nominee = makeAddr("pendingNominee");
        {
            address[] memory targets = new address[](2);
            targets[0] = address(poolBeacon);
            targets[1] = address(ctBeacon);
            uint256[] memory values = new uint256[](2);
            bytes[] memory payloads = new bytes[](2);
            payloads[0] = abi.encodeCall(Ownable.transferOwnership, (nominee));
            payloads[1] = abi.encodeCall(Ownable.transferOwnership, (nominee));

            vm.prank(beaconOwner);
            timelock.scheduleBatch(
                targets,
                values,
                payloads,
                bytes32(0),
                bytes32("nominate"),
                7 days
            );

            vm.warp(block.timestamp + 7 days);
            timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("nominate"));
        }
        assertEq(poolBeacon.pendingOwner(), nominee);
        assertEq(ctBeacon.pendingOwner(), nominee);

        // Schedule & execute permanent ossification (renounceOwnership) on both beacons
        {
            address[] memory targets = new address[](2);
            targets[0] = address(poolBeacon);
            targets[1] = address(ctBeacon);
            uint256[] memory values = new uint256[](2);
            bytes[] memory payloads = new bytes[](2);
            payloads[0] = abi.encodeCall(Ownable.renounceOwnership, ());
            payloads[1] = abi.encodeCall(Ownable.renounceOwnership, ());

            vm.prank(beaconOwner);
            timelock.scheduleBatch(
                targets,
                values,
                payloads,
                bytes32(0),
                bytes32("ossify"),
                7 days
            );

            vm.warp(block.timestamp + 7 days);
            timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("ossify"));
        }

        assertEq(poolBeacon.owner(), address(0));
        assertEq(poolBeacon.pendingOwner(), address(0));
        assertEq(ctBeacon.owner(), address(0));
        assertEq(ctBeacon.pendingOwner(), address(0));

        // Former nominee cannot acceptOwnership() after renunciation
        vm.startPrank(nominee);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nominee)
        );
        poolBeacon.acceptOwnership();
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nominee)
        );
        ctBeacon.acceptOwnership();
        vm.stopPrank();

        // Any future upgrade attempt via timelock permanently fails
        {
            address newPoolImpl = address(
                new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))
            );
            bytes memory upPayload = abi.encodeCall(
                PanopticBeacon.upgradeToWithCodehash,
                (newPoolImpl, newPoolImpl.codehash)
            );
            vm.prank(beaconOwner);
            timelock.schedule(
                address(poolBeacon),
                0,
                upPayload,
                bytes32(0),
                bytes32("post-ossify"),
                7 days
            );

            vm.warp(block.timestamp + 7 days);
            vm.expectRevert(
                abi.encodeWithSelector(
                    Ownable.OwnableUnauthorizedAccount.selector,
                    address(timelock)
                )
            );
            timelock.execute(address(poolBeacon), 0, upPayload, bytes32(0), bytes32("post-ossify"));
        }

        // Pools & trackers remain permanently functional after ossification
        vm.startPrank(alice);
        pp.dispatch(posList, new TokenId[](0), new uint128[](1), tickLimits, false, 0);
        assertEq(pp.numberOfLegs(alice), 0);
        pp.collateralToken0().withdraw(25 ether, alice, alice);
        vm.stopPrank();
    }

    function _mintMultiPositions(
        PanopticPoolV2 pp,
        address user
    ) internal returns (TokenId[] memory posList, int24[3][] memory tickLimits) {
        uint64 pid = pp.poolId();
        posList = new TokenId[](3);
        posList[0] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 0, 0, -100, 4);
        posList[1] = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 1, 0, 100, 4);
        TokenId s = TokenId.wrap(0).addPoolId(pid).addLeg(0, 1, 0, 0, 0, 0, -200, 4);
        posList[2] = s.addLeg(1, 1, 0, 0, 1, 1, 200, 4);

        tickLimits = new int24[3][](3);
        tickLimits[0] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(0)];
        tickLimits[1] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(0)];
        tickLimits[2] = [TickMath.MIN_TICK, TickMath.MAX_TICK, int24(0)];

        uint128[] memory posSizes = new uint128[](3);
        posSizes[0] = 1 ether;
        posSizes[1] = 2 ether;
        posSizes[2] = 1.5 ether;

        vm.prank(user);
        pp.dispatch(posList, posList, posSizes, tickLimits, false, 0);
    }

    function _snapshotAccountState(
        PanopticPoolV2 pp,
        CollateralTrackerV2 ct0,
        CollateralTrackerV2 ct1,
        address user,
        TokenId[] memory posList
    ) internal view returns (bytes memory) {
        bytes memory part1;
        {
            (
                LeftRightUnsigned shortPrem,
                LeftRightUnsigned longPrem,
                PositionBalance[] memory balances,
                LeftRightUnsigned[] memory reqs,
                LeftRightSigned[] memory netPremia
            ) = pp.getFullPositionsData(user, true, posList);
            part1 = abi.encode(shortPrem, longPrem, balances, reqs, netPremia);
        }

        bytes memory part2;
        {
            (uint256 assets0, uint256 assets1) = pp.getAssetsOf(user);
            part2 = abi.encode(
                pp.numberOfLegs(user),
                assets0,
                assets1,
                vm.load(address(pp), bytes32(uint256(0)))
            );
        }

        bytes memory part3 = abi.encode(
            ct0.balanceOf(user),
            ct1.balanceOf(user),
            ct0.totalSupply(),
            ct1.totalSupply(),
            ct0.totalAssets(),
            ct1.totalAssets()
        );

        return abi.encode(part1, part2, part3);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _fundAndDeposit(
        address user,
        CollateralTrackerV2 ct0,
        CollateralTrackerV2 ct1,
        uint256 amount
    ) internal {
        token0.mint(user, amount);
        token1.mint(user, amount);
        vm.startPrank(user);
        token0.approve(address(ct0), type(uint256).max);
        token1.approve(address(ct1), type(uint256).max);
        ct0.deposit(amount, user);
        ct1.deposit(amount, user);
        vm.stopPrank();
    }
}
