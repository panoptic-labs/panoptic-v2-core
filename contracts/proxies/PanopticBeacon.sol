// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

/// @title PanopticBeacon
/// @author Axicon Labs Limited
/// @notice OpenZeppelin v5 `UpgradeableBeacon` wrapper used by `PanopticFactoryV3` and `PanopticFactoryV4`
///         to govern `PanopticPoolV2` and `CollateralTrackerV2` implementations for all deployed
///         `BeaconProxyWithImmutableArgs` instances.
/// @dev Ownership starts with `BEACON_OWNER` (multisig) and can be transferred to a `TimelockController`
///      via `transferOwnership`, or permanently ossified via `renounceOwnership`.
contract PanopticBeacon is UpgradeableBeacon {
    /// @param implementation_ Initial implementation contract (`PanopticPoolV2` or `CollateralTrackerV2`)
    /// @param initialOwner Owner authorized to call `upgradeTo`
    constructor(
        address implementation_,
        address initialOwner
    ) UpgradeableBeacon(implementation_, initialOwner) {}
}
