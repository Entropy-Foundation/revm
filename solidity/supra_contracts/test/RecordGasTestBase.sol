// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {BaseDiamondTest} from "./BaseDiamondTest.t.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";
import {Config} from "../src/libraries/LibAppStorage.sol";
import {LibCommon} from "../src/libraries/LibCommon.sol";
import {Deployment, InitParams, LibDiamondUtils} from "../src/libraries/LibDiamondUtils.sol";

/// @notice Fixtures and record gas figures shared by the suites that measure the registry's VM
///         signer records against their gas limit: CycleTransitionGas.t.sol (monitorCycleEnd and
///         processTasks) and RemovalRecordGas.t.sol (removeRegisteredTask). A registry sized for
///         a given task count, bulk registration with explicit task data, the record gas figures
///         CoreViewFacet.getRecordMaxTaskCount sizes records with
///         (LibCommon.RECORD_GAS_*, Entropy-Foundation/smr-moonshot#4755), and the gas limit a
///         record transaction needs for a measured execution.
///
///         No test is declared here, so an inheriting suite runs only its own tests. Each suite
///         declares isolation mode in its own inline config, since the measurements are only
///         meaningful with every call as its own transaction.
abstract contract RecordGasTestBase is BaseDiamondTest {
    /// @dev Prague transaction cost constants (EIP-2028, EIP-7623), for the part of a record's
    ///      gas that the metered execution gas does not include: intrinsic gas and calldata.
    uint256 constant TX_BASE_GAS = 21_000;
    uint256 constant STANDARD_GAS_PER_TOKEN = 4;
    uint256 constant FLOOR_GAS_PER_TOKEN = 10;

    /// @dev Deploys a diamond sized for `_ustCount` UST + `_gstCount` GST tasks.
    ///      When both counts fit the production defaults (LibDiamondUtils.
    ///      defaultInitParams' taskCapacity=160/sysTaskCapacity=40), InitParams are
    ///      left completely unmodified, so CycleTransitionGasTest's default run (no env vars
    ///      set) is byte-for-byte the same deployment as before this was made configurable.
    ///      A count exceeding its production default widens that capacity - and its
    ///      paired gas cap, so registration isn't gated by it - to fit, following the
    ///      same `n * 100_000 + 1_000_000` sizing MonitorCycleEndGas.t.sol uses.
    ///      Also authorizes `bob` to submit GST tasks.
    function _deployRegistry(uint256 _ustCount, uint256 _gstCount) internal returns (address diamond) {
        InitParams memory p = LibDiamondUtils.defaultInitParams();

        if (_ustCount > p.taskCapacity) {
            p.taskCapacity = uint16(_ustCount);
            p.registryMaxGasCap = uint128(_ustCount * 100_000 + 1_000_000);
        }
        if (_gstCount > p.sysTaskCapacity) {
            p.sysTaskCapacity = uint16(_gstCount);
            p.sysRegistryMaxGasCap = uint128(_gstCount * 100_000 + 1_000_000);
        }

        vm.startPrank(admin);
        Deployment memory d = LibDiamondUtils.deploy(admin, address(wsupra), p);
        diamond = d.diamond;
        IConfigFacet(diamond).grantAuthorization(bob);
        vm.stopPrank();
    }

    /// @dev Registers `_n` UST tasks owned by alice on `_diamond`, with an explicit `_expiry`,
    ///      payload and predicate and no auxData. Alice is funded with 200 ether per task,
    ///      which covers the 61.1 ether locked at registration and the per-cycle fee a
    ///      transition charges (see CycleTransitionGasTest._registerUstTasks).
    function _registerUstTasksWith(
        address _diamond,
        uint256 _n,
        uint64 _expiry,
        bytes memory _payload,
        bytes memory _predicate
    ) internal {
        bytes[] memory noAuxData;
        _registerUstTasksWithAux(_diamond, _n, _expiry, _payload, _predicate, noAuxData);
    }

    /// @dev _registerUstTasksWith with explicit auxData.
    function _registerUstTasksWithAux(
        address _diamond,
        uint256 _n,
        uint64 _expiry,
        bytes memory _payload,
        bytes memory _predicate,
        bytes[] memory _auxData
    ) internal {
        uint256 depositAmount = _n * 200 ether;
        vm.deal(alice, depositAmount + 100 ether);

        bytes[] memory auxData = _auxData;
        bytes memory payload = _payload;
        bytes memory predicate = _predicate;

        vm.startPrank(alice);
        wsupra.deposit{value: depositAmount}();
        wsupra.approve(_diamond, type(uint256).max);

        for (uint256 i = 0; i < _n; i++) {
            IRegistryFacet(_diamond).register(
                payload,
                predicate,
                _expiry,
                uint128(100_000),      // maxGasAmount
                uint128(4 gwei),       // gasPriceCap
                uint128(60.1 ether),   // automationFeeCapForCycle
                2,                     // priority
                auxData
            );
        }
        vm.stopPrank();
    }

    /// @dev Registers `_n` GST (system) tasks on `_diamond` as `bob`, with an explicit payload
    ///      and predicate. GST tasks are not charged, so no funding is needed.
    function _registerGstTasksWith(
        address _diamond,
        uint256 _n,
        bytes memory _payload,
        bytes memory _predicate
    ) internal {
        bytes[] memory auxData;
        bytes memory payload = _payload;
        bytes memory predicate = _predicate;
        uint64 expiry = uint64(block.timestamp + 86400);

        for (uint256 i = 0; i < _n; i++) {
            vm.prank(bob);
            IRegistryFacet(_diamond).registerSystemTask(
                payload,
                predicate,
                expiry,
                uint128(100_000),  // maxGasAmount
                2,                 // priority
                auxData
            );
        }
    }

    /// @dev Builds the contiguous range of task indexes `[_start, _start + _count)`.
    function _buildRangeIndexes(uint256 _start, uint256 _count) internal pure returns (uint64[] memory indexes) {
        indexes = new uint64[](_count);
        for (uint256 i = 0; i < _count; i++) {
            // Task indexes are bounded by the registry's task capacity, far below 2^64.
            // forge-lint: disable-next-line(unsafe-typecast)
            indexes[i] = uint64(_start + i);
        }
    }

    /// @dev Number of tasks `_diamond` can hold under its active config, the capacity
    ///      CoreViewFacet.getRecordMaxTaskCount reserves finalization gas for.
    function _capacity(address _diamond) internal view returns (uint256) {
        Config memory cfg = IConfigFacet(_diamond).getConfig();
        return uint256(cfg.taskCapacity) + uint256(cfg.sysTaskCapacity);
    }

    /// @dev Gas one task can add to a record under the benchmark-derived gas figures and
    ///      `_diamond`'s stored-words bound, computed with the same LibCommon helper
    ///      CoreViewFacet.getRecordMaxTaskCount uses.
    function _recordTaskGas(address _diamond) internal view returns (uint256) {
        return LibCommon.recordTaskGas(IConfigFacet(_diamond).getTaskStoredWordsBound());
    }

    /// @dev The finalization reserve every record carries under the benchmark-derived gas figures
    ///      and `_diamond`'s active capacity.
    function _finalizationReserve(address _diamond) internal view returns (uint256) {
        return _capacity(_diamond) * uint256(LibCommon.RECORD_FINALIZATION_GAS_PER_TASK);
    }

    /// @dev Gas limit a transaction with `_calldata` needs for an execution frame of
    ///      `_execution` gas: intrinsic gas plus calldata plus execution, and at least the
    ///      EIP-7623 calldata floor. Refunds are not subtracted - they are credited only after
    ///      execution, so the limit must cover the gas before them.
    function _requiredGasLimit(bytes memory _calldata, uint256 _execution) internal pure returns (uint256) {
        uint256 tokens;
        for (uint256 i = 0; i < _calldata.length; i++) {
            tokens += _calldata[i] == 0 ? 1 : 4;
        }
        uint256 standard = TX_BASE_GAS + STANDARD_GAS_PER_TOKEN * tokens + _execution;
        uint256 floor = TX_BASE_GAS + FLOOR_GAS_PER_TOKEN * tokens;
        return standard > floor ? standard : floor;
    }
}
