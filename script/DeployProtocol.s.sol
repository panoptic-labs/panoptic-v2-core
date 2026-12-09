// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

// Foundry
import "forge-std/Script.sol";
import {PanopticFactoryV3} from "@contracts/PanopticFactoryV3.sol";
import {PanopticFactoryV4} from "@contracts/PanopticFactoryV4.sol";
import {CollateralTrackerV2} from "@contracts/CollateralTracker.sol";
import {RiskEngineV2} from "@contracts/RiskEngine.sol";
import {RiskEngineProxy} from "@contracts/RiskEngineProxy.sol";
import {RiskEngineStub} from "@contracts/RiskEngineStub.sol";
import {BuilderFactory, BuilderWallet} from "@contracts/Builder.sol";
import {PanopticGuardian} from "@contracts/PanopticGuardian.sol";
import {PanopticPoolV2} from "@contracts/PanopticPool.sol";
import {ISemiFungiblePositionManager} from "@contracts/interfaces/ISemiFungiblePositionManager.sol";
import {SemiFungiblePositionManagerV3} from "@contracts/SemiFungiblePositionManagerV3.sol";
import {SemiFungiblePositionManagerV4} from "@contracts/SemiFungiblePositionManagerV4.sol";
import {IUniswapV3Factory} from "univ3-core/interfaces/IUniswapV3Factory.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Pointer, PointerLibrary} from "@types/Pointer.sol";
import {PanopticHelper} from "@test_periphery/PanopticHelper.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {FactoryNFT} from "@base/FactoryNFT.sol";
import {RiskEngineParams} from "./params/RiskEngineParams.sol";

// TEST RUN:
// forge script script/DeployProtocol.s.sol --rpc-url sepolia --turnkey --sender 0x62CB5f6E9F8Bca7032dDf993de8A02ae437D39b8
// DEPLOY + VERIFY
// forge script script/DeployProtocol.s.sol --rpc-url sepolia --turnkey --sender 0x62CB5f6E9F8Bca7032dDf993de8A02ae437D39b8 --broadcast --verify  --etherscan-api-key $ETHERSCAN_API_KEY
contract DeployProtocol is Script {
    struct PointerInfo {
        uint256 codeIndex;
        uint256 end;
        uint256 start;
    }

    function run() public {
        // 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543: sepolia
        IPoolManager uniPoolManager = IPoolManager(vm.envAddress("UNIV4_POOL_MANAGER"));
        IUniswapV3Factory uniV3Factory = IUniswapV3Factory(vm.envAddress("UNIV3_FACTORY"));

        vm.startBroadcast();

        string memory metadata = vm.readFile("./metadata/out/MetadataPackage.json");

        bytes[] memory bytecodes = vm.parseJsonBytesArray(metadata, ".bytecodes");
        address[] memory pointerAddresses = new address[](bytecodes.length);

        for (uint256 i = 0; i < bytecodes.length; i++) {
            bytes memory code = bytecodes[i];
            address pointer;
            // deploy code and store pointer
            assembly {
                pointer := create(0, add(code, 0x20), mload(code))
                if iszero(extcodesize(pointer)) {
                    revert(0, 0)
                }
            }
            pointerAddresses[i] = pointer;
        }

        PointerInfo[][] memory pointerInfo = abi.decode(
            vm.parseJson(metadata, ".pointers"),
            (PointerInfo[][])
        );
        Pointer[][] memory pointers = new Pointer[][](pointerInfo.length);

        for (uint256 i = 0; i < pointerInfo.length; i++) {
            pointers[i] = new Pointer[](pointerInfo[i].length);
            for (uint256 j = 0; j < pointerInfo[i].length; j++) {
                pointers[i][j] = PointerLibrary.createPointer(
                    pointerAddresses[pointerInfo[i][j].codeIndex],
                    uint48(pointerInfo[i][j].start),
                    uint48(pointerInfo[i][j].end)
                );
            }
        }

        string[] memory propsStr = vm.parseJsonStringArray(metadata, ".properties");
        bytes32[] memory props = new bytes32[](propsStr.length);
        for (uint256 i = 0; i < propsStr.length; i++) {
            props[i] = bytes32(bytes(propsStr[i]));
        }
        string[][] memory indicesStr = new string[][](propsStr.length);
        for (uint256 i = 0; i < propsStr.length; i++) {
            string memory path = string.concat(".indices[", vm.toString(i), "]");
            indicesStr[i] = vm.parseJsonStringArray(metadata, path);
        }
        uint256[][] memory indices = new uint256[][](indicesStr.length);
        for (uint256 i = 0; i < indicesStr.length; i++) {
            indices[i] = new uint256[](indicesStr[i].length);
            for (uint256 j = 0; j < indicesStr[i].length; j++) {
                indices[i][j] = vm.parseUint(indicesStr[i][j]);
            }
        }

        PanopticGuardian panopticGuardian = new PanopticGuardian(
            vm.envAddress("GUARDIAN_ADMIN"),
            vm.envAddress("TREASURER")
        );

        BuilderFactory builderFactory = new BuilderFactory(address(panopticGuardian));

        _deployRiskEngines(address(panopticGuardian), address(builderFactory));

        /*
        // risk engine LOW
        new RiskEngineV2(500_000, 250_000, 128, 5_000_000, 9_000_000);
        // risk engine HIGH
        new RiskEngineV2(4_500_000, 2_250_000, 128, 5_000_000, 9_000_000);
        */
        _deployFactories(uniPoolManager, uniV3Factory, props, indices, pointers);

        //new PanopticHelper(ISemiFungiblePositionManager(address(sfpm)));

        // factory.tokenURI(0x00c34C41289e6c433723542BB1Eba79c6919504EDD);
        vm.stopBroadcast();
    }

    function _deployFactories(
        IPoolManager uniPoolManager,
        IUniswapV3Factory uniV3Factory,
        bytes32[] memory props,
        uint256[][] memory indices,
        Pointer[][] memory pointers
    ) internal {
        address beaconProposer = vm.envAddress("BEACON_OWNER");
        address[] memory proposers = new address[](1);
        proposers[0] = beaconProposer;
        address[] memory executors = new address[](1);
        executors[0] = beaconProposer;
        address beaconTimelock = address(
            new TimelockController(7 days, proposers, executors, address(0))
        );

        address collateralBeacon = address(
            new UpgradeableBeacon(address(new CollateralTrackerV2()), beaconTimelock)
        );

        bytes memory factoryInitData = abi.encodeCall(
            FactoryNFT.initialize,
            (props, indices, pointers)
        );

        // V4: proxied SFPM -> PanopticPoolV2 impl -> PoolV4Beacon -> proxied FactoryV4
        SemiFungiblePositionManagerV4 sfpmV4 = SemiFungiblePositionManagerV4(
            address(
                new TransparentUpgradeableProxy(
                    address(
                        new SemiFungiblePositionManagerV4(
                            uniPoolManager,
                            21 * 10 ** 20,
                            21 * 10 ** 20,
                            10000
                        )
                    ),
                    beaconTimelock,
                    ""
                )
            )
        );
        address poolV4Beacon = address(
            new UpgradeableBeacon(
                address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV4)))),
                beaconTimelock
            )
        );
        new TransparentUpgradeableProxy(
            address(
                new PanopticFactoryV4(
                    sfpmV4,
                    uniPoolManager,
                    poolV4Beacon,
                    collateralBeacon,
                    new bytes32[](0),
                    new uint256[][](0),
                    new Pointer[][](0)
                )
            ),
            beaconTimelock,
            factoryInitData
        );

        // V3: proxied SFPM -> PanopticPoolV2 impl -> PoolV3Beacon -> proxied FactoryV3
        SemiFungiblePositionManagerV3 sfpmV3 = SemiFungiblePositionManagerV3(
            address(
                new TransparentUpgradeableProxy(
                    address(new SemiFungiblePositionManagerV3(uniV3Factory, 21 * 10 ** 20, 10000)),
                    beaconTimelock,
                    ""
                )
            )
        );
        address poolV3Beacon = address(
            new UpgradeableBeacon(
                address(new PanopticPoolV2(ISemiFungiblePositionManager(address(sfpmV3)))),
                beaconTimelock
            )
        );
        new TransparentUpgradeableProxy(
            address(
                new PanopticFactoryV3(
                    sfpmV3,
                    uniV3Factory,
                    poolV3Beacon,
                    collateralBeacon,
                    new bytes32[](0),
                    new uint256[][](0),
                    new Pointer[][](0)
                )
            ),
            beaconTimelock,
            factoryInitData
        );
    }

    /// @dev Deploys each RiskEngine implementation behind its own RiskEngineProxy. Pools bind to the proxy
    /// address, never to the implementation. RISK_ENGINE_OWNER owns every ProxyAdmin (multisig today; later a
    /// TimelockController, then governance, via ProxyAdmin.transferOwnership).
    function _deployRiskEngines(address guardian, address builderFactory) internal {
        address owner = vm.envAddress("RISK_ENGINE_OWNER");
        // same compilation unit as the BuilderFactory deployed above, so this reproduces its wallet addresses
        bytes32 builderInitCodeHash = keccak256(
            abi.encodePacked(type(BuilderWallet).creationCode, abi.encode(builderFactory))
        );

        // risk engine MED
        address med = address(
            new RiskEngineV2(
                guardian,
                builderFactory,
                builderInitCodeHash,
                RiskEngineParams.blueChip(9_000_000, 9_000_000)
            )
        );
        new RiskEngineProxy(med, owner);

        // risk engine xstocks: symmetric 75% cross buffers, so one engine serves both token orderings
        address xstocks = address(
            new RiskEngineV2(
                guardian,
                builderFactory,
                builderInitCodeHash,
                RiskEngineParams.xStocks(7_500_000, 7_500_000)
            )
        );
        new RiskEngineProxy(xstocks, owner);

        // two reserved proxies for tiers still to be defined; they revert on every call until upgraded
        address stub = address(new RiskEngineStub());
        new RiskEngineProxy(stub, owner);
        new RiskEngineProxy(stub, owner);
    }
}
