// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/******************************************************************************\
* Credits: Nick Mudge <nick@perfectabstractions.com> (https://twitter.com/mudgen)
* EIP-2535 Diamonds: https://eips.ethereum.org/EIPS/eip-2535
/******************************************************************************/

import { IDiamondCut } from "../interfaces/IDiamondCut.sol";
import { LibDiamond } from "../libraries/LibDiamond.sol";

// Remember to add the loupe functions from DiamondLoupeFacet to the diamond.
// The loupe functions are required by the EIP2535 Diamonds standard

contract DiamondCutFacet is IDiamondCut {
    /// @notice Add/replace/remove any number of functions and optionally execute
    ///         a function with delegatecall
    /// @dev The registry's only upgrade and initialisation path after deployment: DiamondInit and
    ///      any later initialiser run only as this call's `_init`.
    ///
    ///      When to cut (Entropy-Foundation/smr-moonshot#5584): ordinary upgrades are made while
    ///      the cycle is READY or STARTED. A cut while a cycle transition is pending (FINISHED or
    ///      SUSPENDED, {LibCommon.isCycleTransitionPending}) is for repair only, for example to
    ///      fix code the transition's processTasks batches depend on. Such a cut must keep the
    ///      layout and meaning of the transition state (TransitionState: the expected tasks still
    ///      to be processed and the next position in them) and of the stored tasks, or migrate
    ///      both in its initialiser, because the remaining batches and the node's records for them
    ///      were derived before the cut. This rule is not enforced on chain, so that a defect in
    ///      the transition can always be repaired.
    ///
    ///      Every cut emits DiamondCut ({LibDiamond.diamondCut}), and the node depends on it: it
    ///      clears the automation task builders it keeps when a block contains a DiamondCut log
    ///      from the registry. A replacement facet must therefore route every cut, including one
    ///      that names no facet and only runs an initialiser, through LibDiamond.diamondCut.
    /// @param _diamondCut Contains the facet addresses and function selectors
    /// @param _init The address of the contract or facet to execute _calldata
    /// @param _calldata A function call, including function selector and arguments
    ///                  _calldata is executed with delegatecall on _init
    function diamondCut(
        FacetCut[] calldata _diamondCut,
        address _init,
        bytes calldata _calldata
    ) external override {
        LibDiamond.enforceIsContractOwner();
        LibDiamond.diamondCut(_diamondCut, _init, _calldata);
    }
}
