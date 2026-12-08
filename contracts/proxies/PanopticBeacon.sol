// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

/// @title PanopticBeacon
/// @author Axicon Labs Limited
/// @notice OpenZeppelin v5 `UpgradeableBeacon` + `Ownable2Step` wrapper used by `PanopticFactoryV3`
///         and `PanopticFactoryV4` to govern `PanopticPoolV2` and `CollateralTrackerV2` implementations
///         for all deployed `BeaconProxyWithImmutableArgs` instances.
/// @dev Enforces two upgrade invariants:
///      1. Upgrades must go through `upgradeToWithCodehash(newImplementation, expectedCodehash)` so the
///         queued timelock operation commits to the exact runtime bytecode hash (disabling raw `upgradeTo`).
///      2. Implementation type safety:
///         - Pool beacons record `EXPECTED_SFPM = implementation_.SFPM()` at construction and reject any
///           upgrade whose `SFPM()` does not match (preventing V3/V4 swaps or non-pool implementations).
///         - CollateralTracker beacons (`EXPECTED_SFPM == address(0)`) require the CollateralTracker
///           marker (`maxDeposit(address(0)) == type(uint104).max`, `borrowIndex()` non-reverting, and
///           no non-zero `SFPM()`).
///      Ownership is assigned directly to `BeaconTimelock` (`PanopticTimelock`, 7-day delay) at deployment
///      and uses `Ownable2Step` for any future ownership handoff, or can be permanently ossified via
///      `renounceOwnership()`.
contract PanopticBeacon is UpgradeableBeacon, Ownable2Step {
    /// @notice Expected `SFPM()` immutable for pool beacons; `address(0)` for CollateralTracker beacons.
    address public immutable EXPECTED_SFPM;

    /// @notice Thrown when `upgradeTo(address)` is called directly instead of `upgradeToWithCodehash`.
    error UseUpgradeToWithCodehash();

    /// @notice Thrown when `newImplementation.codehash` does not match `expectedCodehash` (or is zero).
    error BeaconCodehashMismatch(
        address implementation,
        bytes32 expectedCodehash,
        bytes32 actualCodehash
    );

    /// @notice Thrown when a pool beacon upgrade has a mismatched or missing `SFPM()` immutable.
    error BeaconSFPMMismatch(address implementation, address expectedSfpm, address actualSfpm);

    /// @notice Thrown when a CollateralTracker beacon implementation fails the tracker marker check.
    error BeaconInvalidCollateralTracker(address implementation);

    /// @notice Thrown when an implementation starts with EIP-7702 / EIP-3541 prefix byte `0xef`.
    error BeaconEIP7702Implementation(address implementation);

    /// @param implementation_ Initial implementation contract (`PanopticPoolV2` or `CollateralTrackerV2`)
    /// @param initialOwner Owner authorized to call `upgradeToWithCodehash` (e.g., `BeaconTimelock`)
    constructor(
        address implementation_,
        address initialOwner
    ) UpgradeableBeacon(implementation_, initialOwner) {
        _rejectEIP7702(implementation_);
        (bool hasSfpm, address sfpm) = _probeSFPM(implementation_);
        if (hasSfpm && sfpm != address(0)) {
            EXPECTED_SFPM = sfpm;
        } else {
            EXPECTED_SFPM = address(0);
            _validateCollateralTracker(implementation_);
        }
    }

    /// @notice Disabled to prevent blind upgrades that do not commit to a runtime codehash.
    /// @dev Always reverts with `UseUpgradeToWithCodehash`; call `upgradeToWithCodehash` instead.
    function upgradeTo(address) public virtual override {
        revert UseUpgradeToWithCodehash();
    }

    /// @notice Upgrades the beacon to `newImplementation` only if its runtime codehash equals
    ///         `expectedCodehash` and it passes the pool (`SFPM()`) or tracker marker check.
    /// @param newImplementation Address of the deployed new implementation contract
    /// @param expectedCodehash Expected `extcodehash` of `newImplementation`
    function upgradeToWithCodehash(
        address newImplementation,
        bytes32 expectedCodehash
    ) external onlyOwner {
        if (newImplementation.code.length == 0) {
            revert BeaconInvalidImplementation(newImplementation);
        }
        _rejectEIP7702(newImplementation);
        bytes32 actualCodehash = newImplementation.codehash;
        if (expectedCodehash == bytes32(0) || actualCodehash != expectedCodehash) {
            revert BeaconCodehashMismatch(newImplementation, expectedCodehash, actualCodehash);
        }

        _validateImplementation(newImplementation);
        super.upgradeTo(newImplementation);
    }

    /// @inheritdoc Ownable2Step
    function transferOwnership(
        address newOwner
    ) public virtual override(Ownable, Ownable2Step) onlyOwner {
        Ownable2Step.transferOwnership(newOwner);
    }

    /// @inheritdoc Ownable2Step
    function _transferOwnership(address newOwner) internal virtual override(Ownable, Ownable2Step) {
        Ownable2Step._transferOwnership(newOwner);
    }

    /// @dev Validates that `newImplementation` matches this beacon's type (pool SFPM or CollateralTracker).
    function _validateImplementation(address newImplementation) internal view {
        address expectedSfpm = EXPECTED_SFPM;
        if (expectedSfpm != address(0)) {
            (bool hasSfpm, address actualSfpm) = _probeSFPM(newImplementation);
            if (!hasSfpm || actualSfpm != expectedSfpm) {
                revert BeaconSFPMMismatch(newImplementation, expectedSfpm, actualSfpm);
            }
        } else {
            _validateCollateralTracker(newImplementation);
        }
    }

    /// @dev Probes `implementation.SFPM()` via staticcall.
    function _probeSFPM(address impl) internal view returns (bool ok, address sfpm) {
        bytes memory data;
        (ok, data) = impl.staticcall(abi.encodeWithSignature("SFPM()"));
        if (ok && data.length == 32) {
            sfpm = abi.decode(data, (address));
        } else {
            ok = false;
        }
    }

    /// @dev Rejects EIP-7702 delegated EOAs (`0xef0100 || address`). By EIP-3541, no valid deployed
    ///      contract can begin with byte `0xef`.
    function _rejectEIP7702(address impl) internal view {
        uint256 firstByte;
        assembly ("memory-safe") {
            mstore(0x00, 0)
            extcodecopy(impl, 0x00, 0, 1)
            firstByte := byte(0, mload(0x00))
        }
        if (firstByte == 0xef) revert BeaconEIP7702Implementation(impl);
    }

    /// @dev Validates CollateralTracker marker: no non-zero `SFPM()`, `maxDeposit(address(0))`
    ///      succeeds with a 32-byte return, and `borrowIndex()` succeeds with a 32-byte return
    ///      (none of which touch CWIA args or pin a specific deposit cap).
    function _validateCollateralTracker(address impl) internal view {
        (bool hasSfpm, address sfpm) = _probeSFPM(impl);
        if (hasSfpm && sfpm != address(0)) {
            revert BeaconInvalidCollateralTracker(impl);
        }

        (bool okMaxDeposit, bytes memory maxDepositData) = impl.staticcall(
            abi.encodeWithSignature("maxDeposit(address)", address(0))
        );
        if (!okMaxDeposit || maxDepositData.length != 32) {
            revert BeaconInvalidCollateralTracker(impl);
        }

        (bool okBorrowIndex, bytes memory borrowIndexData) = impl.staticcall(
            abi.encodeWithSignature("borrowIndex()")
        );
        if (!okBorrowIndex || borrowIndexData.length != 32) {
            revert BeaconInvalidCollateralTracker(impl);
        }
    }
}
