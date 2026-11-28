// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { EchoPay } from "../src/EchoPay.sol";

/// @dev Shared fixtures for EchoPay tests.
abstract contract EchoPayBase is Test {
    EchoPay internal echo;

    address internal creator = makeAddr("creator");
    address internal arbiter = makeAddr("arbiter");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal payer = makeAddr("payer");
    address internal payer2 = makeAddr("payer2");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant AMOUNT = 100 ether;
    uint256 internal constant REVIEW = 3 days;

    function setUp() public virtual {
        echo = new EchoPay();
        vm.deal(payer, 10_000 ether);
        vm.deal(payer2, 10_000 ether);
        vm.deal(stranger, 10 ether);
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

    /// @dev Invoice to alice with an arbiter and a 3-day review period.
    function _create() internal returns (uint256 id) {
        vm.prank(creator);
        id = echo.createInvoice("Job", AMOUNT, 0, _single(alice), arbiter, REVIEW, false, 0);
    }

    function _createWith(
        uint256 deadline,
        EchoPay.RecipientShare[] memory splits,
        address arb,
        uint256 review,
        bool recurring,
        uint32 interval
    ) internal returns (uint256 id) {
        vm.prank(creator);
        id = echo.createInvoice("Job", AMOUNT, deadline, splits, arb, review, recurring, interval);
    }

    function _pay(address from, uint256 id, uint256 value) internal {
        vm.prank(from);
        echo.payInvoice{ value: value }(id);
    }

    function _status(uint256 id) internal view returns (EchoPay.Status) {
        return echo.getInvoice(id).status;
    }

    function _withdraw(address who) internal returns (uint256 got) {
        uint256 before = who.balance;
        vm.prank(who);
        echo.withdraw();
        got = who.balance - before;
    }

    function _claim(address who, uint256 id) internal returns (uint256 got) {
        uint256 before = who.balance;
        vm.prank(who);
        echo.claimRefund(id);
        got = who.balance - before;
    }
}
