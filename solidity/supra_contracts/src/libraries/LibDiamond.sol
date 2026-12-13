// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/******************************************************************************\
* Credits: Nick Mudge <nick@perfectabstractions.com> (https://twitter.com/mudgen)
* EIP-2535 Diamonds: https://eips.ethereum.org/EIPS/eip-2535
/******************************************************************************/
import { IDiamondCut } from "../interfaces/IDiamondCut.sol";
import { IERC173 } from "../interfaces/IERC173.sol";
import { IOwnable2Step } from "../interfaces/IOwnable2Step.sol";
import { LibUtils } from "./LibUtils.sol";

// Remember to add the loupe functions from DiamondLoupeFacet to the diamond.
// The loupe functions are required by the EIP2535 Diamonds standard

library LibDiamond {
    using LibUtils for address;

    // 32 bytes keccak hash of a string to use as a diamond storage location.
    bytes32 constant DIAMOND_STORAGE_POSITION = keccak256("diamond.registry.automation.storage");

    // Custom errors
    error AddressCannotBeZero();
    error AddressMustBeZero();
    error AddressNotAContract();
    error CannotRemoveImmutableFunction();
    error CannotRemoveProtectedFunction(bytes4 _selector);
    error CannotReplaceFunctionWithSameFunction();
    error FunctionAlreadyExists();
    error FunctionDoesNotExist();
    error IncorrectFacetCutAction();
    error InitializationFunctionReverted(address _initializationContractAddress, bytes _calldata);
    error MustBeContractOwner();
    error MustBePendingOwner();
    error NoSelectorsInFacetToCut();

    struct FacetAddressAndPosition {
        address facetAddress;
        uint96 functionSelectorPosition; // position in facetFunctionSelectors.functionSelectors array
    }

    struct FacetFunctionSelectors {
        bytes4[] functionSelectors;
        uint256 facetAddressPosition; // position of facetAddress in facetAddresses array
    }

    struct DiamondStorage {
        // maps function selector to the facet address and
        // the position of the selector in the facetFunctionSelectors.selectors array
        mapping(bytes4 => FacetAddressAndPosition) selectorToFacetAndPosition;
        // maps facet addresses to function selectors
        mapping(address => FacetFunctionSelectors) facetFunctionSelectors;
        // facet addresses
        address[] facetAddresses;
        // Used to query if a contract implements an interface.
        // Used to implement ERC-165.
        mapping(bytes4 => bool) supportedInterfaces;
        // owner of the contract
        address contractOwner;
        // Set once, at the end of DiamondInit.init(), and read by
        // DiamondLoupeFacet.isInitialized() (IRegistryStatus). A dedicated flag rather than
        // reusing `supportedInterfaces`: the two are unrelated concerns (ERC-165 answers "which
        // standards does this diamond implement", not "has genesis initialization completed"),
        // and coupling them would mean any future change to ERC-165 registration has to also
        // reason about whether it disturbs the isInitialized() signal. A dedicated bool makes
        // that signal read directly off its own state instead of being reconstructed from an
        // invariant ("these interfaces are always registered together") a reader has to verify.
        bool initialized;
        // Account nominated by OwnershipFacet.transferOwnership that has not called
        // acceptOwnership yet; zero means no nomination is pending. Ownership of the Diamond moves
        // in two steps (Entropy-Foundation/smr-moonshot#4975): only this account can complete a
        // transfer, and setContractOwner clears it whenever the owner changes.
        // Appended after every existing field: DiamondStorage lives at a fixed slot, so fields
        // must never be reordered or inserted before existing ones.
        address pendingOwner;
    }

    function diamondStorage() internal pure returns (DiamondStorage storage ds) {
        bytes32 position = DIAMOND_STORAGE_POSITION;
        // assigns struct storage slot to the storage position
        assembly {
            ds.slot := position
        }
    }

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    /// @notice Makes `_newOwner` the owner of the Diamond and clears any pending nomination.
    /// @dev Used by the Diamond constructor for the initial owner and by
    ///      OwnershipFacet.acceptOwnership to complete a two-step transfer. It is the only writer of
    ///      `contractOwner`, so the owner is never the zero address. Clearing `pendingOwner` here
    ///      means a completed transfer can never leave a nomination behind for later acceptance.
    function setContractOwner(address _newOwner) internal {
        assertNonZeroAddress(_newOwner);
        DiamondStorage storage ds = diamondStorage();
        address previousOwner = ds.contractOwner;
        delete ds.pendingOwner;
        ds.contractOwner = _newOwner;
        emit OwnershipTransferred(previousOwner, _newOwner);
    }

    /// @notice Records `_nominee` as the account that may accept ownership of the Diamond.
    /// @dev First step of the two-step transfer; ownership itself is unchanged. The zero address
    ///      is accepted and cancels a pending nomination: enforceIsPendingOwner refuses every
    ///      caller while `pendingOwner` is zero. A new nomination replaces the previous one.
    ///      Callers must enforce owner-only access themselves.
    function setPendingOwner(address _nominee) internal {
        DiamondStorage storage ds = diamondStorage();
        ds.pendingOwner = _nominee;
        // Emitted as the interface's own event, so the log always matches the declaration the
        // facet ABI and off-chain tooling decode against.
        emit IOwnable2Step.OwnershipTransferStarted(ds.contractOwner, _nominee);
    }

    function contractOwner() internal view returns (address contractOwner_) {
        contractOwner_ = diamondStorage().contractOwner;
    }

    function pendingOwner() internal view returns (address pendingOwner_) {
        pendingOwner_ = diamondStorage().pendingOwner;
    }

    function enforceIsContractOwner() internal view {
        if (msg.sender != diamondStorage().contractOwner) { revert MustBeContractOwner(); }
    }

    /// @notice Reverts unless a nomination is pending and the caller is the nominated account.
    /// @dev Zero in `pendingOwner` means "no nomination", so it is refused explicitly rather than
    ///      compared against `msg.sender`: acceptance must never depend on which addresses can or
    ///      cannot be a caller.
    function enforceIsPendingOwner() internal view {
        address nominee = diamondStorage().pendingOwner;
        if (nominee == address(0) || msg.sender != nominee) { revert MustBePendingOwner(); }
    }

    event DiamondCut(IDiamondCut.FacetCut[] _diamondCut, address _init, bytes _calldata);

    /// @notice Internal function version of diamondCut: applies `_diamondCut`, runs `_init` with
    ///         `_calldata` by delegatecall if `_init` is set, and emits DiamondCut.
    /// @dev DiamondCut is emitted for every cut that succeeds, whatever it contains: one that adds,
    ///      replaces or removes selectors, and one that names no facet and only runs an
    ///      initialiser. The node depends on this. It keeps the automation task builders it read
    ///      from the registry and clears them when a block contains a DiamondCut log emitted by
    ///      the registry; a cut is the only way to change the registry's code, or a stored task
    ///      other than through its own lifecycle (see RegistryState.tasks), after deployment.
    ///      A cut that does not emit the event leaves a running node building from what it read
    ///      before the cut while a restarted node reads after it. Do not add a cut path, or an
    ///      early return, that skips the emit below (Entropy-Foundation/smr-moonshot#5584).
    ///      Ordinary upgrades are made while the registry's cycle is READY or STARTED; a cut while
    ///      a cycle transition is pending (FINISHED or SUSPENDED) is for repair only and must keep,
    ///      or migrate in its initialiser, the layout and meaning of the transition state. See
    ///      DiamondCutFacet.diamondCut.
    function diamondCut(
        IDiamondCut.FacetCut[] memory _diamondCut,
        address _init,
        bytes memory _calldata
    ) internal {
        for (uint256 facetIndex; facetIndex < _diamondCut.length; facetIndex++) {
            IDiamondCut.FacetCutAction action = _diamondCut[facetIndex].action;
            if (action == IDiamondCut.FacetCutAction.Add) {
                addFunctions(_diamondCut[facetIndex].facetAddress, _diamondCut[facetIndex].functionSelectors);
            } else if (action == IDiamondCut.FacetCutAction.Replace) {
                replaceFunctions(_diamondCut[facetIndex].facetAddress, _diamondCut[facetIndex].functionSelectors);
            } else if (action == IDiamondCut.FacetCutAction.Remove) {
                removeFunctions(_diamondCut[facetIndex].facetAddress, _diamondCut[facetIndex].functionSelectors);
            } else {
                revert IncorrectFacetCutAction();
            }
        }
        initializeDiamondCut(_init, _calldata);
        emit DiamondCut(_diamondCut, _init, _calldata);
    }

    function addFunctions(address _facetAddress, bytes4[] memory _functionSelectors) internal {
        assertNonEmptySelectors(_functionSelectors);
        DiamondStorage storage ds = diamondStorage();        
        assertNonZeroAddress(_facetAddress);
        uint96 selectorPosition = uint96(ds.facetFunctionSelectors[_facetAddress].functionSelectors.length);
        // add new facet address if it does not exist
        if (selectorPosition == 0) {
            addFacet(ds, _facetAddress);            
        }
        for (uint256 selectorIndex; selectorIndex < _functionSelectors.length; selectorIndex++) {
            bytes4 selector = _functionSelectors[selectorIndex];
            address oldFacetAddress = ds.selectorToFacetAndPosition[selector].facetAddress;
            if (oldFacetAddress != address(0)) { revert FunctionAlreadyExists(); }
            addFunction(ds, selector, selectorPosition, _facetAddress);
            selectorPosition++;
        }
    }

    function replaceFunctions(address _facetAddress, bytes4[] memory _functionSelectors) internal {
        assertNonEmptySelectors(_functionSelectors);
        DiamondStorage storage ds = diamondStorage();
        assertNonZeroAddress(_facetAddress);
        uint96 selectorPosition = uint96(ds.facetFunctionSelectors[_facetAddress].functionSelectors.length);
        // add new facet address if it does not exist
        if (selectorPosition == 0) {
            addFacet(ds, _facetAddress);
        }
        for (uint256 selectorIndex; selectorIndex < _functionSelectors.length; selectorIndex++) {
            bytes4 selector = _functionSelectors[selectorIndex];
            address oldFacetAddress = ds.selectorToFacetAndPosition[selector].facetAddress;
            if (oldFacetAddress == _facetAddress) { revert CannotReplaceFunctionWithSameFunction(); }
            removeFunction(ds, oldFacetAddress, selector);
            addFunction(ds, selector, selectorPosition, _facetAddress);
            selectorPosition++;
        }
    }

    // NOTE: CoreFacet.processTasks, CoreFacet.monitorCycleEnd and
    // CoreFacet.removeRegisteredTask are called every block/cycle by the node's
    // off-chain VM-signer decoder, which hardcodes their selectors.
    // The following functions are also utilized by the node's off-chain logic to manage automation registry at runtime
    // And should not be removed unless node binary and automation registry runtime management is updated accordingly:
    //    - DiamondLoupeFacet::isInitialized
    //    - CoreViewFacet::getCycleStateDetails
    //    - CoreViewFacet::getRecordMaxTaskCount
    //    - RegistryViewFacet::getTaskDetails
    //    - RegistryViewFacet::getTaskIdList
    //    - RegistryViewFacet::getActiveTaskIds
    //    - RegistryViewFacet::hasActiveTaskOfType
    //    - CoreViewFacet::isAutomationReadyEnabled
    // Whoever operates diamondCut post-genesis must never submit a Remove action for
    // these selectors (Replace, to ship a fix, is fine and unaffected by
    // this note) — see CoreFacet.sol and CoreViewFacet.sol for the selector lists.
    //
    // The Diamond's administration selectors (see isProtectedSelector) are a separate, enforced
    // rule: a Remove action naming any of them reverts with CannotRemoveProtectedFunction.
    function removeFunctions(address _facetAddress, bytes4[] memory _functionSelectors) internal {
        assertNonEmptySelectors(_functionSelectors);
        DiamondStorage storage ds = diamondStorage();
        // EIP-2535 convention: a Remove action must pass the zero address as the facet.
        if (_facetAddress != address(0)) { revert AddressMustBeZero(); }
        for (uint256 selectorIndex; selectorIndex < _functionSelectors.length; selectorIndex++) {
            bytes4 selector = _functionSelectors[selectorIndex];
            // Checked here, in the Remove path only, and not in removeFunction: replaceFunctions
            // also goes through removeFunction, and replacing an administration selector with a
            // fixed implementation must stay possible.
            if (isProtectedSelector(selector)) { revert CannotRemoveProtectedFunction(selector); }
            address oldFacetAddress = ds.selectorToFacetAndPosition[selector].facetAddress;
            removeFunction(ds, oldFacetAddress, selector);
        }
    }

    /// @notice Whether `_selector` is one of the Diamond's administration selectors: diamondCut and
    ///         the ERC-173 and IOwnable2Step functions. removeFunctions refuses a Remove action
    ///         naming any of them.
    /// @dev Only the Remove action is refused. A Replace action for these selectors is accepted:
    ///      LibDiamond checks only that the new facet is a contract, so verifying that it
    ///      implements them correctly is the owner's responsibility when reviewing the cut.
    ///      See Entropy-Foundation/smr-moonshot#4975.
    ///      Selectors are taken from the interfaces rather than written as literals so a
    ///      signature change cannot leave this list pointing at a stale value.
    function isProtectedSelector(bytes4 _selector) internal pure returns (bool) {
        return _selector == IDiamondCut.diamondCut.selector
            || _selector == IERC173.owner.selector
            || _selector == IERC173.transferOwnership.selector
            || _selector == IOwnable2Step.pendingOwner.selector
            || _selector == IOwnable2Step.acceptOwnership.selector;
    }

    function addFacet(DiamondStorage storage ds, address _facetAddress) internal {
        assertIsContract(_facetAddress);
        ds.facetFunctionSelectors[_facetAddress].facetAddressPosition = ds.facetAddresses.length;
        ds.facetAddresses.push(_facetAddress);
    }    


    function addFunction(DiamondStorage storage ds, bytes4 _selector, uint96 _selectorPosition, address _facetAddress) internal {
        ds.selectorToFacetAndPosition[_selector].functionSelectorPosition = _selectorPosition;
        ds.facetFunctionSelectors[_facetAddress].functionSelectors.push(_selector);
        ds.selectorToFacetAndPosition[_selector].facetAddress = _facetAddress;
    }

    function removeFunction(DiamondStorage storage ds, address _facetAddress, bytes4 _selector) internal {        
        if (_facetAddress == address(0)) { revert FunctionDoesNotExist(); }
        // an immutable function is a function defined directly in a diamond
        if (_facetAddress == address(this)) { revert CannotRemoveImmutableFunction(); }
        // replace selector with last selector, then delete last selector
        uint256 selectorPosition = ds.selectorToFacetAndPosition[_selector].functionSelectorPosition;
        uint256 lastSelectorPosition = ds.facetFunctionSelectors[_facetAddress].functionSelectors.length - 1;
        // if not the same then replace _selector with lastSelector
        if (selectorPosition != lastSelectorPosition) {
            bytes4 lastSelector = ds.facetFunctionSelectors[_facetAddress].functionSelectors[lastSelectorPosition];
            ds.facetFunctionSelectors[_facetAddress].functionSelectors[selectorPosition] = lastSelector;
            ds.selectorToFacetAndPosition[lastSelector].functionSelectorPosition = uint96(selectorPosition);
        }
        // delete the last selector
        ds.facetFunctionSelectors[_facetAddress].functionSelectors.pop();
        delete ds.selectorToFacetAndPosition[_selector];

        // if no more selectors for facet address then delete the facet address
        if (lastSelectorPosition == 0) {
            // replace facet address with last facet address and delete last facet address
            uint256 lastFacetAddressPosition = ds.facetAddresses.length - 1;
            uint256 facetAddressPosition = ds.facetFunctionSelectors[_facetAddress].facetAddressPosition;
            if (facetAddressPosition != lastFacetAddressPosition) {
                address lastFacetAddress = ds.facetAddresses[lastFacetAddressPosition];
                ds.facetAddresses[facetAddressPosition] = lastFacetAddress;
                ds.facetFunctionSelectors[lastFacetAddress].facetAddressPosition = facetAddressPosition;
            }
            ds.facetAddresses.pop();
            delete ds.facetFunctionSelectors[_facetAddress].facetAddressPosition;
        }
    }

    function initializeDiamondCut(address _init, bytes memory _calldata) internal {
        if (_init == address(0)) {
            return;
        }
        assertIsContract(_init);
        (bool success, bytes memory error) = _init.delegatecall(_calldata);
        if (!success) {
            if (error.length > 0) {
                // bubble up error
                /// @solidity memory-safe-assembly
                assembly {
                    let returndata_size := mload(error)
                    revert(add(32, error), returndata_size)
                }
            } else {
                revert InitializationFunctionReverted(_init, _calldata);
            }
        }
    }

    /// @notice Assert that the given address is not zero address
    /// @param _addr The address to check
    function assertNonZeroAddress(address _addr) private pure {
        if (_addr == address(0)) { revert AddressCannotBeZero(); }
    }

    /// @notice Assert that the given selectors array is not empty
    /// @param _selectors The selectors array to check
    function assertNonEmptySelectors(bytes4[] memory _selectors) private pure {
        if (_selectors.length == 0) { revert NoSelectorsInFacetToCut(); }
    }

    /// @notice Assert that the given address is a contract
    /// @param _addr The address to check
    function assertIsContract(address _addr) private view {
        if (!_addr.isContract()) { revert AddressNotAContract(); }
    }
}
