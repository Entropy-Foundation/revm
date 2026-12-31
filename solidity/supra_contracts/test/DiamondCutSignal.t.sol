// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {BaseDiamondTest} from "./BaseDiamondTest.t.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {IDiamondCut} from "../src/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "../src/interfaces/IDiamondLoupe.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";
import {LibCommon} from "../src/libraries/LibCommon.sol";
import {LibDiamond} from "../src/libraries/LibDiamond.sol";
import {LibUtils} from "../src/libraries/LibUtils.sol";

/// @notice The registry's DiamondCut log for every kind of cut
/// (Entropy-Foundation/smr-moonshot#5584).
///
/// The node clears the automation task builders it keeps when a block contains a DiamondCut log
/// emitted by the registry, so every kind of cut must emit it: add, replace, remove, and one that
/// names no facet and only runs an initialiser. A failing test here means a cut path no longer
/// emits the event; restore the event rather than changing the test.
///
/// A cut is accepted in every cycle state: one made while a cycle transition is pending is a
/// repair, and its rules are documented on DiamondCutFacet.diamondCut.
contract DiamondCutSignalTest is BaseDiamondTest {
    /// @dev A cut adding one selector of a fresh SignalMockFacet.
    function addCut() internal returns (IDiamondCut.FacetCut[] memory cut) {
        cut = singleCut(address(new SignalMockFacet()), IDiamondCut.FacetCutAction.Add, SignalMockFacet.signalProbe.selector);
    }

    function singleCut(address _facet, IDiamondCut.FacetCutAction _action, bytes4 _selector)
        internal
        pure
        returns (IDiamondCut.FacetCut[] memory cut)
    {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = _selector;
        cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({facetAddress: _facet, action: _action, functionSelectors: selectors});
    }

    /// @dev Applies `_cut` with `_init`/`_calldata` as the owner and asserts that the registry
    /// emitted exactly one DiamondCut log, carrying the cut's own arguments.
    function cutAndExpectSignal(IDiamondCut.FacetCut[] memory _cut, address _init, bytes memory _calldata) internal {
        vm.expectEmit(true, true, true, true, diamondAddr);
        emit LibDiamond.DiamondCut(_cut, _init, _calldata);

        vm.recordLogs();
        vm.prank(admin);
        IDiamondCut(diamondAddr).diamondCut(_cut, _init, _calldata);
        // findLog requires exactly one match.
        findLog(vm.getRecordedLogs(), diamondAddr, LibDiamond.DiamondCut.selector);
    }

    // ::::::::::::::::::::::::::::::::::::::::::::::::::::::::: DiamondCut for every kind of cut :::::::::::::::::::::::::::::::::::::::::::::::::::::::::

    function testAnAddCutEmitsDiamondCut() public {
        cutAndExpectSignal(addCut(), address(0), "");
        assertEq(SignalMockFacet(diamondAddr).signalProbe(), 7);
    }

    function testAReplaceCutEmitsDiamondCut() public {
        IDiamondCut.FacetCut[] memory cut = singleCut(
            address(new SignalMockFacet()), IDiamondCut.FacetCutAction.Replace, IConfigFacet.erc20Supra.selector
        );
        cutAndExpectSignal(cut, address(0), "");
        assertEq(IConfigFacet(diamondAddr).erc20Supra(), address(0xBEEF));
    }

    function testARemoveCutEmitsDiamondCut() public {
        IDiamondCut.FacetCut[] memory cut =
            singleCut(address(0), IDiamondCut.FacetCutAction.Remove, IRegistryFacet.cancelTasks.selector);
        cutAndExpectSignal(cut, address(0), "");
        assertEq(IDiamondLoupe(diamondAddr).facetAddress(IRegistryFacet.cancelTasks.selector), address(0));
    }

    /// @dev A cut that names no facet and only runs an initialiser changes no routing, and still
    /// emits DiamondCut: its initialiser writes the registry's storage by delegatecall.
    function testAnInitialiserOnlyCutEmitsDiamondCut() public {
        SignalMockInit init = new SignalMockInit();
        bytes memory initCalldata = abi.encodeCall(SignalMockInit.initialise, ());

        vm.expectEmit(address(diamondAddr));
        emit SignalMockInit.Initialised();
        cutAndExpectSignal(new IDiamondCut.FacetCut[](0), address(init), initCalldata);
    }

    /// @dev A cut with no facet and no initialiser also emits DiamondCut.
    function testAnEmptyCutEmitsDiamondCut() public {
        cutAndExpectSignal(new IDiamondCut.FacetCut[](0), address(0), "");
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: A repair cut during a cycle transition ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev A cut is not refused while a cycle transition is pending, so the transition can be
    /// repaired. One that leaves the transition state's layout and meaning intact emits DiamondCut,
    /// and the transition then completes.
    function testACutDuringACycleTransitionSucceedsAndTheTransitionCompletes() public {
        registerUst(diamondAddr, 2450);
        uint64 index = endCycleAsVmSigner(diamondAddr);
        (,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        cutAndExpectSignal(addCut(), address(0), "");

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, singleTask(0));
        (,,, state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));
    }
}

/// @dev A facet with one new selector and a replacement for ConfigFacet.erc20Supra.
contract SignalMockFacet {
    function signalProbe() external pure returns (uint256) { return 7; }
    function erc20Supra() external pure returns (address) { return address(0xBEEF); }
}

/// @dev An initialiser for a cut that names no facet. It emits from the Diamond's context.
contract SignalMockInit {
    event Initialised();

    function initialise() external {
        emit Initialised();
    }
}
