// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {PanopticBeacon} from "@contracts/proxies/PanopticBeacon.sol";

/// @title PanopticTimelock
/// @author Axicon Labs Limited
/// @notice OpenZeppelin v5 `TimelockController` wrapper used to govern `PanopticBeacon` (7-day delay)
///         and `RiskEngineProxy` `ProxyAdmin` (3-day delay) upgrades.
/// @dev Deployed self-administered (`admin == address(0)`) with execution restricted to the governing
///      Safe (`executors == [safe]`) and a 14-day `GRACE_PERIOD` after readiness so stale uncancelled
///      proposals expire automatically.
///      To prevent "blind" beacon upgrades with 0-second bytecode visibility via CREATE3 or EIP-7702
///      delegated EOAs (`0xef0100`), `schedule` and `scheduleBatch` inspect any payload calling
///      `PanopticBeacon.upgradeToWithCodehash` and require `newImplementation.code.length > 0`,
///      non-`0xef` first byte, and `newImplementation.codehash == expectedCodehash` at schedule time.
contract PanopticTimelock is TimelockController {
    /// @notice Window after a scheduled operation becomes ready during which it may be executed.
    uint256 public constant GRACE_PERIOD = 14 days;

    /// @notice Thrown when scheduling a `PanopticBeacon.upgradeToWithCodehash` whose implementation
    ///         is not yet deployed on-chain, is an EIP-7702 delegated EOA, or does not match `expectedCodehash`.
    error BlindUpgradeNotAllowed(
        address implementation,
        bytes32 expectedCodehash,
        bytes32 actualCodehash
    );

    /// @notice Thrown when executing a ready operation after `readyTimestamp + GRACE_PERIOD` has passed.
    error OperationExpired(bytes32 id, uint256 expiredAt);

    /// @param minDelay Minimum delay in seconds before a scheduled operation can be executed
    /// @param proposers Accounts granted `PROPOSER_ROLE` and `CANCELLER_ROLE`
    /// @param executors Accounts granted `EXECUTOR_ROLE` (restricted to the governing Safe)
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

    /// @inheritdoc TimelockController
    function execute(
        address target,
        uint256 value,
        bytes calldata payload,
        bytes32 predecessor,
        bytes32 salt
    ) public payable virtual override onlyRoleOrOpenRole(EXECUTOR_ROLE) {
        _checkNotExpired(hashOperation(target, value, payload, predecessor, salt));
        super.execute(target, value, payload, predecessor, salt);
    }

    /// @inheritdoc TimelockController
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) public payable virtual override onlyRoleOrOpenRole(EXECUTOR_ROLE) {
        _checkNotExpired(hashOperationBatch(targets, values, payloads, predecessor, salt));
        super.executeBatch(targets, values, payloads, predecessor, salt);
    }

    /// @notice Returns true if `id` is a scheduled operation whose execution grace period has elapsed.
    function isOperationExpired(bytes32 id) public view returns (bool) {
        uint256 ts = getTimestamp(id);
        // TimelockController uses 0 for Unset and 1 (_DONE_TIMESTAMP) for Done.
        return ts > 1 && block.timestamp > ts && block.timestamp - ts > GRACE_PERIOD;
    }

    /// @dev Reverts if a scheduled operation has passed `readyTimestamp + GRACE_PERIOD`.
    function _checkNotExpired(bytes32 id) internal view {
        uint256 ts = getTimestamp(id);
        if (ts > 1 && block.timestamp > ts && block.timestamp - ts > GRACE_PERIOD) {
            revert OperationExpired(id, ts + GRACE_PERIOD);
        }
    }

    /// @dev Rejects scheduling `PanopticBeacon.upgradeToWithCodehash` unless `newImplementation`
    ///      already has deployed non-EIP-7702 bytecode matching `expectedCodehash` on-chain.
    function _validateBeaconPayload(bytes calldata payload) internal view {
        if (
            payload.length >= 68 &&
            bytes4(payload[:4]) == PanopticBeacon.upgradeToWithCodehash.selector
        ) {
            (address newImplementation, bytes32 expectedCodehash) = abi.decode(
                payload[4:],
                (address, bytes32)
            );
            uint256 firstByte;
            assembly ("memory-safe") {
                mstore(0x00, 0)
                extcodecopy(newImplementation, 0x00, 0, 1)
                firstByte := byte(0, mload(0x00))
            }
            bytes32 actualCodehash = newImplementation.codehash;
            if (
                newImplementation.code.length == 0 ||
                firstByte == 0xef ||
                expectedCodehash == bytes32(0) ||
                actualCodehash != expectedCodehash
            ) {
                revert BlindUpgradeNotAllowed(newImplementation, expectedCodehash, actualCodehash);
            }
        }
    }
}
