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
    bytes32 constant VKH = keccak256("vendor-ml-dsa-key");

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
        book.pay(PAPER, keccak256("inv-1"), 1.5 ether);
        assertEq(paper.balance, 1.5 ether);
        assertEq(book.leftToday(), 3.5 ether);
    }

    function test_onlyOwnerAccountMayPay() public {
        addPaper(2 ether);
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(PayeeBook.NotOwner.selector);
        book.pay(PAPER, keccak256("inv-1"), 1 ether);
    }

    function test_unknownPayeeRefused() public {
        vm.prank(owner);
        vm.expectRevert(PayeeBook.UnknownPayee.selector);
        book.pay(keccak256("new-bank-account"), keccak256("inv-1"), 1 ether);
    }

    function test_removedPayeeRefused() public {
        addPaper(2 ether);
        book.setPayee(PAPER, paper, 2 ether, false, VKH, sig(PAPER, paper, 2 ether, false, VKH, 1));
        vm.prank(owner);
        vm.expectRevert(PayeeBook.UnknownPayee.selector);
        book.pay(PAPER, keccak256("inv-1"), 1 ether);
    }

    function test_overInvoiceCapRefused() public {
        addPaper(2 ether);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.OverInvoiceCap.selector, 3 ether, 2 ether));
        book.pay(PAPER, keccak256("inv-1"), 3 ether);
    }

    function test_invoicePaysOnce() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        book.pay(PAPER, keccak256("inv-1"), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.InvoiceAlreadyPaid.selector, keccak256("inv-1")));
        book.pay(PAPER, keccak256("inv-1"), 1 ether);
        vm.stopPrank();
    }

    function test_dailyCapAndReset() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        book.pay(PAPER, keccak256("a"), 2 ether);
        book.pay(PAPER, keccak256("b"), 2 ether);
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.OverDailyCap.selector, 2 ether, 1 ether));
        book.pay(PAPER, keccak256("c"), 2 ether);
        vm.warp(block.timestamp + 1 days);
        book.pay(PAPER, keccak256("c"), 2 ether);
        vm.stopPrank();
        assertEq(paper.balance, 6 ether);
    }

    function test_paymentCountCap() public {
        addPaper(2 ether);
        vm.startPrank(owner);
        for (uint256 i; i < 4; i++) {
            book.pay(PAPER, keccak256(abi.encode(i)), 0.1 ether);
        }
        vm.expectRevert(abi.encodeWithSelector(PayeeBook.TooManyPaymentsToday.selector, 4));
        book.pay(PAPER, keccak256("fifth"), 0.1 ether);
        vm.stopPrank();
    }

    function testFuzz_neverPaysOverCaps(uint128 cap, uint256 amount) public {
        cap = uint128(bound(cap, 1, 10 ether));
        addPaper(cap);
        vm.prank(owner);
        try book.pay(PAPER, keccak256("fz"), amount) {
            assertLe(amount, cap);
            assertLe(amount, 5 ether);
            assertGt(amount, 0);
            assertEq(paper.balance, amount);
        } catch {
            assertEq(paper.balance, 0);
        }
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
        vm.prank(asOwner ? owner : address(0xBEEF));
        try book.pay(id, keccak256(abi.encode(inv % 50)), bound(amount, 0, 3 ether)) {
            ghostPaid += bound(amount, 0, 3 ether);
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
