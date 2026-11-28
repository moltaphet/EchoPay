// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { EchoPay } from "../src/EchoPay.sol";
import { EchoPayBase } from "./Base.t.sol";

/// @notice Core lifecycle tests for EchoPay v2 (escrow).
contract EchoPayTest is EchoPayBase {
    /*//////////////////////////////////////////////////////////////
                                CREATE
    //////////////////////////////////////////////////////////////*/

    function test_create_storesEverything() public {
        uint256 deadline = block.timestamp + 7 days;
        uint256 id = _createWith(deadline, _split(alice, 6000, bob), arbiter, REVIEW, true, 30);

        EchoPay.Invoice memory inv = echo.getInvoice(id);
        assertEq(inv.id, 1);
        assertEq(inv.creator, creator);
        assertEq(inv.arbiter, arbiter);
        assertEq(inv.amount, AMOUNT);
        assertEq(inv.deadline, deadline);
        assertEq(inv.reviewPeriod, REVIEW);
        assertEq(uint8(inv.status), uint8(EchoPay.Status.Open));
        assertTrue(inv.recurring);
        assertEq(inv.intervalDays, 30);
        assertEq(echo.getSplits(id).length, 2);
        assertEq(echo.totalInvoices(), 1);
    }

    function test_create_validation() public {
        vm.startPrank(creator);

        vm.expectRevert(EchoPay.InvalidDescription.selector);
        echo.createInvoice("", AMOUNT, 0, _single(alice), address(0), 0, false, 0);

        vm.expectRevert(EchoPay.InvalidAmount.selector);
        echo.createInvoice("x", 0, 0, _single(alice), address(0), 0, false, 0);

        vm.expectRevert(EchoPay.InvalidDeadline.selector);
        echo.createInvoice("x", AMOUNT, block.timestamp, _single(alice), address(0), 0, false, 0);

        vm.expectRevert(EchoPay.InvalidReviewPeriod.selector);
        echo.createInvoice("x", AMOUNT, 0, _single(alice), address(0), 91 days, false, 0);

        vm.expectRevert(EchoPay.InvalidSplits.selector);
        echo.createInvoice("x", AMOUNT, 0, _split(alice, 6000, alice), address(0), 0, false, 0);

        vm.expectRevert(EchoPay.InvalidArbiter.selector);
        echo.createInvoice("x", AMOUNT, 0, _single(alice), creator, 0, false, 0);

        vm.expectRevert(EchoPay.InvalidArbiter.selector);
        echo.createInvoice("x", AMOUNT, 0, _single(alice), alice, 0, false, 0);

        vm.expectRevert(EchoPay.InvalidInterval.selector);
        echo.createInvoice("x", AMOUNT, 0, _single(alice), address(0), 0, true, 0);

        vm.expectRevert(EchoPay.InvalidInterval.selector);
        echo.createInvoice("x", AMOUNT, 0, _single(alice), address(0), 0, false, 7);

        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                           PAY → ESCROW
    //////////////////////////////////////////////////////////////*/

    function test_pay_holdsFundsInEscrow() public {
        uint256 id = _create();
        uint256 aliceBefore = alice.balance;

        _pay(payer, id, 40 ether);
        assertEq(echo.escrowed(id), 40 ether);
        assertEq(address(echo).balance, 40 ether);
        assertEq(alice.balance, aliceBefore, "recipient paid before release");
        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Open));

        _pay(payer, id, 60 ether);
        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Funded));
        assertEq(echo.releasableAt(id), block.timestamp + REVIEW);
    }

    function test_pay_rejectsOverpayAndZero() public {
        uint256 id = _create();
        vm.prank(payer);
        vm.expectRevert(EchoPay.PaymentTooLarge.selector);
        echo.payInvoice{ value: AMOUNT + 1 }(id);

        vm.prank(payer);
        vm.expectRevert(EchoPay.PaymentTooSmall.selector);
        echo.payInvoice{ value: 0 }(id);
    }

    function test_pay_rejectsAfterFunded() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        vm.expectRevert(EchoPay.WrongStatus.selector);
        echo.payInvoice{ value: 1 }(id);
    }

    /*//////////////////////////////////////////////////////////////
                               RELEASE
    //////////////////////////////////////////////////////////////*/

    function test_release_byPayerEarly() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);

        vm.prank(payer);
        echo.release(id);

        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Released));
        assertEq(echo.pendingWithdrawal(alice), AMOUNT);
        assertEq(_withdraw(alice), AMOUNT);
        assertEq(address(echo).balance, 0);
    }

    function test_release_byAnyoneAfterReview() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);

        vm.prank(stranger);
        vm.expectRevert(EchoPay.ReviewPeriodActive.selector);
        echo.release(id);

        vm.warp(block.timestamp + REVIEW);
        vm.prank(stranger);
        echo.release(id);
        assertEq(echo.pendingWithdrawal(alice), AMOUNT);
    }

    function test_release_zeroReviewIsImmediate() public {
        uint256 id = _createWith(0, _single(alice), address(0), 0, false, 0);
        _pay(payer, id, AMOUNT);
        vm.prank(stranger);
        echo.release(id);
        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Released));
    }

    function test_release_splitsWithRemainderToLast() public {
        uint256 id = _createWith(0, _split(alice, 3333, bob), address(0), 0, false, 0);
        _pay(payer, id, AMOUNT);
        echo.release(id);

        uint256 a = echo.pendingWithdrawal(alice);
        uint256 b = echo.pendingWithdrawal(bob);
        assertEq(a, (AMOUNT * 3333) / 10_000);
        assertEq(a + b, AMOUNT);
    }

    function test_withdraw_nothing() public {
        vm.prank(alice);
        vm.expectRevert(EchoPay.NothingToClaim.selector);
        echo.withdraw();
    }

    /*//////////////////////////////////////////////////////////////
                               REFUND
    //////////////////////////////////////////////////////////////*/

    function test_refund_byCreator_proRata() public {
        uint256 id = _create();
        _pay(payer, id, 70 ether);
        _pay(payer2, id, 30 ether);

        vm.prank(creator);
        echo.refund(id);
        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Refunded));

        assertEq(_claim(payer, id), 70 ether);
        assertEq(_claim(payer2, id), 30 ether);
        assertEq(address(echo).balance, 0);

        vm.prank(payer);
        vm.expectRevert(EchoPay.NothingToClaim.selector);
        echo.claimRefund(id);
    }

    function test_refund_strangerOnlyWhenExpired() public {
        uint256 id =
            _createWith(block.timestamp + 1 days, _single(alice), arbiter, REVIEW, false, 0);
        _pay(payer, id, 50 ether);

        vm.prank(stranger);
        vm.expectRevert(EchoPay.NotAuthorized.selector);
        echo.refund(id);

        vm.warp(block.timestamp + 2 days);
        assertTrue(echo.isExpired(id));

        vm.prank(stranger);
        echo.refund(id);
        assertEq(_claim(payer, id), 50 ether);
    }

    function test_refund_creatorCannotRefundReleased() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        echo.release(id);

        vm.prank(creator);
        vm.expectRevert(EchoPay.WrongStatus.selector);
        echo.refund(id);
    }

    function test_refund_creatorCancelsUnpaidInvoice() public {
        uint256 id = _create();
        vm.prank(creator);
        echo.refund(id);
        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Refunded));
        assertFalse(echo.isPayable(id));
    }

    /*//////////////////////////////////////////////////////////////
                               DISPUTES
    //////////////////////////////////////////////////////////////*/

    function test_dispute_arbiterSplits() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);

        vm.prank(payer);
        echo.raiseDispute(id, "Half the work missing");
        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Disputed));
        (address by,,, string memory reason) = echo.getDispute(id);
        assertEq(by, payer);
        assertEq(reason, "Half the work missing");

        vm.prank(arbiter);
        echo.resolveDispute(id, 4000); // 40% back to payer

        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Resolved));
        assertEq(echo.claimableRefund(id, payer), 40 ether);
        assertEq(_claim(payer, id), 40 ether);
        assertEq(_withdraw(alice), 60 ether);
        assertEq(address(echo).balance, 0);
    }

    function test_dispute_onlyArbiterResolves() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        echo.raiseDispute(id, "x");

        vm.prank(creator);
        vm.expectRevert(EchoPay.NotArbiter.selector);
        echo.resolveDispute(id, 0);

        vm.prank(arbiter);
        vm.expectRevert(EchoPay.InvalidBps.selector);
        echo.resolveDispute(id, 10_001);
    }

    function test_dispute_requiresArbiter() public {
        uint256 id = _createWith(0, _single(alice), address(0), REVIEW, false, 0);
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        vm.expectRevert(EchoPay.NoArbiter.selector);
        echo.raiseDispute(id, "x");
    }

    function test_dispute_blocksPaymentAndRelease() public {
        uint256 id = _create();
        _pay(payer, id, 20 ether);
        vm.prank(payer);
        echo.raiseDispute(id, "x");

        vm.prank(payer2);
        vm.expectRevert(EchoPay.WrongStatus.selector);
        echo.payInvoice{ value: 1 ether }(id);

        vm.prank(payer);
        vm.expectRevert(EchoPay.WrongStatus.selector);
        echo.release(id);
    }

    function test_dispute_notAfterReviewPeriod() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.warp(block.timestamp + REVIEW);
        vm.prank(payer);
        vm.expectRevert(EchoPay.ReviewPeriodOver.selector);
        echo.raiseDispute(id, "too late");
    }

    function test_dispute_withdrawRestoresClock() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        uint256 endsAt = echo.releasableAt(id);

        vm.warp(block.timestamp + 1 days);
        vm.prank(payer);
        echo.raiseDispute(id, "checking");

        vm.warp(block.timestamp + 5 days);
        vm.prank(payer2);
        vm.expectRevert(EchoPay.NotAuthorized.selector);
        echo.withdrawDispute(id);

        vm.prank(payer);
        echo.withdrawDispute(id);

        assertEq(uint8(_status(id)), uint8(EchoPay.Status.Funded));
        assertEq(echo.releasableAt(id), endsAt + 5 days, "frozen time not credited");
    }

    function test_dispute_creatorConcedesWithRefund() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        echo.raiseDispute(id, "x");

        vm.prank(creator);
        echo.refund(id);
        assertEq(_claim(payer, id), AMOUNT);
        (address by,,,) = echo.getDispute(id);
        assertEq(by, address(0), "dispute not cleared");
    }

    function test_dispute_staleRefundsPayers() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        echo.raiseDispute(id, "x");

        vm.warp(block.timestamp + 29 days);
        vm.expectRevert(EchoPay.DisputeNotStale.selector);
        echo.refundStaleDispute(id);

        vm.warp(block.timestamp + 1 days);
        vm.prank(stranger);
        echo.refundStaleDispute(id);
        assertEq(_claim(payer, id), AMOUNT);
    }

    /*//////////////////////////////////////////////////////////////
                              RECURRING
    //////////////////////////////////////////////////////////////*/

    function test_recurring_renewAfterRelease() public {
        uint256 id = _createWith(0, _single(alice), arbiter, REVIEW, true, 30);
        _pay(payer, id, AMOUNT);

        vm.prank(creator);
        vm.expectRevert(EchoPay.WrongStatus.selector);
        echo.renewInvoice(id); // not released yet

        vm.prank(payer);
        echo.release(id);

        vm.prank(creator);
        vm.expectRevert(EchoPay.RenewalNotReady.selector);
        echo.renewInvoice(id);

        vm.warp(block.timestamp + 30 days);
        vm.prank(creator);
        uint256 child = echo.renewInvoice(id);

        EchoPay.Invoice memory c = echo.getInvoice(child);
        assertEq(c.parentId, id);
        assertEq(c.arbiter, arbiter);
        assertEq(c.reviewPeriod, REVIEW);
        assertEq(uint8(c.status), uint8(EchoPay.Status.Open));
        assertEq(echo.renewedTo(id), child);

        vm.prank(creator);
        vm.expectRevert(EchoPay.AlreadyRenewed.selector);
        echo.renewInvoice(id);
    }

    function test_recurring_cancelStopsRenewal() public {
        uint256 id = _createWith(0, _single(alice), arbiter, REVIEW, true, 1);
        vm.prank(creator);
        echo.cancelRecurring(id);

        _pay(payer, id, AMOUNT); // still payable
        vm.prank(payer);
        echo.release(id);
        vm.warp(block.timestamp + 2 days);

        vm.prank(creator);
        vm.expectRevert(EchoPay.RecurringCancelled.selector);
        echo.renewInvoice(id);
    }

    /*//////////////////////////////////////////////////////////////
                                STATS
    //////////////////////////////////////////////////////////////*/

    function test_creatorStats() public {
        uint256 a = _create(); // released
        uint256 b = _create(); // refunded
        uint256 c = _create(); // funded
        _create(); // open

        _pay(payer, a, AMOUNT);
        vm.prank(payer);
        echo.release(a);

        _pay(payer, b, 10 ether);
        vm.prank(creator);
        echo.refund(b);

        _pay(payer, c, AMOUNT);

        EchoPay.CreatorStats memory s = echo.getCreatorStats(creator);
        assertEq(s.invoiceCount, 4);
        assertEq(s.releasedCount, 1);
        assertEq(s.refundedCount, 1);
        assertEq(s.fundedCount, 1);
        assertEq(s.openCount, 1);
        assertEq(s.totalReleased, AMOUNT);
        assertEq(s.totalRefunded, 10 ether);
        assertEq(s.inEscrow, AMOUNT);
        assertEq(echo.getMyInvoices(creator).length, 4);
    }
}
