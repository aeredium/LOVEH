// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
pragma solidity 0.8.39;

import {BaseTest} from "./Base.t.sol";
import {IMarket} from "../interfaces/IMarket.sol";

/// @notice Fault M: the virtual loan units take their part of every accrual and no borrower holds
///         them, so loans used to stay recorded, and to go on accruing, after the last borrower had
///         repaid. Every test here that carries the letter fails without the repair.
contract RemainderTest is BaseTest {
    function setUp() public override {
        super.setUp();
        _deposit(market, lender, 1000e18);
    }

    function _growLoans(uint256 accruals, uint256 yearsEach) internal {
        for (uint256 i = 0; i < accruals; ++i) {
            skip(yearsEach * YEAR);
            market.accrue();
        }
    }

    function test_M_lastRepaymentLeavesNoLoanWithoutABorrower() public {
        _openPosition(borrower, 1e18, 1000e18);
        _growLoans(1, 20);

        uint256 recorded = market.loans();
        uint256 charged = market.loanOf(borrower);
        uint256 unowed = recorded - charged;
        assertEq(unowed, 1, "the loans tripled, so the virtual units hold one unit no borrower owes");
        uint256 depositsBefore = market.deposits();
        uint256 feeOwedBefore = market.feeOwed();

        _fund(loan, stranger, charged, address(market));
        vm.expectEmit(address(market));
        emit IMarket.LossWrittenOff(address(0), unowed, unowed, 0);
        vm.prank(stranger);
        market.repay(charged, borrower);

        assertEq(market.totalLoanUnits(), 0);
        assertEq(market.borrowerCount(), 0);
        assertEq(market.loans(), 0, "no loan is recorded without a borrower");
        assertEq(market.deposits(), depositsBefore - unowed);
        assertEq(market.feeOwed(), feeOwedBefore);
        assertEq(market.totalLoss(), unowed);
        assertEq(market.feeWrittenOff(), 0);
        _assertIdentity(market);

        // Nothing is left to accrue on.
        uint256 interestBefore = market.totalInterest();
        _growLoans(1, 10);
        assertEq(market.loans(), 0);
        assertEq(market.totalInterest(), interestBefore);
        assertEq(market.feeOwed(), feeOwedBefore);
    }

    function test_M_afterLongGrowth_everyClaimIsPaidInFull() public {
        _openPosition(borrower, 1e18, 1000e18);
        _growLoans(40, 10);

        uint256 charged = market.loanOf(borrower);
        uint256 unowed = market.loans() - charged;
        assertGt(unowed, 1e12, "the loans grew 2^40, and so did what no borrower owes");

        _repay(market, stranger, charged, borrower);
        assertEq(market.loans(), 0);
        assertEq(market.totalLoss(), unowed);
        _assertIdentity(market);

        // The lender leaves with every receipt and the fee owed is still paid in full: before the
        // repair the last claim paid came up short by what no borrower owed.
        uint256 feeOwed = market.feeOwed();
        uint256 receipts = receipt.balanceOf(lender);
        vm.prank(lender);
        market.withdraw(receipts, lender);
        assertEq(receipt.totalSupply(), 0);
        assertEq(market.feeOwed(), 0, "the fee is paid in full");
        assertEq(loan.balanceOf(feeRecipient), feeOwed);
        _assertIdentity(market);
    }

    function test_M_writeOffOfTheLastLoanLeavesNoRemainder() public {
        _openPosition(borrower, 1e18, 1000e18);
        _growLoans(1, 20);
        // The loan is 3000 against collateral worth 2000: a liquidator who pays what the collateral
        // covers takes it all and the rest of the loan is written off.
        uint256 owed = market.loanOf(borrower);
        _liquidate(market, liquidator, borrower, owed);

        assertEq(market.totalLoanUnits(), 0);
        assertEq(market.collateralOf(borrower), 0);
        assertEq(market.loans(), 0, "the write-off of the last loan leaves nothing recorded");
        _assertIdentity(market);
    }

    function test_M_nothingIsClearedWhileAnotherLoanIsOpen() public {
        _openPosition(borrower, 1e18, 500e18);
        _openPosition(borrower2, 1e18, 500e18);
        _growLoans(1, 20);

        _repay(market, stranger, market.loanOf(borrower), borrower);
        assertEq(market.loanUnitsOf(borrower), 0);
        assertGt(market.loans(), 0);
        assertEq(market.totalLoss(), 0, "nothing is written off while a borrower remains");

        _repay(market, stranger, market.loanOf(borrower2), borrower2);
        assertEq(market.totalLoanUnits(), 0);
        assertEq(market.loans(), 0);
        assertGt(market.totalLoss(), 0);
        _assertIdentity(market);
    }

    function test_repaymentWithNothingUnowed_writesNothingOff() public {
        _openPosition(borrower, 1e18, 1000e18);
        skip(30 days);
        _repay(market, stranger, market.loanOf(borrower), borrower);
        assertEq(market.loans(), 0);
        assertEq(market.totalLoss(), 0);
        assertEq(market.feeWrittenOff(), 0);
    }
}
