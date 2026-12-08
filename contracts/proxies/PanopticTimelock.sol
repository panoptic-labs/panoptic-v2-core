// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {PanopticBeacon} from "@contracts/proxies/PanopticBeacon.sol";

/// @title PanopticTimelock
/// @author Axicon Labs Limited
/// @notice OpenZeppelin v5 `TimelockController` wrapper used to govern `PanopticBeacon` (7-day delay)
///         and `RiskEngineProxy` `ProxyAdmin` (3-day delay) upgrades.
/// @dev Deployed self-administered (`admin == address(0)`) with open execution (`executors == [address(0)]`)
///      so any address can execute a queued upgrade once `minDelay` has elapsed, while only the proposer
///      multisig can schedule or cancel operations.
///      To prevent "blind" beacon upgrades with 0-second bytecode visibility via CREATE3, `schedule` and
///      `scheduleBatch` inspect any payload calling `PanopticBeacon.upgradeToWithCodehash` and require
///      `newImplementation.code.length > 0` and `newImplementation.codehash == expectedCodehash` at
///      schedule time.
contract PanopticTimelock is TimelockController {
    /// @notice Thrown when scheduling a `PanopticBeacon.upgradeToWithCodehash` whose implementation
    ///         is not yet deployed on-chain or does not match `expectedCodehash`.
    error BlindUpgradeNotAllowed(
        address implementation,
        bytes32 expectedCodehash,
        bytes32 actualCodehash
    );

    /// @param minDelay Minimum delay in seconds before a scheduled operation can be executed
    /// @param proposers Accounts granted `PROPOSER_ROLE` and `CANCELLER_ROLE`
    /// @param executors Accounts granted `EXECUTOR_ROLE` (`address(0)` enables open execution)
    /// @param admin Optional initial admin (`address(0)` for self-administration only)
    constructor(
        uint256 minDelay,
        address[] memory proposers,
        address[] memory executors,
        address admin
    ) TimelockController(minDelay, proposers, executors, admin) {}

    /// @inheritdoc TimelockController
    function schedule(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) public virtual override onlyRole(PROPOSER_ROLE) {
        _validateBeaconPayload(data);
        super.schedule(target, value, data, predecessor, salt, delay);
    }

    /// @inheritdoc TimelockController
    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) public virtual override onlyRole(PROPOSER_ROLE) {
        for (uint256 i = 0; i < payloads.length; ++i) {
            _validateBeaconPayload(payloads[i]);
        }
        super.scheduleBatch(targets, values, payloads, predecessor, salt, delay);
    }

    /// @dev Rejects scheduling `PanopticBeacon.upgradeToWithCodehash` unless `newImplementation`
    ///      already has deployed bytecode matching `expectedCodehash` on-chain.
    function _validateBeaconPayload(bytes calldata payload) internal view {
        if (
            payload.length >= 68 &&
            bytes4(payload[:4]) == PanopticBeacon.upgradeToWithCodehash.selector
        ) {
            (address newImplementation, bytes32 expectedCodehash) = abi.decode(
                payload[4:],
                (address, bytes32)
            );
            bytes32 actualCodehash = newImplementation.codehash;
            if (
                newImplementation.code.length == 0 ||
                expectedCodehash == bytes32(0) ||
                actualCodehash != expectedCodehash
            ) {
                revert BlindUpgradeNotAllowed(newImplementation, expectedCodehash, actualCodehash);
            }
        }
    }
}
