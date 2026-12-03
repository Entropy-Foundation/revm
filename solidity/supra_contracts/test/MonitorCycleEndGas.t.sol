// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {console} from "forge-std/console.sol";
import {BaseDiamondTest} from "./BaseDiamondTest.t.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {LibCommon} from "../src/libraries/LibCommon.sol";
import {LibUtils} from "../src/libraries/LibUtils.sol";
import {Deployment, InitParams, LibDiamondUtils} from "../src/libraries/LibDiamondUtils.sol";

/// @notice Gas-scaling tests for monitorCycleEnd / onCycleEndInternal.
///
/// The Supra native layer calls `monitorCycleEnd` from `BlockMeta::blockPrologue`
/// with a hard gas budget of 16_777_216.  The function's cost scales linearly with
/// the number of registered tasks, regardless of removal history, because
/// `onCycleEndInternal` must:
///   1. Filter+compact RegistryState.orderedTaskIds into the alive-only ascending
///      list (LibCore.buildAliveOrderedTaskIds — O(n), one SLOAD per four tasks)
///   2. Write the result into the transition state's `expectedTasksToBeProcessed` (one SSTORE
///      per four tasks)
///
/// Both lists are plain `uint64[]` arrays of task IDs, which pack four per storage slot, so
/// the storage traffic of both steps scales with ceil(n/4) slots (see
/// LibCore.updateExpectedTasks and its NatSpec). `expectedTasksToBeProcessed` is read back
/// only sequentially, so it carries no membership index.
///
/// This test file answers two questions empirically:
///   A. What gas does monitorCycleEnd consume for a given task count?
///   B. At what task count does the cumulative gas exceed 16_777_216?
///
/// Every test logs its gas figures so the output of `forge test -vv` can be used
/// as a reference when sizing the task registry capacity, and the `selectorGasLimit`
/// monitorCycleEnd is registered with in BlockMeta.
///
/// The suite runs in isolation mode (the inline config below): every top-level call the test
/// makes, each registration and the measured monitorCycleEnd included, executes as its own
/// transaction with the state of the calls before it committed, as on a chain, where
/// monitorCycleEnd runs in a later block's prologue than the registrations. Without it, a test
/// is one transaction: every slot monitorCycleEnd reads was already touched by registration
/// earlier in it and is charged warm, and a slot registration wrote is charged as a write to a
/// slot dirtied in the same transaction (EIP-2200), so the figures read about a quarter low.
/// monitorCycleEnd is metered before refunds (BaseDiamondTest.meteredVmSignerCall), the gas
/// its registered limit has to cover.
/// forge-config: default.isolate = true
contract MonitorCycleEndGasTest is BaseDiamondTest {

    /// @dev Hard gas budget imposed by Supra's blockPrologue on this call path.
    uint256 constant BLOCK_PROLOGUE_GAS_LIMIT = 16_777_216;

    /// @dev Task capacity for the shared diamond used by the N050/N100/N150 point tests
    ///      and by the BoundaryScan, which searches [1, LARGE_CAPACITY].
    ///      N200-N400 tests each deploy a diamond with a capacity matching their own N,
    ///      so they are unaffected by this constant.
    ///      uint16 matches the type of InitParams.taskCapacity. The scan's upper bound must
    ///      exceed the safe task limit, or the scan reports the bound itself (see
    ///      testMonitorCycleEndGas_BoundaryScan for the current limit).
    uint16 constant LARGE_CAPACITY = 4000;

    // ────────────────────────────────────────────────────────────────────────
    // Helpers
    // ────────────────────────────────────────────────────────────────────────

    /// @dev Deploy a fresh diamond whose task capacity is set to `_capacity`.
    ///      Using a dedicated diamond per test keeps each measurement independent —
    ///      storage that was touched by a prior test would be "warm" and distort
    ///      the SLOAD/SSTORE gas figures.
    function _deployWithCapacity(uint16 _capacity) internal returns (address diamond) {
        InitParams memory p = LibDiamondUtils.defaultInitParams();
        p.taskCapacity = _capacity;
        // Keep cycle short so vm.warp does not need a large jump.
        p.cycleDurationSecs = 1200;
        // Raise the registry gas cap so it never blocks registration for large N.
        // LARGE_CAPACITY * 100_000 (maxGasAmount per task) needs to fit in this cap.
        // The production cap is a separate concern; here we only want to measure
        // monitorCycleEnd gas without being gated by the registration cap.
        p.registryMaxGasCap = uint128(uint256(_capacity) * 100_000 + 1_000_000);

        vm.startPrank(admin);
        Deployment memory d = LibDiamondUtils.deploy(admin, address(wsupra), p);
        diamond = d.diamond;
        vm.stopPrank();
    }

    /// @dev Register `_n` USTs on `_diamond`.
    ///
    /// Token flow:
    ///   - Each registration deducts `flatRegistrationFeeWei` (1 ether) from alice's
    ///     ERC20 balance.  We deposit `_n * 2 ether` ETH upfront so alice has enough
    ///     ERC20 for all registrations without running dry.
    ///   - The automation fee cap (60.1 ether) is per-task but is only *charged* during
    ///     processTasks, not during monitorCycleEnd.  It does not affect this gas test.
    function _registerNTasks(address _diamond, uint256 _n) internal {
        // Each registration deducts two amounts from alice's ERC20 balance:
        //   - flatRegistrationFeeWei = 1 ether  (charged and collected)
        //   - automationFeeCapForCycle = 60.1 ether (locked as deposit)
        // Total per task: 61.1 ether.  We deposit _n * 62 ether to include a
        // small per-task buffer on top of the exact 61.1 ether requirement.
        uint256 depositAmount = _n * 62 ether;
        vm.deal(alice, depositAmount + 100 ether);

        bytes[] memory auxData;
        bytes memory payload = createPayload(
            0,
            address(wsupra),
            abi.encodeCall(wsupra.withdraw, 100)
        );
        bytes memory predicate = createPredicate(_diamond);

        vm.startPrank(alice);
        // Single bulk deposit — mints depositAmount of ERC20 to alice.
        wsupra.deposit{value: depositAmount}();
        wsupra.approve(_diamond, type(uint256).max);

        // Expiry is set to 1 day from the current block.timestamp.
        // Using 3600 (1 hour) was too close to the cycle end (1200 s) when
        // block.timestamp accumulates across binary-scan iterations.
        // 86400 s is well within the 7-day taskDurationCapSecs cap and is always
        // many times larger than cycleDurationSecs (1200 s), so the
        // TaskExpiresBeforeNextCycle check (expiryTime > cycleEndTime) always passes
        // regardless of how many vm.warp calls have occurred before registration.
        uint64 expiry = uint64(block.timestamp + 86400);

        for (uint256 i = 0; i < _n; i++) {
            IRegistryFacet(_diamond).register(
                payload,
                predicate,
                expiry,
                uint128(100_000),                  // maxGasAmount
                uint128(4 gwei),                   // gasPriceCap
                uint128(60.1 ether),               // automationFeeCapForCycle
                2,                                 // priority
                auxData
            );
        }
        vm.stopPrank();
    }

    /// @dev Advance time past the cycle boundary, call monitorCycleEnd as the
    ///      VM signer in its own transaction, and return its execution gas before
    ///      refunds (BaseDiamondTest.meteredVmSignerCall).
    ///
    ///      Gas metering is done with gasleft() brackets rather than Forge's
    ///      `vm.pauseGasMetering` so that storage-access costs (SLOAD/SSTORE)
    ///      are captured faithfully — pauseGasMetering would zero those out.
    ///
    ///      The measured value includes the CALL into the registry as a cold call
    ///      target, as blockPrologue's call to it does, and the copying of its return data, which blockPrologue does
    ///      not do.
    function _measureMonitorCycleEnd(address _diamond) internal returns (uint256 gasUsed) {
        // Warp to exactly the cycle boundary so the end condition triggers.
        (, uint64 startTime, uint64 durationSecs,) = ICoreViewFacet(_diamond).getCycleInfo();
        vm.warp(startTime + durationSecs);

        // monitorCycleEnd checks tx.origin, which meteredVmSignerCall sets to the VM signer.
        gasUsed = meteredVmSignerCall(_diamond, abi.encodeCall(ICoreFacet.monitorCycleEnd, ()));
    }

    /// @dev Overwrites `RegistryState.orderedTaskIds` (the append-only array
    ///      `buildAliveOrderedTaskIds`, LibCore.sol, actually reads at cycle end) with
    ///      `n-1, n-2, ..., 0` (fully descending) instead of the `0..n-1` (ascending)
    ///      order `_registerNTasks` leaves it in.
    ///
    ///      This is a regression guard: `orderedTaskIds` is append-only in production
    ///      (LibRegistry.createAndStoreTask) and task IDs are assigned strictly
    ///      monotonically, so it can never actually become descending on its own. Forcing
    ///      it here proves `buildAliveOrderedTaskIds`'s cost has no dependency on element
    ///      order (it's a filter, not a sort) — this test's result should match
    ///      testMonitorCycleEndGas_BoundaryScan's regardless of input order.
    ///
    ///      Slot derivation is shared with the other tests that read the list
    ///      (BaseDiamondTest.orderedTaskIdsLengthSlot, whose NatSpec explains the one literal
    ///      it depends on). `testMonitorCycleEndGas_BoundaryScan_ReverseSorted` additionally
    ///      asserts the write actually landed (see its call to `_assertStrictlyDescending`),
    ///      so a future layout shift fails the test loudly instead of leaving it
    ///      silently vacuous.
    function _setOrderedTaskIdsDescending(address _diamond, uint256 _n) internal {
        uint256 lengthSlot = orderedTaskIdsLengthSlot();
        uint256 dataBase = uint256(keccak256(abi.encode(lengthSlot)));

        vm.store(_diamond, bytes32(lengthSlot), bytes32(_n));
        // Registered task IDs are 0..n-1 (ascending); write them back descending
        // (n-1, n-2, ..., 0) so the array holds exactly the same value set, just in the
        // fully-reversed order. orderedTaskIds is a uint64[], so element i lives in data slot
        // i / 4, in the 64-bit lane i % 4 counted from the low-order end. Each slot is written
        // as one whole word; _registerNTasks filled the same ceil(n/4) slots, so every lane
        // is overwritten.
        uint256 slots = (_n + 3) / 4;
        for (uint256 s = 0; s < slots; s++) {
            uint256 word;
            for (uint256 j = 0; j < 4 && s * 4 + j < _n; j++) {
                uint256 i = s * 4 + j;
                word |= ((_n - 1) - i) << (64 * j);
            }
            vm.store(_diamond, bytes32(dataBase + s), bytes32(word));
        }
    }

    /// @dev Asserts `_arr` is strictly descending. Used to confirm
    ///      `_setOrderedTaskIdsDescending`'s vm.store calls actually landed on
    ///      `orderedTaskIds`: `buildAliveOrderedTaskIds` (LibCore.sol) is a filter,
    ///      not a sort, so it preserves input order - `expectedTasksToBeProcessed`
    ///      can only come back descending if the storage write reached the array
    ///      it's derived from. If a future AppStorage layout change moves the
    ///      target slot again, this fails the test instead of letting it silently
    ///      degrade into a duplicate of the ascending scan.
    function _assertStrictlyDescending(uint64[] memory _arr) internal pure {
        for (uint256 i = 1; i < _arr.length; i++) {
            assertLt(_arr[i], _arr[i - 1], "expectedTasksToBeProcessed not descending - orderedTaskIds overwrite did not land (storage-slot drift?)");
        }
    }

    // ────────────────────────────────────────────────────────────────────────
    // Individual measurements
    //
    // Each test is a self-contained: fresh diamond, register N tasks, measure.
    // Running them under `forge test -vv` prints the gas figures.
    // ────────────────────────────────────────────────────────────────────────

    function testMonitorCycleEndGas_N050() public {
        address d = _deployWithCapacity(LARGE_CAPACITY);
        _registerNTasks(d, 50);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=050 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=50 must be within gas budget");
    }

    function testMonitorCycleEndGas_N100() public {
        address d = _deployWithCapacity(LARGE_CAPACITY);
        _registerNTasks(d, 100);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=100 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=100 must be within gas budget");
    }

    function testMonitorCycleEndGas_N150() public {
        address d = _deployWithCapacity(LARGE_CAPACITY);
        _registerNTasks(d, 150);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=150 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=150 must be within gas budget");
    }

    function testMonitorCycleEndGas_N200() public {
        // Deploy with capacity exactly matching N so the task-count limit never
        // triggers, regardless of the LARGE_CAPACITY constant used by smaller tests.
        address d = _deployWithCapacity(200);
        _registerNTasks(d, 200);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=200 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=200 must be within gas budget");
    }

    function testMonitorCycleEndGas_N250() public {
        address d = _deployWithCapacity(250);
        _registerNTasks(d, 250);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=250 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=250 must be within gas budget");
    }

    function testMonitorCycleEndGas_N300() public {
        address d = _deployWithCapacity(300);
        _registerNTasks(d, 300);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=300 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=300 must be within gas budget");
    }

    function testMonitorCycleEndGas_N350() public {
        address d = _deployWithCapacity(350);
        _registerNTasks(d, 350);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=350 |", gas);
        assertLt(gas, BLOCK_PROLOGUE_GAS_LIMIT, "N=350 must be within gas budget");
    }

    function observeMonitorCycleEndGas_N720() public {
        address d = _deployWithCapacity(720);
        _registerNTasks(d, 720);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=720 |", gas);
        // No hard assertion: the boundary scan below identifies the exact safe limit
        // (see testMonitorCycleEndGas_BoundaryScan), which sits well above the production
        // capacity of 200 (taskCapacity + sysTaskCapacity, LibDiamondUtils.sol).
        if (gas >= BLOCK_PROLOGUE_GAS_LIMIT) {
            console.log("  -> N=720 EXCEEDS budget (", BLOCK_PROLOGUE_GAS_LIMIT, ")");
        } else {
            console.log("  -> N=720 within budget");
        }
    }

    function testMonitorCycleEndGas_N800() public {
        address d = _deployWithCapacity(800);
        _registerNTasks(d, 800);
        uint256 gas = _measureMonitorCycleEnd(d);
        console.log("monitorCycleEnd gas | N=800 |", gas);
        // N=800 is the registry capacity ceiling; log whether it fits the budget
        // without a hard assertion so CI does not break if it is over budget —
        // the boundary scan test below identifies the exact safe limit.
        if (gas >= BLOCK_PROLOGUE_GAS_LIMIT) {
            console.log("  -> N=800 EXCEEDS budget (", BLOCK_PROLOGUE_GAS_LIMIT, ")");
        } else {
            console.log("  -> N=800 within budget");
        }
    }

    // ────────────────────────────────────────────────────────────────────────
    // Boundary scan
    //
    // Binary-searches for the largest N such that monitorCycleEnd stays within
    // BLOCK_PROLOGUE_GAS_LIMIT, using the full [1, LARGE_CAPACITY] range.
    //
    // This is the canonical test for answering "what is the safe task limit?".
    // Run it once and read the logged result; rerun after any algorithm change.
    // ────────────────────────────────────────────────────────────────────────
    function testMonitorCycleEndGas_BoundaryScan() public {
        // Deploy the diamond ONCE before the search loop and snapshot its clean state.
        //
        // Rationale for deploy-once: previous versions deployed inside the loop, paying
        // ~12.7 M gas per iteration for facet deployments.  With LARGE_CAPACITY = 198 and
        // ~8 binary-search iterations, that added ~100 M gas to the total — pushing the
        // test past the 1 billion gas ceiling even after raising block_gas_limit.
        //
        // The snapshot is taken AFTER deployment so block.timestamp already reflects a
        // real cycle-start reference ("proper cycle start time" precondition).  Every
        // binary-search iteration reverts to this snapshot, which:
        //   - removes all task registrations from the previous probe
        //   - resets block.timestamp to the clean post-deployment value, preventing
        //     timestamp drift from accumulated vm.warp calls (which would otherwise cause
        //     TaskExpiresBeforeNextCycle once enough cycles have elapsed)
        //
        // Local Solidity variables (lo, hi, safeLimitN, mid, gas) are stack-allocated
        // and are NOT part of EVM state, so they survive vm.revertToState unchanged.
        // vm.revertToState (not revertToStateAndDelete) keeps the snapshot alive for
        // reuse in subsequent iterations.
        address d = _deployWithCapacity(LARGE_CAPACITY);
        uint256 cleanSnap = vm.snapshotState();

        uint256 lo = 1;
        uint256 hi = LARGE_CAPACITY;
        uint256 safeLimitN = 0;

        while (lo <= hi) {
            uint256 mid = (lo + hi) / 2;

            _registerNTasks(d, mid);
            uint256 gas = _measureMonitorCycleEnd(d);

            vm.revertToState(cleanSnap);

            if (gas < BLOCK_PROLOGUE_GAS_LIMIT) {
                safeLimitN = mid;
                lo = mid + 1;
            } else {
                hi = mid - 1;
            }
        }

        console.log("=== monitorCycleEnd gas boundary (buildAliveOrderedTaskIds, ascending taskIdList) ===");
        console.log("Safe task limit (max N within 16_777_216 gas):", safeLimitN);
        console.log("First N that exceeds budget                  :", safeLimitN + 1);

        assertGt(safeLimitN, 0, "no safe N found - even N=1 exceeds budget");
    }

    // ────────────────────────────────────────────────────────────────────────
    // Boundary scan — reverse-sorted orderedTaskIds (regression guard)
    //
    // Identical binary search to testMonitorCycleEndGas_BoundaryScan, except
    // that after each probe's registrations, orderedTaskIds' underlying array is
    // overwritten (via _setOrderedTaskIdsDescending) to be fully descending
    // instead of the ascending order registration naturally produces. Since
    // buildAliveOrderedTaskIds (LibCore.sol) is a linear filter, not a sort, its
    // cost has no dependency on element order — this test exists to prove that
    // property empirically and catch any future regression back toward an
    // order-sensitive algorithm. Expect this to report the same safe limit as
    // testMonitorCycleEndGas_BoundaryScan.
    // ────────────────────────────────────────────────────────────────────────
    function testMonitorCycleEndGas_BoundaryScan_ReverseSorted() public {
        address d = _deployWithCapacity(LARGE_CAPACITY);
        uint256 cleanSnap = vm.snapshotState();

        uint256 lo = 1;
        uint256 hi = LARGE_CAPACITY;
        uint256 safeLimitN = 0;

        while (lo <= hi) {
            uint256 mid = (lo + hi) / 2;

            _registerNTasks(d, mid);
            _setOrderedTaskIdsDescending(d, mid);
            uint256 gas = _measureMonitorCycleEnd(d);

            // Confirms the vm.store calls above actually landed on orderedTaskIds -
            // see _assertStrictlyDescending's NatSpec for why this is load-bearing,
            // not decorative.
            _assertStrictlyDescending(ICoreViewFacet(d).getCycleStateDetails().expectedTasksToBeProcessed);

            vm.revertToState(cleanSnap);

            if (gas < BLOCK_PROLOGUE_GAS_LIMIT) {
                safeLimitN = mid;
                lo = mid + 1;
            } else {
                hi = mid - 1;
            }
        }

        console.log("=== monitorCycleEnd gas boundary (buildAliveOrderedTaskIds, FULLY REVERSE-SORTED orderedTaskIds) ===");
        console.log("Safe task limit (max N within 16_777_216 gas):", safeLimitN);
        console.log("First N that exceeds budget                  :", safeLimitN + 1);

        assertGt(safeLimitN, 0, "no safe N found - even N=1 exceeds budget");
    }

    // ────────────────────────────────────────────────────────────────────────
    // Churn: tasks registered and removed within a cycle
    //
    // Removed tasks stay in orderedTaskIds until a compaction drops them.
    // monitorCycleEnd compacts the list in every block of a running cycle once a quarter
    // of it is removed tasks (LibCore.compactOrderedTaskIdsIfSparse), and an owner cannot
    // remove a task in the block it was registered in
    // (LibRegistry.requireRegisteredBeforeThisBlock), so one block adds at most C entries
    // (Entropy-Foundation/smr-moonshot#4920). Every scan therefore walks fewer than
    // 4C/3 + C = 7C/3 entries. These tests measure what the BlockMeta entry for
    // monitorCycleEnd has to cover at that bound.
    // ────────────────────────────────────────────────────────────────────────

    /// @dev Capacity the churn figures are measured at: MAX_SUPPORTED_AUTOMATION_TASKS
    ///      (crates/supra-extension/src/contracts/configs.rs), the largest
    ///      taskCapacity + sysTaskCapacity genesis accepts.
    uint16 constant CHURN_CAPACITY = 200;

    /// @dev Removed entries the list can keep after a prologue at CHURN_CAPACITY live tasks
    ///      without being compacted: the largest d with 4 * 200 > 3 * (200 + d), i.e. 66.
    uint256 constant MAX_KEPT_REMOVED = 66;

    /// @dev Gas limit README.md ("Lower bound") and AUTOMATION_REGISTRY_GAS_GUIDE.md ("Trigger
    ///      calls") recommend registering monitorCycleEnd with in BlockMeta at CHURN_CAPACITY.
    ///      The churn figures are asserted against it, not against the larger 9,000,000 the
    ///      localnet runbook registers (GovActions.t.sol SELECTOR_GAS_LIMIT), so that a cost
    ///      increase past the documented recommendation fails here and the docs are revisited.
    uint256 constant RECOMMENDED_SELECTOR_GAS_LIMIT = 4_000_000;

    /// @dev Adds `_n` removed entries to `_d`'s list, the first registration receiving ID
    ///      `_firstId` (IDs are assigned consecutively on a diamond). Registers at most
    ///      CHURN_CAPACITY tasks per block and cancels them in the next block, as the registry
    ///      requires. No monitorCycleEnd runs in between, so nothing is compacted: the state is
    ///      the list a prologue would find, built directly. `_n` is a test-sized count.
    function _addRemovedEntries(address _d, uint64 _firstId, uint256 _n) internal {
        uint256 amount = _n * 62 ether;
        vm.deal(alice, amount);
        vm.startPrank(alice);
        wsupra.deposit{value: amount}();
        wsupra.approve(_d, type(uint256).max);
        vm.stopPrank();

        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(wsupra.withdraw, 100));
        bytes memory predicate = createPredicate(_d);
        uint64 expiry = uint64(block.timestamp + 86400);
        uint64 next = _firstId;
        uint256 left = _n;
        while (left > 0) {
            uint256 chunk = left < CHURN_CAPACITY ? left : CHURN_CAPACITY;
            uint64[] memory ids = new uint64[](chunk);
            vm.startPrank(alice);
            for (uint256 i; i < chunk; i++) {
                IRegistryFacet(_d).register(payload, predicate, expiry, uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 2, auxData);
                ids[i] = next++;
            }
            vm.stopPrank();
            nextBlock();
            vm.prank(alice);
            IRegistryFacet(_d).cancelTasks(ids);
            left -= chunk;
        }
    }

    /// @dev Execution gas of monitorCycleEnd at the current block time, which the caller keeps
    ///      within the cycle, so the per-block path runs. Asserts the cycle is still running.
    function _measureMonitorCycleEndMidCycle(address _d) internal returns (uint256 gasUsed) {
        gasUsed = meteredVmSignerCall(_d, abi.encodeCall(ICoreFacet.monitorCycleEnd, ()));
        (, , , LibCommon.CycleState state) = ICoreViewFacet(_d).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED), "cycle still running");
    }

    /// @dev Diamond at CHURN_CAPACITY with `_removed` removed entries (IDs 0.._removed-1)
    ///      followed by `_live` live tasks, none compacted yet. The removals come first because
    ///      a full registry refuses further registrations; the scan's cost does not depend on
    ///      where in the list the removed entries sit.
    function _deployChurned(uint256 _live, uint256 _removed) internal returns (address d) {
        d = _deployWithCapacity(CHURN_CAPACITY);
        _addRemovedEntries(d, 0, _removed);
        _registerNTasks(d, _live);
        assertEq(readOrderedTaskIds(d).length, _live + _removed, "removed entries kept before the prologue");
    }

    /// @notice Per-block cost when no compaction is due: a full registry whose list holds the
    ///         most removed entries the threshold lets through. Every block of a cycle pays this.
    function testMonitorCycleEndGas_Churn_PerBlockWithoutCompaction() public {
        address d = _deployChurned(CHURN_CAPACITY, MAX_KEPT_REMOVED);
        uint256 gas = _measureMonitorCycleEndMidCycle(d);
        console.log("monitorCycleEnd gas | per block, no compaction due, 200 live + 66 removed |", gas);
        assertEq(readOrderedTaskIds(d).length, CHURN_CAPACITY + MAX_KEPT_REMOVED, "list kept below the threshold");
        assertLt(gas, 30_000, "per-block call with no compaction due reads two lengths and the cycle times");
    }

    /// @notice Per-block compaction and cycle-end scan at the bound: a full registry, the
    ///         removed entries the previous prologue kept, and the capacity's worth of entries
    ///         one block can remove (7C/3 - 1 = 466 entries at C = 200).
    function testMonitorCycleEndGas_Churn_AtTheBound() public {
        uint256 snap = vm.snapshotState();
        address d = _deployChurned(CHURN_CAPACITY, MAX_KEPT_REMOVED + CHURN_CAPACITY);
        uint256 compaction = _measureMonitorCycleEndMidCycle(d);
        assertEq(readOrderedTaskIds(d).length, CHURN_CAPACITY, "compacted to the live list");
        vm.revertToState(snap);

        d = _deployChurned(CHURN_CAPACITY, MAX_KEPT_REMOVED + CHURN_CAPACITY);
        uint256 cycleEnd = _measureMonitorCycleEnd(d);
        assertEqUint64Array(
            ICoreViewFacet(d).getCycleStateDetails().expectedTasksToBeProcessed,
            readOrderedTaskIds(d),
            "cycle end compacts the list to the expected tasks"
        );
        assertEq(readOrderedTaskIds(d).length, CHURN_CAPACITY, "expected tasks are the live tasks");
        vm.revertToState(snap);

        console.log("monitorCycleEnd gas | per-block compaction, 200 live + 266 removed |", compaction);
        console.log("monitorCycleEnd gas | cycle end,            200 live + 266 removed |", cycleEnd);
        assertLt(compaction, RECOMMENDED_SELECTOR_GAS_LIMIT, "per-block compaction at the bound within the recommended limit");
        assertLt(cycleEnd, RECOMMENDED_SELECTOR_GAS_LIMIT, "cycle end at the bound within the recommended limit");
    }
}
