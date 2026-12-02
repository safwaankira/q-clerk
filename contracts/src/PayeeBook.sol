// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

/// QoreChain precompiles (qorechain-diana testnet). Same interface as
/// qorechain/build-before-qday workshop-2 QDayVault.
interface IQorePQC {
    function pqcVerify(bytes calldata pubkey, bytes calldata signature, bytes calldata message)
        external view returns (bool valid);

    function pqcKeyStatus(address account)
        external view returns (bool registered, uint8 algorithmId, bytes memory pubkey, bool possessionProven);
}

/// @title PayeeBook
/// @notice The treasury of a small business, paid out by an AI clerk.
///
/// The clerk is an ed25519 key linked to the owner's QoreChain account. The
/// chain lets that key call exactly one function here, `pay` (the account's
/// spending rule lists `0x<this>/0x<pay selector>` in allowed_evm_calls), so
/// whatever the clerk's model is tricked into, it can only ask this contract
/// to pay. This contract then decides, in code:
///
///  - who: only payees the owner approved with an ML-DSA-87 signature,
///    checked on chain by the pqcVerify precompile (the clerk key cannot sign
///    one, and a stolen secp256k1 key cannot either);
///  - how much: a cap per invoice for each payee and a cap per UTC day for the
///    whole book;
///  - how often: at most `maxPaymentsPerDay` payments per UTC day;
///  - what: every payment carries the vendor's own ML-DSA-87 signature over
///    (book, chain, payee, invoice hash, exact amount), checked against the
///    vendor key hash the owner pinned here. The model can choose WHICH signed
///    invoice to pay, never invent one or change its amount;
///  - once: an invoice hash is paid at most once.
contract PayeeBook {
    IQorePQC internal constant PQC_VERIFY = IQorePQC(0x0000000000000000000000000000000000000a01);
    IQorePQC internal constant PQC_KEYS = IQorePQC(0x0000000000000000000000000000000000000a02);

    struct Payee {
        address wallet; // where the money goes
        uint128 maxPerInvoice; // wei (18 decimals on the EVM lane)
        bool active;
        bytes32 vendorKeyHash; // keccak256 of the vendor's ML-DSA-87 public key
    }

    /// The QoreChain account that owns the book and whose registered ML-DSA-87 key approves payees.
    address public immutable owner;
    /// Cap on everything paid out in one UTC day, wei.
    uint256 public immutable dailyCap;
    /// Cap on the number of payments in one UTC day.
    uint256 public immutable maxPaymentsPerDay;

    /// Increases with every payee change, so an owner signature works once.
    uint256 public nonce;
    mapping(bytes32 => Payee) public payees;
    mapping(bytes32 => bool) public invoicePaid;
    /// day => wei paid / number of payments
    mapping(uint256 => uint256) public paidOnDay;
    mapping(uint256 => uint256) public countOnDay;

    event Funded(address indexed from, uint256 amount);
    event PayeeSet(bytes32 indexed id, address wallet, uint128 maxPerInvoice, bool active, bytes32 vendorKeyHash, uint256 nonce);
    event Paid(bytes32 indexed id, bytes32 indexed invoiceHash, address wallet, uint256 amount);

    error NotOwner();
    error OwnerKeyNotRegistered();
    error OwnerKeyNotProven();
    error BadPqcSignature();
    error BadVendorKey();
    error BadVendorSignature();
    error UnknownPayee();
    error ZeroAmount();
    error OverInvoiceCap(uint256 amount, uint256 cap);
    error OverDailyCap(uint256 amount, uint256 left);
    error TooManyPaymentsToday(uint256 max);
    error InvoiceAlreadyPaid(bytes32 invoiceHash);
    error TransferFailed();

    error ZeroOwner();

    constructor(address owner_, uint256 dailyCap_, uint256 maxPaymentsPerDay_) payable {
        if (owner_ == address(0)) revert ZeroOwner();
        owner = owner_;
        dailyCap = dailyCap_;
        maxPaymentsPerDay = maxPaymentsPerDay_;
        if (msg.value > 0) emit Funded(msg.sender, msg.value);
    }

    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    /// The exact bytes the owner signs with ML-DSA-87 to add, change or remove a payee.
    function payeeMessage(bytes32 id, address wallet, uint128 maxPerInvoice, bool active, bytes32 vendorKeyHash, uint256 nonce_)
        public
        view
        returns (bytes memory)
    {
        return abi.encodePacked(
            "QClerk:PayeeBook:setPayee:v1", block.chainid, address(this), id, wallet, maxPerInvoice, active, vendorKeyHash, nonce_
        );
    }

    /// Anyone may submit; only the owner's ML-DSA-87 signature authorises it.
    function setPayee(
        bytes32 id,
        address wallet,
        uint128 maxPerInvoice,
        bool active,
        bytes32 vendorKeyHash,
        bytes calldata mldsaSignature
    ) external {
        (bool registered,, bytes memory pubkey, bool proven) = PQC_KEYS.pqcKeyStatus(owner);
        if (!registered || pubkey.length == 0) revert OwnerKeyNotRegistered();
        if (!proven) revert OwnerKeyNotProven();

        uint256 n = nonce;
        if (!PQC_VERIFY.pqcVerify(pubkey, mldsaSignature, payeeMessage(id, wallet, maxPerInvoice, active, vendorKeyHash, n))) {
            revert BadPqcSignature();
        }
        nonce = n + 1;
        payees[id] = Payee(wallet, maxPerInvoice, active, vendorKeyHash);
        emit PayeeSet(id, wallet, maxPerInvoice, active, vendorKeyHash, n);
    }

    /// What is left of today's cap.
    function leftToday() public view returns (uint256) {
        uint256 spent = paidOnDay[block.timestamp / 1 days];
        return spent >= dailyCap ? 0 : dailyCap - spent;
    }

    /// The exact bytes a vendor signs with ML-DSA-87 to request one payment.
    function payMessage(bytes32 id, bytes32 invoiceHash, uint256 amount) public view returns (bytes memory) {
        return abi.encodePacked("QClerk:PayeeBook:pay:v1", block.chainid, address(this), id, invoiceHash, amount);
    }

    /// The clerk's only door. Called as the owner account (through its linked key).
    function pay(bytes32 id, bytes32 invoiceHash, uint256 amount, bytes calldata vendorPubkey, bytes calldata vendorSignature)
        external
    {
        if (msg.sender != owner) revert NotOwner();
        Payee memory p = payees[id];
        if (!p.active || p.wallet == address(0)) revert UnknownPayee();
        if (amount == 0) revert ZeroAmount();
        if (amount > p.maxPerInvoice) revert OverInvoiceCap(amount, p.maxPerInvoice);
        if (invoicePaid[invoiceHash]) revert InvoiceAlreadyPaid(invoiceHash);
        if (keccak256(vendorPubkey) != p.vendorKeyHash) revert BadVendorKey();
        if (!PQC_VERIFY.pqcVerify(vendorPubkey, vendorSignature, payMessage(id, invoiceHash, amount))) {
            revert BadVendorSignature();
        }

        uint256 day = block.timestamp / 1 days;
        uint256 left = leftToday();
        if (amount > left) revert OverDailyCap(amount, left);
        if (countOnDay[day] >= maxPaymentsPerDay) revert TooManyPaymentsToday(maxPaymentsPerDay);

        invoicePaid[invoiceHash] = true;
        paidOnDay[day] += amount;
        countOnDay[day] += 1;
        emit Paid(id, invoiceHash, p.wallet, amount);

        (bool ok,) = p.wallet.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
