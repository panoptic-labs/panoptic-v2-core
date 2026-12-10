// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {Errors} from "@libraries/Errors.sol";

/// @title Upgradeable Beacon Proxy with CWIA-compatible immutable args.
/// @author Axicon Labs Limited
/// @notice Subclasses OpenZeppelin v5 `BeaconProxy` to store up to 254 bytes of per-instance constants
///         as Solidity `immutable`s and append them (plus the 2-byte big-endian CWIA length suffix)
///         to calldata on every `delegatecall`, keeping `Clone.sol` getters working verbatim across
///         `CollateralTracker`, V3 `PanopticPool`, and V4 `PanopticPool`.
contract BeaconProxyWithImmutableArgs is BeaconProxy {
    /// @notice Maximum byte length of packed immutable args (leaving 2 bytes for the uint16 length suffix in 8 words).
    uint256 internal constant MAX_ARGS_LEN = 254;

    /// @notice Total appended bytes in `delegatecall` calldata (`args.length + 2`).
    uint256 internal immutable _APPENDED_LEN;

    bytes32 internal immutable _ARGS_0;
    bytes32 internal immutable _ARGS_1;
    bytes32 internal immutable _ARGS_2;
    bytes32 internal immutable _ARGS_3;
    bytes32 internal immutable _ARGS_4;
    bytes32 internal immutable _ARGS_5;
    bytes32 internal immutable _ARGS_6;
    bytes32 internal immutable _ARGS_7;

    /// @notice Deploy a new beacon proxy with CWIA-compatible immutable arguments.
    /// @dev Always passes empty `data` to `BeaconProxy` so initialization runs through `_delegate`
    ///      (which appends immutable args) rather than `ERC1967Utils.upgradeBeaconToAndCall`.
    /// @param beacon Address of the `UpgradeableBeacon` pointing to the implementation contract
    /// @param args Packed CWIA immutable arguments (`1..254` bytes)
    constructor(address beacon, bytes memory args) BeaconProxy(beacon, "") {
        uint256 argsLen = args.length;
        if (argsLen == 0 || argsLen > MAX_ARGS_LEN) revert Errors.LengthMismatch();

        _APPENDED_LEN = argsLen + 2;

        // Append big-endian uint16(argsLen) and zero padding to fill 8 full 32-byte words (256 bytes).
        bytes memory packed = abi.encodePacked(
            args,
            uint16(argsLen),
            new bytes(MAX_ARGS_LEN - argsLen)
        );

        bytes32 w0;
        bytes32 w1;
        bytes32 w2;
        bytes32 w3;
        bytes32 w4;
        bytes32 w5;
        bytes32 w6;
        bytes32 w7;
        assembly {
            w0 := mload(add(packed, 0x20))
            w1 := mload(add(packed, 0x40))
            w2 := mload(add(packed, 0x60))
            w3 := mload(add(packed, 0x80))
            w4 := mload(add(packed, 0xa0))
            w5 := mload(add(packed, 0xc0))
            w6 := mload(add(packed, 0xe0))
            w7 := mload(add(packed, 0x100))
        }

        _ARGS_0 = w0;
        _ARGS_1 = w1;
        _ARGS_2 = w2;
        _ARGS_3 = w3;
        _ARGS_4 = w4;
        _ARGS_5 = w5;
        _ARGS_6 = w6;
        _ARGS_7 = w7;
    }

    /// @dev Delegates the current call to `implementation` with the CWIA immutable args appended.
    function _delegate(address implementation) internal virtual override {
        uint256 appendedLen = _APPENDED_LEN;
        bytes32 w0 = _ARGS_0;
        bytes32 w1 = _ARGS_1;
        bytes32 w2 = _ARGS_2;
        bytes32 w3 = _ARGS_3;
        bytes32 w4 = _ARGS_4;
        bytes32 w5 = _ARGS_5;
        bytes32 w6 = _ARGS_6;
        bytes32 w7 = _ARGS_7;

        assembly {
            let cdSize := calldatasize()
            if lt(cdSize, 4) {
                revert(0, 0)
            }
            calldatacopy(0, 0, cdSize)
            mstore(cdSize, w0)
            mstore(add(cdSize, 0x20), w1)
            mstore(add(cdSize, 0x40), w2)
            mstore(add(cdSize, 0x60), w3)
            if gt(appendedLen, 128) {
                mstore(add(cdSize, 0x80), w4)
                mstore(add(cdSize, 0xa0), w5)
                mstore(add(cdSize, 0xc0), w6)
                mstore(add(cdSize, 0xe0), w7)
            }

            let result := delegatecall(gas(), implementation, 0, add(cdSize, appendedLen), 0, 0)
            returndatacopy(0, 0, returndatasize())

            switch result
            case 0 {
                revert(0, returndatasize())
            }
            default {
                return(0, returndatasize())
            }
        }
    }
}
