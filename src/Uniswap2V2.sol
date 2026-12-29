
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";

/// @notice Atomic peer-to-peer token swap using Permit2 SignatureTransfer.
/// @dev Intended for allowlisted, conventional, non-rebasing ERC-20 tokens.
/// @dev Both parties must approve Permit2 at the ERC-20 level before swapping.

// This is V2 of the smart contract that also whitelist the tokens involved in 
// swap.  you need to add stablecoins + tokens which they want to swap tokens 


contract RWAPeerSwap is ReentrancyGuard {

    ISignatureTransfer public immutable permit2;

    address public owner;

    // Only approved ERC-20 tokens can participate in swaps.
    mapping(address => bool) public supportedTokens;

    // Prevents reuse of a completed swap ID.
    mapping(bytes32 => bool) public executed;

    bytes32 public constant SWAP_WITNESS_TYPEHASH =
        keccak256(
            "SwapWitness(address verifyingContract,uint256 chainId,"
            "bytes32 swapId,address partyA,address partyB,"
            "address tokenA,address tokenB,uint256 amountA,"
            "uint256 amountB,uint256 deadline)"
        );

    // Permit2 witness suffix and EIP-712 dependencies.
    string public constant WITNESS_TYPE_STRING =
        "SwapWitness witness)"
        "SwapWitness(address verifyingContract,uint256 chainId,"
        "bytes32 swapId,address partyA,address partyB,"
        "address tokenA,address tokenB,uint256 amountA,"
        "uint256 amountB,uint256 deadline)"
        "TokenPermissions(address token,uint256 amount)";

    struct Swap {
        bytes32 swapId;
        address partyA;
        address partyB;
        address tokenA;
        address tokenB;
        uint256 amountA;
        uint256 amountB;
        uint256 deadline;
    }

    event OwnershipTransferred(
        address indexed previousOwner,
        address indexed newOwner
    );

    event TokenSupportUpdated(
        address indexed token,
        bool supported
    );

    event SwapExecuted(
        bytes32 indexed swapId,
        address indexed partyA,
        address indexed partyB,
        address tokenA,
        address tokenB,
        uint256 amountA,
        uint256 amountB
    );

    error InvalidAddress();
    error Unauthorized();
    error InvalidSwap();
    error Expired();
    error AlreadyExecuted();
    error InvalidPermit();
    error UnsupportedToken();
    error UnsupportedTokenBehavior();
    error IncorrectReceipt();

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(address permit2Address) {
        if (
            permit2Address == address(0) ||
            permit2Address.code.length == 0
        ) {
            revert InvalidAddress();
        }

        permit2 = ISignatureTransfer(permit2Address);

        owner = msg.sender;

        emit OwnershipTransferred(address(0), msg.sender);
    }

    /// @notice Transfer contract administration to another address.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();

        address previousOwner = owner;
        owner = newOwner;

        emit OwnershipTransferred(previousOwner, newOwner);
    }

    /// @notice Add or remove an ERC-20 token from the approved list.
    function setTokenSupported(
        address token,
        bool supported
    ) external onlyOwner {

        if (token == address(0)) revert InvalidAddress();

        if (supported && token.code.length == 0) {
            revert UnsupportedToken();
        }

        supportedTokens[token] = supported;

        emit TokenSupportUpdated(token, supported);
    }

    /// @notice Computes the EIP-712 struct hash of the swap witness.
    /// @dev The frontend must compute exactly the same hash.
    function hashWitness(
        Swap calldata s
    ) public view returns (bytes32) {

        return keccak256(
            abi.encode(
                SWAP_WITNESS_TYPEHASH,
                address(this),
                block.chainid,
                s.swapId,
                s.partyA,
                s.partyB,
                s.tokenA,
                s.tokenB,
                s.amountA,
                s.amountB,
                s.deadline
            )
        );
    }

    /// @notice Execute an atomic peer-to-peer swap.
    /// @dev Anyone can submit the two valid party signatures.
    function executeSwap(
        Swap calldata s,
        ISignatureTransfer.PermitTransferFrom calldata permitA,
        bytes calldata signatureA,
        ISignatureTransfer.PermitTransferFrom calldata permitB,
        bytes calldata signatureB
    ) external nonReentrant {

        // --------------------------------------------------
        // 1. Validate swap parameters
        // --------------------------------------------------

        if (
            s.swapId == bytes32(0) ||
            s.partyA == address(0) ||
            s.partyB == address(0) ||
            s.partyA == s.partyB ||
            s.tokenA == address(0) ||
            s.tokenB == address(0) ||
            s.tokenA == s.tokenB ||
            s.amountA == 0 ||
            s.amountB == 0
        ) {
            revert InvalidSwap();
        }

        // --------------------------------------------------
        // 2. Validate deadline and replay protection
        // --------------------------------------------------

        if (block.timestamp > s.deadline) {
            revert Expired();
        }

        if (executed[s.swapId]) {
            revert AlreadyExecuted();
        }

        // --------------------------------------------------
        // 3. Validate token contracts and allowlisting
        // --------------------------------------------------

        if (
            s.tokenA.code.length == 0 ||
            s.tokenB.code.length == 0 ||
            !supportedTokens[s.tokenA] ||
            !supportedTokens[s.tokenB]
        ) {
            revert UnsupportedToken();
        }

        // --------------------------------------------------
        // 4. Validate Permit2 authorizations
        // --------------------------------------------------

        if (
            permitA.permitted.token != s.tokenA ||
            permitA.permitted.amount != s.amountA ||
            permitB.permitted.token != s.tokenB ||
            permitB.permitted.amount != s.amountB ||
            permitA.deadline < s.deadline ||
            permitB.deadline < s.deadline ||
            permitA.deadline < block.timestamp ||
            permitB.deadline < block.timestamp
        ) {
            revert InvalidPermit();
        }

        // Each party has an independent Permit2 nonce space.
        // Permit2 itself validates nonce usage and signature validity.

        // --------------------------------------------------
        // 5. Calculate signed witness
        // --------------------------------------------------

        bytes32 witness = hashWitness(s);

        // --------------------------------------------------
        // 6. Mark swap as executed before external calls
        // --------------------------------------------------

        // If any later operation fails, the entire transaction,
        // including this state update, is reverted.
        executed[s.swapId] = true;

        IERC20 tokenA = IERC20(s.tokenA);
        IERC20 tokenB = IERC20(s.tokenB);

        // --------------------------------------------------
        // 7. Record all four balances before transfers
        // --------------------------------------------------

        uint256 aSenderBefore = tokenA.balanceOf(s.partyA);
        uint256 aReceiverBefore = tokenA.balanceOf(s.partyB);

        uint256 bSenderBefore = tokenB.balanceOf(s.partyB);
        uint256 bReceiverBefore = tokenB.balanceOf(s.partyA);

        // --------------------------------------------------
        // 8. Party A transfers token A to Party B
        // --------------------------------------------------

        permit2.permitWitnessTransferFrom(
            permitA,
            ISignatureTransfer.SignatureTransferDetails({
                to: s.partyB,
                requestedAmount: s.amountA
            }),
            s.partyA,
            witness,
            WITNESS_TYPE_STRING,
            signatureA
        );

        // --------------------------------------------------
        // 9. Party B transfers token B to Party A
        // --------------------------------------------------

        permit2.permitWitnessTransferFrom(
            permitB,
            ISignatureTransfer.SignatureTransferDetails({
                to: s.partyA,
                requestedAmount: s.amountB
            }),
            s.partyB,
            witness,
            WITNESS_TYPE_STRING,
            signatureB
        );

        // --------------------------------------------------
        // 10. Read all balances after transfers
        // --------------------------------------------------

        uint256 aSenderAfter = tokenA.balanceOf(s.partyA);
        uint256 aReceiverAfter = tokenA.balanceOf(s.partyB);

        uint256 bSenderAfter = tokenB.balanceOf(s.partyB);
        uint256 bReceiverAfter = tokenB.balanceOf(s.partyA);

        // --------------------------------------------------
        // 11. Verify sender balances decreased correctly
        // --------------------------------------------------

        if (
            aSenderAfter > aSenderBefore ||
            bSenderAfter > bSenderBefore
        ) {
            revert IncorrectReceipt();
        }

        if (
            aSenderBefore - aSenderAfter != s.amountA ||
            bSenderBefore - bSenderAfter != s.amountB
        ) {
            revert UnsupportedTokenBehavior();
        }

        // --------------------------------------------------
        // 12. Verify recipient balances increased correctly
        // --------------------------------------------------

        if (
            aReceiverAfter < aReceiverBefore ||
            bReceiverAfter < bReceiverBefore
        ) {
            revert IncorrectReceipt();
        }

        if (
            aReceiverAfter - aReceiverBefore != s.amountA ||
            bReceiverAfter - bReceiverBefore != s.amountB
        ) {
            revert UnsupportedTokenBehavior();
        }

        // --------------------------------------------------
        // 13. Emit successful swap event
        // --------------------------------------------------

        emit SwapExecuted(
            s.swapId,
            s.partyA,
            s.partyB,
            s.tokenA,
            s.tokenB,
            s.amountA,
            s.amountB
        );
    }
}
