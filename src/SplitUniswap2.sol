
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface ISignatureTransfer {

    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct PermitBatchTransferFrom {
        TokenPermissions[] permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitWitnessTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external;

    function permitWitnessTransferFrom(
        PermitBatchTransferFrom calldata permit,
        SignatureTransferDetails[] calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external;
}


contract RwaPermit2Swap is
    Ownable2Step,
    ReentrancyGuard,
    Pausable
{

    using Math for uint256;

    // -------------------------------------------------
    // 1. CONFIGURATION
    // -------------------------------------------------

    ISignatureTransfer public immutable permit2;

    // Company fee wallet (owner can update)
    address public feeRecipient;

    uint256 public constant BPS_DENOMINATOR = 10_000;

    // Absolute maximum fee: 10%
    uint256 public constant MAX_FEE_BPS = 1_000;

    // Configurable maximum fee
    uint256 public maxFeeBps;


    // -------------------------------------------------
    // 2. TRADE REPLAY PROTECTION
    // -------------------------------------------------

    mapping(bytes32 => bool) public executedTrades;


    // -------------------------------------------------
    // 3. WITNESS DEFINITIONS
    // -------------------------------------------------

    bytes32 private constant SWAP_WITNESS_TYPEHASH =
        keccak256(
            "SwapWitness(address buyer,address seller,address paymentToken,address assetToken,uint256 grossPayment,uint256 sellerProceeds,uint256 feeAmount,uint256 maxFeeBps,address feeRecipient,uint256 assetAmount,bytes32 tradeId,uint256 deadline)"
        );

    string private constant WITNESS_TYPE_STRING =
        "SwapWitness witness)SwapWitness(address buyer,address seller,address paymentToken,address assetToken,uint256 grossPayment,uint256 sellerProceeds,uint256 feeAmount,uint256 maxFeeBps,address feeRecipient,uint256 assetAmount,bytes32 tradeId,uint256 deadline)TokenPermissions(address token,uint256 amount)";


    // -------------------------------------------------
    // 4. TRADE STRUCTURE
    // -------------------------------------------------

    struct Swap {

        address buyer;
        address seller;

        address paymentToken;
        address assetToken;

        uint256 grossPayment;
        uint256 sellerProceeds;
        uint256 feeAmount;

        uint256 assetAmount;

        uint256 deadline;

        bytes32 tradeId;
    }


    // -------------------------------------------------
    // 5. EVENTS
    // -------------------------------------------------

    event SwapExecuted(
        bytes32 indexed tradeId,
        address indexed buyer,
        address indexed seller,
        address paymentToken,
        address assetToken,
        uint256 grossPayment,
        uint256 sellerProceeds,
        uint256 feeAmount,
        uint256 assetAmount
    );

    event MaxFeeUpdated(
        uint256 oldMaxFeeBps,
        uint256 newMaxFeeBps
    );

    event FeeRecipientUpdated(
        address indexed oldRecipient,
        address indexed newRecipient
    );


    // -------------------------------------------------
    // 6. CONSTRUCTOR
    // -------------------------------------------------

    constructor(
        address permit2Address,
        address companyFeeWallet,
        uint256 initialMaxFeeBps,
        address initialOwner
    )
        Ownable()
    {

        require(
            permit2Address != address(0),
            "Invalid Permit2"
        );

        require(
            permit2Address.code.length > 0,
            "Permit2 not deployed"
        );

        require(
            companyFeeWallet != address(0),
            "Invalid fee wallet"
        );

        require(
            initialOwner != address(0),
            "Invalid owner"
        );

        require(
            companyFeeWallet != address(this) &&
            companyFeeWallet != permit2Address,
            "Invalid fee wallet"
        );

        require(
            initialMaxFeeBps <= MAX_FEE_BPS,
            "Fee too high"
        );

        permit2 = ISignatureTransfer(permit2Address);

        feeRecipient = companyFeeWallet;

        maxFeeBps = initialMaxFeeBps;

        // OpenZeppelin 4.9.x ownership initialization
        _transferOwnership(initialOwner);
    }


    // -------------------------------------------------
    // 7. OWNER CONFIGURATION
    // -------------------------------------------------

    function setFeeRecipient(address newFeeRecipient)
        external
        onlyOwner
    {

        require(
            newFeeRecipient != address(0),
            "Invalid fee wallet"
        );

        require(
            newFeeRecipient != address(this) &&
            newFeeRecipient != address(permit2),
            "Invalid fee wallet"
        );

        address oldRecipient = feeRecipient;

        feeRecipient = newFeeRecipient;

        emit FeeRecipientUpdated(
            oldRecipient,
            newFeeRecipient
        );
    }


    function setMaxFeeBps(uint256 newMaxFeeBps)
        external
        onlyOwner
    {

        require(
            newMaxFeeBps <= MAX_FEE_BPS,
            "Fee too high"
        );

        uint256 oldFee = maxFeeBps;

        maxFeeBps = newMaxFeeBps;

        emit MaxFeeUpdated(
            oldFee,
            newMaxFeeBps
        );
    }


    // -------------------------------------------------
    // 8. EMERGENCY CONTROLS
    // -------------------------------------------------

    function pause()
        external
        onlyOwner
    {
        _pause();
    }


    function unpause()
        external
        onlyOwner
    {
        _unpause();
    }


    // Prevent accidental permanent loss of admin control.
    function renounceOwnership()
        public
        override
        onlyOwner
    {
        revert("Ownership renunciation disabled");
    }


    // -------------------------------------------------
    // 9. MAIN SWAP FUNCTION
    // -------------------------------------------------

    function executeSwap(

        Swap calldata s,

        ISignatureTransfer.PermitBatchTransferFrom calldata buyerPermit,
        bytes calldata buyerSignature,

        ISignatureTransfer.PermitTransferFrom calldata sellerPermit,
        bytes calldata sellerSignature

    )
        external
        nonReentrant
        whenNotPaused
    {

        // -------------------------------------------------
        // STEP 1: BASIC VALIDATION
        // -------------------------------------------------

        require(
            s.buyer != address(0),
            "Invalid buyer"
        );

        require(
            s.seller != address(0),
            "Invalid seller"
        );

        require(
            s.buyer != s.seller,
            "Same buyer and seller"
        );

        address currentFeeRecipient = feeRecipient;

        require(
            currentFeeRecipient != s.buyer &&
            currentFeeRecipient != s.seller,
            "Fee wallet cannot be participant"
        );

        require(
            s.paymentToken != address(0),
            "Invalid payment token"
        );

        require(
            s.assetToken != address(0),
            "Invalid asset token"
        );

        require(
            s.paymentToken != s.assetToken,
            "Tokens must differ"
        );

        require(
            s.paymentToken.code.length > 0,
            "Payment token not deployed"
        );

        require(
            s.assetToken.code.length > 0,
            "Asset token not deployed"
        );


        // -------------------------------------------------
        // STEP 2: PAYMENT VALIDATION
        // -------------------------------------------------

        require(
            s.grossPayment > 0,
            "Zero payment"
        );

        require(
            s.sellerProceeds > 0,
            "Zero seller proceeds"
        );

        require(
            s.feeAmount > 0,
            "Zero fee"
        );

        require(
            s.feeAmount <= s.grossPayment,
            "Fee exceeds payment"
        );

        require(
            s.sellerProceeds ==
            s.grossPayment - s.feeAmount,
            "Payment split mismatch"
        );

        require(
            s.assetAmount > 0,
            "Zero asset amount"
        );


        // -------------------------------------------------
        // STEP 3: DEADLINE AND TRADE ID
        // -------------------------------------------------

        require(
            s.deadline > block.timestamp,
            "Invalid or expired deadline"
        );

        require(
            s.tradeId != bytes32(0),
            "Invalid trade ID"
        );

        require(
            !executedTrades[s.tradeId],
            "Trade already executed"
        );


        // -------------------------------------------------
        // STEP 4: MAXIMUM FEE VALIDATION
        // -------------------------------------------------

        uint256 currentMaxFeeBps = maxFeeBps;

        uint256 maximumAllowedFee = Math.mulDiv(
            s.grossPayment,
            currentMaxFeeBps,
            BPS_DENOMINATOR
        );

        require(
            s.feeAmount <= maximumAllowedFee,
            "Fee exceeds maximum"
        );


        // -------------------------------------------------
        // STEP 5: BUYER PERMIT VALIDATION
        // -------------------------------------------------

        require(
            buyerPermit.deadline == s.deadline,
            "Buyer deadline mismatch"
        );

        require(
            buyerPermit.permitted.length == 2,
            "Invalid buyer permit"
        );

        require(
            buyerPermit.permitted[0].token == s.paymentToken,
            "Wrong seller payment token"
        );

        require(
            buyerPermit.permitted[0].amount == s.sellerProceeds,
            "Wrong seller payment amount"
        );

        require(
            buyerPermit.permitted[1].token == s.paymentToken,
            "Wrong fee token"
        );

        require(
            buyerPermit.permitted[1].amount == s.feeAmount,
            "Wrong fee amount"
        );


        // -------------------------------------------------
        // STEP 6: SELLER PERMIT VALIDATION
        // -------------------------------------------------

        require(
            sellerPermit.deadline == s.deadline,
            "Seller deadline mismatch"
        );

        require(
            sellerPermit.permitted.token == s.assetToken,
            "Wrong asset token"
        );

        require(
            sellerPermit.permitted.amount == s.assetAmount,
            "Wrong asset amount"
        );


        // -------------------------------------------------
        // STEP 7: BUILD SIGNED TRADE WITNESS
        // -------------------------------------------------

        bytes32 witness = keccak256(
            abi.encode(
                SWAP_WITNESS_TYPEHASH,
                s.buyer,
                s.seller,
                s.paymentToken,
                s.assetToken,
                s.grossPayment,
                s.sellerProceeds,
                s.feeAmount,
                currentMaxFeeBps,
                currentFeeRecipient,
                s.assetAmount,
                s.tradeId,
                s.deadline
            )
        );


        // -------------------------------------------------
        // STEP 8: RECORD TRADE BEFORE EXTERNAL CALLS
        // -------------------------------------------------

        executedTrades[s.tradeId] = true;


        // -------------------------------------------------
        // STEP 9: RECORD INITIAL TOKEN BALANCES
        // -------------------------------------------------

        IERC20 payment = IERC20(s.paymentToken);
        IERC20 asset = IERC20(s.assetToken);

        uint256 buyerPaymentBefore =
            payment.balanceOf(s.buyer);

        uint256 sellerPaymentBefore =
            payment.balanceOf(s.seller);

        uint256 feePaymentBefore =
            payment.balanceOf(currentFeeRecipient);

        uint256 sellerAssetBefore =
            asset.balanceOf(s.seller);

        uint256 buyerAssetBefore =
            asset.balanceOf(s.buyer);


        // -------------------------------------------------
        // STEP 10: BUYER PAYMENT SPLIT
        // -------------------------------------------------

        ISignatureTransfer.SignatureTransferDetails[]
            memory buyerDetails =
                new ISignatureTransfer.SignatureTransferDetails[](2);

        buyerDetails[0] =
            ISignatureTransfer.SignatureTransferDetails({
                to: s.seller,
                requestedAmount: s.sellerProceeds
            });

        buyerDetails[1] =
            ISignatureTransfer.SignatureTransferDetails({
                to: currentFeeRecipient,
                requestedAmount: s.feeAmount
            });

        permit2.permitWitnessTransferFrom(
            buyerPermit,
            buyerDetails,
            s.buyer,
            witness,
            WITNESS_TYPE_STRING,
            buyerSignature
        );


        // -------------------------------------------------
        // STEP 11: VERIFY PAYMENT BALANCE CHANGES
        // -------------------------------------------------

        uint256 buyerPaymentAfter =
            payment.balanceOf(s.buyer);

        uint256 sellerPaymentAfter =
            payment.balanceOf(s.seller);

        uint256 feePaymentAfter =
            payment.balanceOf(currentFeeRecipient);

        require(
            buyerPaymentAfter <= buyerPaymentBefore &&
            buyerPaymentBefore - buyerPaymentAfter ==
                s.grossPayment,
            "Incorrect buyer payment debit"
        );

        require(
            sellerPaymentAfter >= sellerPaymentBefore &&
            sellerPaymentAfter - sellerPaymentBefore ==
                s.sellerProceeds,
            "Incorrect seller payment"
        );

        require(
            feePaymentAfter >= feePaymentBefore &&
            feePaymentAfter - feePaymentBefore ==
                s.feeAmount,
            "Incorrect company fee"
        );


        // -------------------------------------------------
        // STEP 12: SELLER ASSET TRANSFER
        // -------------------------------------------------

        ISignatureTransfer.SignatureTransferDetails
            memory sellerDetails =
                ISignatureTransfer.SignatureTransferDetails({
                    to: s.buyer,
                    requestedAmount: s.assetAmount
                });

        permit2.permitWitnessTransferFrom(
            sellerPermit,
            sellerDetails,
            s.seller,
            witness,
            WITNESS_TYPE_STRING,
            sellerSignature
        );


        // -------------------------------------------------
        // STEP 13: VERIFY ASSET BALANCE CHANGES
        // -------------------------------------------------

        uint256 sellerAssetAfter =
            asset.balanceOf(s.seller);

        uint256 buyerAssetAfter =
            asset.balanceOf(s.buyer);

        require(
            sellerAssetAfter <= sellerAssetBefore &&
            sellerAssetBefore - sellerAssetAfter ==
                s.assetAmount,
            "Incorrect seller asset debit"
        );

        require(
            buyerAssetAfter >= buyerAssetBefore &&
            buyerAssetAfter - buyerAssetBefore ==
                s.assetAmount,
            "Incorrect buyer asset receipt"
        );


        // -------------------------------------------------
        // STEP 14: EMIT COMPLETED TRADE
        // -------------------------------------------------

        emit SwapExecuted(
            s.tradeId,
            s.buyer,
            s.seller,
            s.paymentToken,
            s.assetToken,
            s.grossPayment,
            s.sellerProceeds,
            s.feeAmount,
            s.assetAmount
        );

    }

}


// Here are the security and functionality changes I am implementing.
// Area	Change
// Fee wallet	Make configurable instead of immutable
// Fee wallet management	Add setFeeRecipient()
// Fee wallet event	Add FeeRecipientUpdated
// Ownership	Initialize the specified initialOwner correctly
// Ownership transfer	Retain two-step ownership transfer
// Ownership renunciation	Disable accidental renunciation
// Emergency protection	Add owner-controlled pause/unpause
// Token validation	Check token contract addresses and reject identical tokens
// Token transfers	Verify actual balance changes
// Fee calculation	Retain maximum fee enforcement
// Signature validation	Retain trade-specific witness verification
// Replay protection	Retain trade ID protection and Permit2 nonce protection
// Reentrancy	Retain nonReentrant
// Token whitelist	Not required


