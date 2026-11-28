// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { EchoPay } from "../src/EchoPay.sol";
import { EchoPayBase } from "./Base.t.sol";

/// @dev Recipient that rejects native transfers.
contract RejectingRecipient {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Tries to re-enter withdraw / claimRefund while receiving funds.
contract Reenterer {
    EchoPay internal immutable echo;
    uint256 public invoiceId;
    uint256 public hits;
    bool public useClaim;

    constructor(EchoPay _echo) {
        echo = _echo;
    }

    function pay(uint256 id) external payable {
        invoiceId = id;
        echo.payInvoice{ value: msg.value }(id);
    }

    function attackWithdraw() external {
        useClaim = false;
        echo.withdraw();
    }

    function attackClaim() external {
        useClaim = true;
        echo.claimRefund(invoiceId);
    }

    receive() external payable {
        if (hits++ > 0) return;
        if (useClaim) {
            try echo.claimRefund(invoiceId) { } catch { }
        } else {
            try echo.withdraw() { } catch { }
        }
    }
}

/// @notice Attack scenarios and fuzz tests for EchoPay v2.
contract EchoPayAuditTest is EchoPayBase {
    /// A dust payer cannot freeze the invoice with a dispute.
    function test_attack_dustDispute() public {
        uint256 id = _create();
        _pay(stranger, id, 1);

        vm.prank(stranger);
        vm.expectRevert(EchoPay.NotAuthorized.selector);
        echo.raiseDispute(id, "grief");
        assertFalse(echo.canDispute(id, stranger));
    }

    /// A dust co-payer cannot cut the main payer's review period short.
    function test_attack_dustEarlyRelease() public {
        uint256 id = _create();
        _pay(stranger, id, 1);
        _pay(payer, id, AMOUNT - 1);

        vm.prank(stranger);
        vm.expectRevert(EchoPay.ReviewPeriodActive.selector);
        echo.release(id);

        // The main payer can still dispute.
        vm.prank(payer);
        echo.raiseDispute(id, "not delivered");
    }

    /// A recipient that rejects USDC can no longer block payment or the other recipients.
    function test_attack_rejectingRecipientCannotBlock() public {
        RejectingRecipient bad = new RejectingRecipient();
        uint256 id = _createWith(0, _split(alice, 5000, address(bad)), address(0), 0, false, 0);

        _pay(payer, id, AMOUNT);
        echo.release(id);

        assertEq(_withdraw(alice), 50 ether);
        vm.prank(address(bad));
        vm.expectRevert(EchoPay.TransferFailed.selector);
        echo.withdraw(); // only the bad recipient is affected
        assertEq(echo.pendingWithdrawal(address(bad)), 50 ether);
    }

    /// Re-entering withdraw pays out only once.
    function test_attack_reenterWithdraw() public {
        Reenterer r = new Reenterer(echo);
        uint256 id = _createWith(0, _single(address(r)), address(0), 0, false, 0);
        _pay(payer, id, AMOUNT);
        echo.release(id);

        // Extra funds sitting in the contract that an attacker would try to drain.
        uint256 other = _create();
        _pay(payer2, other, 50 ether);

        r.attackWithdraw();
        assertEq(address(r).balance, AMOUNT);
        assertEq(address(echo).balance, 50 ether);
    }

    /// Re-entering claimRefund pays out only once.
    function test_attack_reenterClaim() public {
        Reenterer r = new Reenterer(echo);
        vm.deal(address(this), AMOUNT);
        uint256 id = _create();
        r.pay{ value: 60 ether }(id);
        _pay(payer, id, 40 ether);

        vm.prank(creator);
        echo.refund(id);

        r.attackClaim();
        assertEq(address(r).balance, 60 ether);
        assertEq(_claim(payer, id), 40 ether);
        assertEq(address(echo).balance, 0);
    }

    /// The arbiter cannot route funds to itself: it is neither a recipient nor a payer.
    function test_attack_arbiterCannotTakeFunds() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        echo.raiseDispute(id, "x");

        vm.prank(arbiter);
        echo.resolveDispute(id, 0);

        assertEq(echo.pendingWithdrawal(arbiter), 0);
        assertEq(echo.claimableRefund(id, arbiter), 0);
        vm.prank(arbiter);
        vm.expectRevert(EchoPay.NothingToClaim.selector);
        echo.withdraw();
    }

    /// A payer cannot dispute after the review period by first withdrawing and re-raising.
    function test_attack_disputeCannotOutliveReview() public {
        uint256 id = _create();
        _pay(payer, id, AMOUNT);
        vm.prank(payer);
        echo.raiseDispute(id, "x");
        vm.prank(payer);
        echo.withdrawDispute(id);

        vm.warp(block.timestamp + REVIEW);
        vm.prank(payer);
        vm.expectRevert(EchoPay.ReviewPeriodOver.selector);
        echo.raiseDispute(id, "again");
    }

    /*//////////////////////////////////////////////////////////////
                                 FUZZ
    //////////////////////////////////////////////////////////////*/

    /// Refund shares never exceed the pool, and rounding dust is at most 1 wei per payer.
    function testFuzz_refundSharesBounded(uint256 a, uint256 b, uint16 refundBps) public {
        a = bound(a, 10 ether, 90 ether); // payer holds >= 10% so it can dispute
        b = AMOUNT - a;
        refundBps = uint16(bound(refundBps, 0, 10_000));

        uint256 id = _create();
        _pay(payer, id, a);
        _pay(payer2, id, b);
        vm.prank(payer);
        echo.raiseDispute(id, "x");
        vm.prank(arbiter);
        echo.resolveDispute(id, refundBps);

        uint256 pool = (AMOUNT * refundBps) / 10_000;
        uint256 got;
        if (echo.claimableRefund(id, payer) > 0) got += _claim(payer, id);
        if (echo.claimableRefund(id, payer2) > 0) got += _claim(payer2, id);
        uint256 released = echo.pendingWithdrawal(alice);

        assertLe(got, pool);
        assertLe(pool - got, 2);
        assertEq(released, AMOUNT - pool);
        assertEq(address(echo).balance, (pool - got) + released); // dust + unwithdrawn
    }

    /// Split release credits exactly the escrow.
    function testFuzz_releaseConservesValue(uint16 bpsA, uint256 amount) public {
        bpsA = uint16(bound(bpsA, 1, 9999));
        amount = bound(amount, 1, 1000 ether);

        vm.prank(creator);
        uint256 id =
            echo.createInvoice("F", amount, 0, _split(alice, bpsA, bob), address(0), 0, false, 0);
        _pay(payer, id, amount);
        echo.release(id);

        assertEq(echo.pendingWithdrawal(alice) + echo.pendingWithdrawal(bob), amount);
        assertLe(echo.pendingWithdrawal(alice), (amount * bpsA) / 10_000);
    }
}

/*//////////////////////////////////////////////////////////////
                          INVARIANTS
//////////////////////////////////////////////////////////////*/

/// @dev Drives random sequences of actions against a handful of invoices.
contract Handler is Test {
    EchoPay public echo;
    address public creator = makeAddr("h-creator");
    address public arbiter = makeAddr("h-arbiter");
    address[3] public payers;
    address[2] public recipients;
    uint256[] public ids;

    constructor(EchoPay _echo) {
        echo = _echo;
        payers = [makeAddr("p0"), makeAddr("p1"), makeAddr("p2")];
        recipients = [makeAddr("r0"), makeAddr("r1")];
        for (uint256 i; i < 3; ++i) {
            vm.deal(payers[i], 1_000_000 ether);
        }
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function create(uint256 amount, uint256 review, bool withArbiter, uint256 deadlineIn) external {
        if (ids.length >= 6) return;
        amount = bound(amount, 1 ether, 1000 ether);
        review = bound(review, 0, 10 days);
        deadlineIn = bound(deadlineIn, 0, 20 days);
        EchoPay.RecipientShare[] memory s = new EchoPay.RecipientShare[](2);
        s[0] = EchoPay.RecipientShare({ account: recipients[0], bps: 7000 });
        s[1] = EchoPay.RecipientShare({ account: recipients[1], bps: 3000 });
        vm.prank(creator);
        ids.push(
            echo.createInvoice(
                "h",
                amount,
                deadlineIn == 0 ? 0 : block.timestamp + deadlineIn,
                s,
                withArbiter ? arbiter : address(0),
                review,
                false,
                0
            )
        );
    }

    function _id(uint256 seed) internal view returns (uint256) {
        return ids[seed % ids.length];
    }

    function pay(uint256 seed, uint256 who, uint256 value) external {
        if (ids.length == 0) return;
        uint256 id = _id(seed);
        if (!echo.isPayable(id)) return;
        uint256 rem = echo.remainingAmount(id);
        value = bound(value, 1, rem);
        vm.prank(payers[who % 3]);
        echo.payInvoice{ value: value }(id);
    }

    function release(uint256 seed, uint256 who) external {
        if (ids.length == 0) return;
        vm.prank(payers[who % 3]);
        try echo.release(_id(seed)) { } catch { }
    }

    function refund(uint256 seed) external {
        if (ids.length == 0) return;
        vm.prank(creator);
        try echo.refund(_id(seed)) { } catch { }
    }

    function dispute(uint256 seed, uint256 who) external {
        if (ids.length == 0) return;
        vm.prank(payers[who % 3]);
        try echo.raiseDispute(_id(seed), "h") { } catch { }
    }

    function withdrawDispute(uint256 seed, uint256 who) external {
        if (ids.length == 0) return;
        vm.prank(payers[who % 3]);
        try echo.withdrawDispute(_id(seed)) { } catch { }
    }

    function resolve(uint256 seed, uint16 bps) external {
        if (ids.length == 0) return;
        vm.prank(arbiter);
        try echo.resolveDispute(_id(seed), uint16(bound(bps, 0, 10_000))) { } catch { }
    }

    function staleRefund(uint256 seed) external {
        if (ids.length == 0) return;
        try echo.refundStaleDispute(_id(seed)) { } catch { }
    }

    function claim(uint256 seed, uint256 who) external {
        if (ids.length == 0) return;
        vm.prank(payers[who % 3]);
        try echo.claimRefund(_id(seed)) { } catch { }
    }

    function withdraw(uint256 who) external {
        vm.prank(recipients[who % 2]);
        try echo.withdraw() { } catch { }
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 15 days));
    }

    /// @dev Everything the contract still owes someone.
    function totalOwed() external view returns (uint256 owed) {
        for (uint256 i; i < ids.length; ++i) {
            owed += echo.escrowed(ids[i]);
            for (uint256 p; p < 3; ++p) {
                owed += echo.claimableRefund(ids[i], payers[p]);
            }
        }
        owed += echo.pendingWithdrawal(recipients[0]) + echo.pendingWithdrawal(recipients[1]);
    }

    function maxDust() external view returns (uint256) {
        return ids.length * 3; // at most 1 wei of rounding per payer per invoice
    }
}

contract EchoPayInvariantTest is Test {
    EchoPay internal echo;
    Handler internal handler;

    function setUp() public {
        echo = new EchoPay();
        handler = new Handler(echo);
        targetContract(address(handler));
    }

    /// The contract always holds enough to pay everything it owes, with only rounding dust left.
    function invariant_solvent() public view {
        uint256 bal = address(echo).balance;
        uint256 owed = handler.totalOwed();
        assertGe(bal, owed, "insolvent");
        assertLe(bal - owed, handler.maxDust(), "funds leaked");
    }

    /// Paid never exceeds amount; escrow only exists while Open, Funded or Disputed.
    function invariant_invoiceConsistency() public view {
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            uint256 id = handler.ids(i);
            EchoPay.Invoice memory inv = echo.getInvoice(id);
            assertLe(inv.amountPaid, inv.amount);
            if (
                inv.status == EchoPay.Status.Released || inv.status == EchoPay.Status.Refunded
                    || inv.status == EchoPay.Status.Resolved
            ) {
                assertEq(echo.escrowed(id), 0);
            } else {
                assertEq(echo.escrowed(id), inv.amountPaid);
            }
        }
    }
}
