// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @title PanopticTimelock
/// @author Axicon Labs Limited
/// @notice OpenZeppelin v5 `TimelockController` wrapper used to govern `PanopticBeacon` (7-day delay)
///         and `RiskEngineProxy` `ProxyAdmin` (3-day delay) upgrades.
/// @dev Deployed self-administered (`admin == address(0)`) with open execution (`executors == [address(0)]`)
///      so any address can execute a queued upgrade once `minDelay` has elapsed, while only the proposer
///      multisig can schedule or cancel operations.
contract PanopticTimelock is TimelockController {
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
}
