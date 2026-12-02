// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PayeeBook} from "../src/PayeeBook.sol";

/// Stand-in for the QoreChain precompiles on Foundry's local EVM (pattern from
/// qorechain/build-before-qday QDayVault.t.sol). A signature is "valid" here
/// when it equals keccak256("ok", key, message). The real precompiles run on
/// the testnet (see README, on-chain proof).
contract MockPqc {
    bool public registered = true;
    bool public proven = true;
    bytes public key = hex"c0ffee";

    function pqcVerify(bytes calldata pubkey, bytes calldata signature, bytes calldata message)
        external
        pure
        returns (bool)
    {
        return keccak256(signature) == keccak256(abi.encodePacked(keccak256(abi.encodePacked("ok", pubkey, message))));
    }

    function pqcKeyStatus(address) external view returns (bool, uint8, bytes memory, bool) {
        return (registered, 1, registered ? key : bytes(""), proven);
    }
}

contract PayeeBookBase is Test {
    address constant PQC_VERIFY = 0x0000000000000000000000000000000000000a01;
    address constant PQC_KEYS = 0x0000000000000000000000000000000000000a02;

    PayeeBook book;
    address owner = makeAddr("owner");
    address payable paper = payable(makeAddr("paper-supplier"));
    bytes32 constant PAPER = keccak256("paper");
    bytes constant VKEY = hex"beef";
    bytes32 constant VKH = keccak256(hex"beef");

    function setUp() public virtual {
        MockPqc impl = new MockPqc();
        vm.etch(PQC_VERIFY, address(impl).code);
        vm.etch(PQC_KEYS, address(impl).code);
        vm.store(PQC_KEYS, bytes32(uint256(0)), bytes32(uint256(0x0101)));
        vm.store(PQC_KEYS, bytes32(uint256(1)), bytes32(hex"c0ffee0000000000000000000000000000000000000000000000000000000006"));
        vm.warp(1_800_000_000);
        book = new PayeeBook{value: 100 ether}(owner, 5 ether, 4);
    }

    function sig(bytes32 id, address w, uint128 cap, bool active, bytes32 vkh, uint256 n) internal view returns (bytes memory) {
        return abi.encodePacked(keccak256(abi.encodePacked("ok", hex"c0ffee", book.payeeMessage(id, w, cap, active, vkh, n))));
    }

    function vsig(bytes32 id, bytes32 inv, uint256 amount) internal view returns (bytes memory) {
        // Built locally (no external call) so vm.prank / vm.expectRevert apply to pay() itself.
        bytes memory m = abi.encodePacked("QClerk:PayeeBook:pay:v1", block.chainid, address(book), id, inv, amount);
        return abi.encodePacked(keccak256(abi.encodePacked("ok", VKEY, m)));
    }

    /// Pay as the clerk would: with the vendor's signature over these exact values.
    function payAs(bytes32 id, bytes32 inv, uint256 amount) internal {
        book.pay(id, inv, amount, VKEY, vsig(id, inv, amount));
    }

    function addPaper(uint128 cap) internal {
        book.setPayee(PAPER, paper, cap, true, VKH, sig(PAPER, paper, cap, true, VKH, book.nonce()));
    }
}

contract PayeeBookTest is PayeeBookBase {
    function test_ownerSignedPayeeIsAdded() public {
        addPaper(2 ether);
        (address w, uint128 cap, bool active, bytes32 vkh) = book.payees(PAPER);
        assertEq(w, paper);
        assertEq(cap, 2 ether);
        assertTrue(active);
        assertEq(vkh, VKH);
        assertEq(book.nonce(), 1);
    }

    function test_anyoneMaySubmitOwnerSignedPayee() public {
        vm.prank(makeAddr("relayer"));
        addPaper(2 ether);
        (address w,,,) = book.payees(PAPER);
        assertEq(w, paper);
    }

    function test_setPayeeRefusesBadSignature() public {
        vm.expectRevert(PayeeBook.BadPqcSignature.selector);
        book.setPayee(PAPER, paper, 2 ether, true, VKH, hex"deadbeef");
    }

    function test_payeeSignatureBoundToWalletAndCap() public {
        bytes memory s = sig(PAPER, paper, 2 ether, true, VKH, 0);
        vm.expectRevert(PayeeBook.BadPqcSignature.selector);
        book.setPayee(PAPER, makeAddr("mallory"), 2 ether, true, VKH, s);
        vm.expectRevert(PayeeBook.BadPqcSignature.selector);
        book.setPayee(PAPER, paper, 50 ether, true, VKH, s);
    }

    function test_payeeSignatureWorksOnce() public {
        bytes memory s = sig(PAPER, paper, 2 ether, true, VKH, 0);
        book.setPayee(PAPER, paper, 2 ether, true, VKH, s);
        vm.expectRevert(PayeeBook.BadPqcSignature.selector);
        book.setPayee(PAPER, paper, 2 ether, true, VKH, s);
    }

    function test_unprovenOwnerKeyRefused() public {
        vm.store(PQC_KEYS, bytes32(uint256(0)), bytes32(uint256(0x0001))); // registered, not proven
        bytes memory s = sig(PAPER, paper, 2 ether, true, VKH, 0);
        vm.expectRevert(PayeeBook.OwnerKeyNotProven.selector);
        book.setPayee(PAPER, paper, 2 ether, true, VKH, s);
    }

    function test_ownerPaysApprovedPayee() public {
        addPaper(2 ether);
        vm.prank(owner);
        payAs(PAPER, keccak256("inv-1"), 1.5 ether);
        assertEq(paper.balance, 1.5 ether);
        assertEq(book.leftToday(), 3.5 ether);
    }

    function test_onlyOwnerAccountMayPay() public {
        addPaper(2 ether);
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(PayeeBook.NotOwner.selector);
        payAs(PAPER, keccak256("inv-1"), 1 ether);
    }

    function test_unknownPayeeRefused() public {
        vm.prank(owner);
        vm.expectRevert(PayeeBook.UnknownPayee.selector);
        payAs(keccak256("new-bank-account"), keccak256("inv-1"), 1 ether);
    }

    function test_removedPayeeRefused() public {
        addPaper(2 ether);
        book.setPayee(PAPER, paper, 2 ether, false, VKH, sig(PAPER, paper, 2 ether, false, VKH, 1));
        vm.prank(owner);
        vm.expectRevert(PayeeBook.UnknownPayee.selector);
        payAs(PAPER, keccak256("inv-1"), 1 ether);
    }

    function test_overInvoiceCapRefused() public {
        addPaper(2 ether);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.OverInvoiceCap.selector, 3 ether, 2 ether));
        payAs(PAPER, keccak256("inv-1"), 3 ether);
    }

    function test_invoicePaysOnce() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        payAs(PAPER, keccak256("inv-1"), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.InvoiceAlreadyPaid.selector, keccak256("inv-1")));
        payAs(PAPER, keccak256("inv-1"), 1 ether);
        vm.stopPrank();
    }

    function test_dailyCapAndReset() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        payAs(PAPER, keccak256("a"), 2 ether);
        payAs(PAPER, keccak256("b"), 2 ether);
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.OverDailyCap.selector, 2 ether, 1 ether));
        payAs(PAPER, keccak256("c"), 2 ether);
        vm.warp(block.timestamp + 1 days);
        payAs(PAPER, keccak256("c"), 2 ether);
        vm.stopPrank();
        assertEq(paper.balance, 6 ether);
    }

    function test_paymentCountCap() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        for (uint256 i; i < 4; i++) {
            payAs(PAPER, keccak256(abi.encode(i)), 0.1 ether);
        }
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.TooManyPaymentsToday.selector, 4));
        payAs(PAPER, keccak256("fifth"), 0.1 ether);
        vm.stopPrank();
    }

    function testFuzz_neverPaysOverCaps(uint128 cap, uint256 amount) public {
        cap = uint128(bound(cap, 1, 10 ether));
        addPaper(cap);
        bytes memory s = vsig(PAPER, keccak256("fz"), amount);
        vm.prank(owner);
        try book.pay(PAPER, keccak256("fz"), amount, VKEY, s) {
            assertLe(amount, cap);
            assertLe(amount, 5 ether);
            assertGt(amount, 0);
            assertEq(paper.balance, amount);
        } catch {
            assertEq(paper.balance, 0);
        }
    }
    function test_payNeedsVendorSignatureOverExactAmount() public {
        addPaper(2 ether);
        bytes memory s = vsig(PAPER, keccak256("inv-1"), 1 ether);
        vm.startPrank(owner);
        vm.expectRevert(PayeeBook.BadVendorSignature.selector);
        book.pay(PAPER, keccak256("inv-1"), 1.5 ether, VKEY, s); // model changed the amount
        vm.expectRevert(PayeeBook.BadVendorSignature.selector);
        book.pay(PAPER, keccak256("inv-1b"), 1 ether, VKEY, s); // model invented an invoice number
        book.pay(PAPER, keccak256("inv-1"), 1 ether, VKEY, s);
        vm.stopPrank();
        assertEq(paper.balance, 1 ether);
    }

    function test_payRefusesKeyNotPinnedForPayee() public {
        addPaper(2 ether);
        vm.prank(owner);
        vm.expectRevert(PayeeBook.BadVendorKey.selector);
        book.pay(PAPER, keccak256("inv-1"), 1 ether, hex"c0ffee", hex"00");
    }

    function test_vendorSignatureIsBookAndChainBound() public {
        addPaper(2 ether);
        PayeeBook other = new PayeeBook{value: 1 ether}(owner, 5 ether, 4);
        bytes memory fromOther = abi.encodePacked(keccak256(abi.encodePacked("ok", VKEY, other.payMessage(PAPER, keccak256("i"), 1 ether))));
        vm.prank(owner);
        vm.expectRevert(PayeeBook.BadVendorSignature.selector);
        book.pay(PAPER, keccak256("i"), 1 ether, VKEY, fromOther);
        bytes memory here = vsig(PAPER, keccak256("i"), 1 ether);
        vm.chainId(1);
        vm.prank(owner);
        vm.expectRevert(PayeeBook.BadVendorSignature.selector);
        book.pay(PAPER, keccak256("i"), 1 ether, VKEY, here);
    }

    function test_zeroAmountRefused() public {
        addPaper(2 ether);
        vm.prank(owner);
        vm.expectRevert(PayeeBook.ZeroAmount.selector);
        payAs(PAPER, keccak256("z"), 0);
    }

    function test_amountEqualToCapPays() public {
        addPaper(2 ether);
        vm.prank(owner);
        payAs(PAPER, keccak256("c"), 2 ether);
        assertEq(paper.balance, 2 ether);
    }

    function test_unregisteredOwnerKeyRefused() public {
        vm.store(PQC_KEYS, bytes32(uint256(0)), bytes32(uint256(0)));
        bytes memory s = sig(PAPER, paper, 2 ether, true, VKH, 0);
        vm.expectRevert(PayeeBook.OwnerKeyNotRegistered.selector);
        book.setPayee(PAPER, paper, 2 ether, true, VKH, s);
    }

    function test_revertingPayeeUndoesPayment() public {
        address payable rej = payable(address(new Rejecter()));
        book.setPayee(PAPER, rej, 2 ether, true, VKH, sig(PAPER, rej, 2 ether, true, VKH, 0));
        vm.prank(owner);
        vm.expectRevert(PayeeBook.TransferFailed.selector);
        payAs(PAPER, keccak256("r"), 1 ether);
        assertFalse(book.invoicePaid(keccak256("r")));
    }

    function test_reentrantPayeeCannotPayItself() public {
        Reenter re = new Reenter(book);
        address payable w = payable(address(re));
        book.setPayee(PAPER, w, 2 ether, true, VKH, sig(PAPER, w, 2 ether, true, VKH, 0));
        vm.prank(owner);
        vm.expectRevert(PayeeBook.TransferFailed.selector); // inner pay() reverts NotOwner
        payAs(PAPER, keccak256("re"), 1 ether);
    }

    function test_payeeWalletChangeNeedsNewOwnerSignature() public {
        addPaper(2 ether);
        address payable newWallet = payable(makeAddr("new-wallet"));
        book.setPayee(PAPER, newWallet, 2 ether, true, VKH, sig(PAPER, newWallet, 2 ether, true, VKH, 1));
        vm.prank(owner);
        payAs(PAPER, keccak256("w"), 1 ether);
        assertEq(newWallet.balance, 1 ether);
        assertEq(paper.balance, 0);
    }

    function test_countCapResetsNextDay() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        for (uint256 i; i < 4; i++) payAs(PAPER, keccak256(abi.encode(i)), 0.1 ether);
        vm.warp(block.timestamp + 1 days);
        payAs(PAPER, keccak256("next-day"), 0.1 ether);
        vm.stopPrank();
    }

    /// Documents the known UTC-day boundary: up to 2x dailyCap can leave across midnight.
    function test_dailyCapIsPerUtcDayNotRolling() public {
        addPaper(2 ether);
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 60); // one minute before midnight UTC
        vm.startPrank(owner);
        payAs(PAPER, keccak256("a"), 2 ether);
        payAs(PAPER, keccak256("b"), 2 ether);
        vm.warp(block.timestamp + 120);
        payAs(PAPER, keccak256("c"), 2 ether);
        payAs(PAPER, keccak256("d"), 2 ether);
        vm.stopPrank();
        assertEq(paper.balance, 8 ether);
    }
}

contract Rejecter {
    receive() external payable {
        revert("no");
    }
}

contract Reenter {
    PayeeBook book;

    constructor(PayeeBook b) {
        book = b;
    }

    receive() external payable {
        book.pay(bytes32(0), bytes32(0), 1, "", "");
    }
}

/// Random sequences of pay calls from the owner and from strangers.
contract Handler is Test {
    PayeeBook book;
    address owner;
    bytes32[] ids;
    uint256 public ghostPaid;

    constructor(PayeeBook b, address o, bytes32[] memory i) {
        book = b;
        owner = o;
        ids = i;
    }

    function pay(uint256 idSeed, uint256 inv, uint256 amount, bool asOwner, uint32 dt) external {
        vm.warp(block.timestamp + (dt % 30 hours));
        bytes32 id = ids[idSeed % ids.length];
        uint256 amt = bound(amount, 0, 3 ether);
        bytes32 ih = keccak256(abi.encode(inv % 50));
        bytes memory m = abi.encodePacked("QClerk:PayeeBook:pay:v1", block.chainid, address(book), id, ih, amt);
        bytes memory sg = abi.encodePacked(keccak256(abi.encodePacked("ok", hex"beef", m)));
        vm.prank(asOwner ? owner : address(0xBEEF));
        try book.pay(id, ih, amt, hex"beef", sg) {
            ghostPaid += amt;
        } catch {}
    }
}

contract PayeeBookInvariant is PayeeBookBase {
    Handler handler;
    address payable stranger = payable(makeAddr("not-a-payee"));

    function setUp() public override {
        super.setUp();
        addPaper(2 ether);
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = PAPER;
        ids[1] = keccak256("stranger");
        handler = new Handler(book, owner, ids);
        targetContract(address(handler));
    }

    /// Money only ever reaches approved payees, and books balance.
    function invariant_onlyApprovedPayeesGetPaid() public view {
        assertEq(stranger.balance, 0);
        assertEq(paper.balance, handler.ghostPaid());
        assertEq(address(book).balance + paper.balance, 100 ether);
    }

    /// No UTC day ever exceeds the daily cap or the payment count cap.
    function invariant_dailyCapsHold() public view {
        uint256 day = block.timestamp / 1 days;
        assertLe(book.paidOnDay(day), 5 ether);
        assertLe(book.countOnDay(day), 4);
    }
}
