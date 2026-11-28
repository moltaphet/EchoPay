// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test, Vm } from "forge-std/Test.sol";
import { EchoPay } from "../src/EchoPay.sol";

/// @dev Recipient that rejects native transfers.
contract RejectingRecipient {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Recipient that re-enters payInvoice with what it just received.
contract ReentrantRecipient {
    EchoPay internal immutable echo;
    uint256 public targetId;
    bool internal entered;

    constructor(EchoPay _echo) {
        echo = _echo;
    }

    function setTarget(uint256 id) external {
        targetId = id;
    }

    receive() external payable {
        if (entered || targetId == 0) return;
        entered = true;
        if (echo.isPayable(targetId)) {
            uint256 rem = echo.remainingAmount(targetId);
            uint256 amt = msg.value < rem ? msg.value : rem;
            if (amt > 0) echo.payInvoice{ value: amt }(targetId);
        }
    }
}

/// @dev Security / edge-case tests written during the debug pass.
contract EchoPayAuditTest is Test {
    EchoPay internal echo;

    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal payer = makeAddr("payer");
    address internal griefer = makeAddr("griefer");

    uint256 internal constant AMOUNT = 100 ether;

    function setUp() public {
        echo = new EchoPay();
        vm.deal(payer, 10_000 ether);
        vm.deal(griefer, 1 ether);
    }

    function _single(address to) internal pure returns (EchoPay.RecipientShare[] memory s) {
        s = new EchoPay.RecipientShare[](1);
        s[0] = EchoPay.RecipientShare({ account: to, bps: 10_000 });
    }

    function _split(address a, uint16 bpsA, address b)
        internal
        pure
        returns (EchoPay.RecipientShare[] memory s)
    {
        s = new EchoPay.RecipientShare[](2);
        s[0] = EchoPay.RecipientShare({ account: a, bps: bpsA });
        s[1] = EchoPay.RecipientShare({ account: b, bps: 10_000 - bpsA });
    }

    /*//////////////////////////////////////////////////////////////
                    DISPUTE GRIEFING (1-wei payer)
    //////////////////////////////////////////////////////////////*/

    /// A stranger must not be able to freeze an invoice by paying dust.
    function test_dispute_cannotBeGriefedWithDust() public {
        vm.prank(creator);
        uint256 id = echo.createInvoice("Job", AMOUNT, 0, _single(alice), false, 0);

        vm.prank(griefer);
        echo.payInvoice{ value: 1 }(id);

        vm.prank(griefer);
        vm.expectRevert(EchoPay.NotAuthorized.selector);
        echo.raiseDispute(id, "lol");

        // Real payer still settles.
        vm.prank(payer);
        echo.payInvoice{ value: AMOUNT - 1 }(id);
        assertTrue(echo.getInvoice(id).fullyPaid);
    }

    /// A payer who contributed a meaningful share can still dispute.
    function test_dispute_meaningfulPayerCanDispute() public {
        vm.prank(creator);
        uint256 id = echo.createInvoice("Job", AMOUNT, 0, _single(alice), false, 0);

        vm.prank(payer);
        echo.payInvoice{ value: 10 ether }(id);

        vm.prank(payer);
        echo.raiseDispute(id, "Work not delivered");
        assertTrue(echo.getInvoice(id).disputed);
    }

    /// An earlier payer must not lose dispute rights because someone else paid after them.
    function test_dispute_earlierPayerKeepsRight() public {
        vm.prank(creator);
        uint256 id = echo.createInvoice("Job", AMOUNT, 0, _single(alice), false, 0);

        vm.prank(payer);
        echo.payInvoice{ value: 50 ether }(id);

        vm.deal(bob, 100 ether);
        vm.prank(bob);
        echo.payInvoice{ value: 10 ether }(id);

        vm.prank(payer);
        echo.raiseDispute(id, "Work not delivered");
        assertTrue(echo.getInvoice(id).disputed);
    }

    /// Disputes freeze the deadline clock so a dispute can't kill an invoice by itself.
    function test_dispute_extendsDeadlineByFrozenTime() public {
        uint256 deadline = block.timestamp + 2 days;
        vm.prank(creator);
        uint256 id = echo.createInvoice("Job", AMOUNT, deadline, _single(alice), false, 0);

        vm.prank(payer);
        echo.payInvoice{ value: 10 ether }(id);
        vm.prank(payer);
        echo.raiseDispute(id, "hold on");

        vm.warp(block.timestamp + 5 days); // past original deadline while disputed

        vm.prank(creator);
        echo.resolveDispute(id);

        assertTrue(echo.isPayable(id), "invoice died during dispute");
        vm.prank(payer);
        echo.payInvoice{ value: 90 ether }(id);
        assertTrue(echo.getInvoice(id).fullyPaid);
    }

    /*//////////////////////////////////////////////////////////////
                       RECURRING STATE CLARITY
    //////////////////////////////////////////////////////////////*/

    /// After renewal, the parent is marked renewed, not "cancelled".
    function test_renew_parentNotReportedAsCancelled() public {
        vm.prank(creator);
        uint256 id = echo.createInvoice("Sub", AMOUNT, 0, _single(alice), true, 30);
        vm.prank(payer);
        echo.payInvoice{ value: AMOUNT }(id);
        vm.warp(block.timestamp + 30 days);

        vm.prank(creator);
        uint256 child = echo.renewInvoice(id);

        EchoPay.Invoice memory parent = echo.getInvoice(id);
        assertFalse(parent.cancelled, "renewed parent shows as cancelled");
        assertEq(echo.renewedTo(id), child);

        vm.prank(creator);
        vm.expectRevert(EchoPay.AlreadyRenewed.selector);
        echo.renewInvoice(id);
    }

    /*//////////////////////////////////////////////////////////////
                      RECIPIENT BEHAVIOUR
    //////////////////////////////////////////////////////////////*/

    /// Documented limitation: a rejecting recipient makes the invoice unpayable.
    /// The frontend must surface this; the contract reverts cleanly with TransferFailed.
    function test_rejectingRecipient_revertsCleanly() public {
        RejectingRecipient bad = new RejectingRecipient();
        vm.prank(creator);
        uint256 id =
            echo.createInvoice("Bad", AMOUNT, 0, _split(alice, 5_000, address(bad)), false, 0);

        vm.prank(payer);
        vm.expectRevert(EchoPay.TransferFailed.selector);
        echo.payInvoice{ value: 1 ether }(id);

        assertEq(echo.getInvoice(id).amountPaid, 0);
        assertEq(address(echo).balance, 0);
    }

    /// Re-entrancy from a split recipient must not break accounting.
    function test_reentrantRecipient_accountingHolds() public {
        ReentrantRecipient re = new ReentrantRecipient(echo);
        vm.prank(creator);
        uint256 id =
            echo.createInvoice("Re", AMOUNT, 0, _split(alice, 5_000, address(re)), false, 0);
        re.setTarget(id);

        vm.prank(payer);
        echo.payInvoice{ value: 40 ether }(id);

        EchoPay.Invoice memory inv = echo.getInvoice(id);
        assertLe(inv.amountPaid, inv.amount);
        assertEq(address(echo).balance, 0, "contract kept funds");
        // 40 paid by payer + 20 re-paid by the reentrant recipient
        assertEq(inv.amountPaid, 60 ether);
    }

    /// Events must reflect each payment's own running total, in order, even under re-entrancy.
    function test_reentrantRecipient_eventsInOrder() public {
        ReentrantRecipient re = new ReentrantRecipient(echo);
        vm.prank(creator);
        uint256 id =
            echo.createInvoice("Re", AMOUNT, 0, _split(alice, 5_000, address(re)), false, 0);
        re.setTarget(id);

        vm.recordLogs();
        vm.prank(payer);
        echo.payInvoice{ value: 40 ether }(id);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 sig = EchoPay.PaymentReceived.selector;
        uint256[2] memory paidTotals;
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != sig) continue;
            (, uint256 amountPaid,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, bool));
            paidTotals[n++] = amountPaid;
        }
        assertEq(n, 2);
        assertEq(paidTotals[0], 40 ether, "outer payment reported wrong total");
        assertEq(paidTotals[1], 60 ether);
    }

    /*//////////////////////////////////////////////////////////////
                               FUZZ
    //////////////////////////////////////////////////////////////*/

    /// Every wei sent is forwarded; nothing stays in the contract.
    function testFuzz_distributionConservesValue(uint16 bpsA, uint256 pay) public {
        bpsA = uint16(bound(bpsA, 1, 9_999));
        pay = bound(pay, 1, AMOUNT);

        vm.prank(creator);
        uint256 id = echo.createInvoice("F", AMOUNT, 0, _split(alice, bpsA, bob), false, 0);

        uint256 a0 = alice.balance;
        uint256 b0 = bob.balance;
        vm.prank(payer);
        echo.payInvoice{ value: pay }(id);

        assertEq((alice.balance - a0) + (bob.balance - b0), pay);
        assertEq(address(echo).balance, 0);
        // Alice never gets more than her exact pro-rata share.
        assertLe(alice.balance - a0, (pay * bpsA) / 10_000);
    }

    /// Many partial payments never exceed the invoice amount.
    function testFuzz_partialsNeverOverpay(uint256[5] memory parts) public {
        vm.prank(creator);
        uint256 id = echo.createInvoice("P", AMOUNT, 0, _single(alice), false, 0);

        for (uint256 i; i < parts.length; ++i) {
            uint256 rem = echo.remainingAmount(id);
            if (rem == 0) break;
            uint256 p = bound(parts[i], 1, rem);
            vm.prank(payer);
            echo.payInvoice{ value: p }(id);
        }
        EchoPay.Invoice memory inv = echo.getInvoice(id);
        assertLe(inv.amountPaid, inv.amount);
        assertEq(inv.fullyPaid, inv.amountPaid == inv.amount);
    }
}
