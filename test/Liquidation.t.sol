// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
pragma solidity 0.8.39;

import {BaseTest} from "./Base.t.sol";
import {IMarket} from "../interfaces/IMarket.sol";
import {Market} from "../src/Market.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceSource} from "./mocks/MockPriceSource.sol";

contract LiquidationTest is BaseTest {
    uint256 internal incentive;

    function setUp() public override {
        super.setUp();
        incentive = market.liquidationIncentive();
        _deposit(market, lender, 100_000e18);
    }

    function _seizedFor(uint256 repaid, uint256 p) internal view returns (uint256) {
        return (repaid * incentive / WAD) * PRICE_SCALE / p;
    }

    function test_refusedWithinLimit() public {
        _openPosition(borrower, 1e18, 1720e18); // exactly at the limit
        _fund(loan, liquidator, 1000e18, address(market));
        vm.prank(liquidator);
        vm.expectRevert(IMarket.NotLiquidatable.selector);
        market.liquidate(borrower, 100e18);
        // A tiny price fall puts it above the limit.
        price.setPrice(PRICE - 1e30);
        vm.prank(liquidator);
        market.liquidate(borrower, 100e18);
    }

    function test_refusedWithoutLoanOrWithBadArguments() public {
        _fund(loan, liquidator, 1000e18, address(market));
        vm.startPrank(liquidator);
        vm.expectRevert(IMarket.ZeroAddress.selector);
        market.liquidate(address(0), 1);
        vm.expectRevert(IMarket.ZeroAmount.selector);
        market.liquidate(borrower, 0);
        vm.expectRevert(IMarket.NoLoan.selector);
        market.liquidate(borrower, 1);
        vm.stopPrank();
    }

    function test_allowedAboveLimit_collateralEqualsRepayTimesIncentiveAtPrice() public {
        _openPosition(borrower, 1e18, 1700e18);
        uint256 p = PRICE * 9 / 10; // limit becomes 1548 < 1700
        price.setPrice(p);
        uint256 repayAmount = 500e18;
        uint256 expectedSeized = _seizedFor(repayAmount, p);
        _fund(loan, liquidator, repayAmount, address(market));
        vm.expectEmit(true, true, true, true);
        emit IMarket.Liquidated(liquidator, borrower, repayAmount, expectedSeized);
        vm.prank(liquidator);
        (uint256 repaid, uint256 seized) = market.liquidate(borrower, repayAmount);
        assertEq(repaid, repayAmount);
        assertEq(seized, expectedSeized);
        assertEq(coll.balanceOf(liquidator), expectedSeized);
        assertEq(market.collateralOf(borrower), 1e18 - expectedSeized);
        assertEq(market.collateral(), 1e18 - expectedSeized);
        assertApproxEqAbs(market.loanOf(borrower), 1200e18, 1);
        assertEq(market.totalLoss(), 0);
        _assertIdentity(market);
        // The value seized is repay * incentive at the price, to rounding.
        assertApproxEqAbs(seized * p / PRICE_SCALE, repayAmount * incentive / WAD, 1e6);
    }

    function test_repayCappedToWholeLoan() public {
        _openPosition(borrower, 1e18, 1700e18);
        price.setPrice(PRICE * 9 / 10);
        uint256 owed = market.loanOf(borrower);
        (uint256 repaid, uint256 seized) = _liquidate(market, liquidator, borrower, owed * 2);
        assertEq(repaid, owed);
        assertEq(loan.balanceOf(liquidator), owed); // the rest never left the liquidator
        assertEq(market.loanOf(borrower), 0);
        assertEq(market.borrowerCount(), 0);
        assertGt(market.collateralOf(borrower), 0);
        assertEq(seized, _seizedFor(owed, PRICE * 9 / 10));
        _assertIdentity(market);
    }

    /// @dev The most a liquidator is charged when the collateral is worth less than the loan.
    function _coverFor(uint256 held, uint256 p) internal view returns (uint256) {
        uint256 heldValue = (held * p + PRICE_SCALE - 1) / PRICE_SCALE;
        return (heldValue * WAD + incentive - 1) / incentive;
    }

    /// @dev Fault I: repaying an underwater loan in full used to take the whole loan for collateral
    ///      worth less, and write nothing off.
    function test_I_underwaterLoanRepaidInFull_liquidatorPaysOnlyForTheCollateral() public {
        _openPosition(borrower, 1e18, 1700e18);
        uint256 depositsBefore = market.deposits();
        uint256 p = PRICE / 2; // collateral worth 1000 against a loan of 1700
        price.setPrice(p);
        uint256 cover = _coverFor(1e18, p);
        assertLt(cover, 1000e18);
        _fund(loan, liquidator, 1700e18, address(market));
        vm.expectEmit(true, true, true, true);
        emit IMarket.LossWrittenOff(borrower, 1700e18 - cover, 1700e18 - cover, 0);
        vm.prank(liquidator);
        (uint256 repaid, uint256 seized) = market.liquidate(borrower, 1700e18);
        assertEq(repaid, cover);
        assertEq(seized, 1e18);
        assertEq(loan.balanceOf(liquidator), 1700e18 - cover); // the rest never left the liquidator
        // What the liquidator holds is worth the repayment times the incentive, to rounding.
        assertApproxEqAbs(seized * p / PRICE_SCALE, repaid * incentive / WAD, 2);
        assertEq(market.totalLoss(), 1700e18 - cover);
        assertEq(market.deposits(), depositsBefore - (1700e18 - cover));
        assertEq(market.loanOf(borrower), 0);
        assertEq(market.collateralOf(borrower), 0);
        assertEq(market.borrowerCount(), 0);
        _assertIdentity(market);
    }

    /// @dev Fault I: a repayment that buys less than one unit of collateral used to be taken for nothing.
    function test_I_repaymentThatSeizesNothing_refused() public {
        _openPosition(borrower, 1e18, 1700e18);
        price.setPrice(PRICE * 9 / 10);
        _fund(loan, liquidator, 1, address(market));
        vm.prank(liquidator);
        vm.expectRevert(IMarket.NothingSeized.selector);
        market.liquidate(borrower, 1);
        assertEq(loan.balanceOf(liquidator), 1);
    }

    /// @dev Where the collateral is worth at least the loan there is no cap: the whole loan may still
    ///      be repaid for all the collateral, with nothing written off.
    function test_I_collateralWorthAtLeastTheLoan_wholeRepaymentStillTaken() public {
        _openPosition(borrower, 1e18, 1700e18);
        price.setPrice(1750e36); // worth 1750: covers 1700, but not 1700 times the incentive
        (uint256 repaid, uint256 seized) = _liquidate(market, liquidator, borrower, 1700e18);
        assertEq(repaid, 1700e18);
        assertEq(seized, 1e18);
        assertEq(market.totalLoss(), 0);
        assertEq(market.loanOf(borrower), 0);
        _assertIdentity(market);
    }

    function testFuzz_I_liquidatorNeverPaysBeyondTheCollateral(uint256 loanAmount, uint256 p, uint256 repayAmount)
        public
    {
        loanAmount = bound(loanAmount, 1e18, 1720e18);
        _openPosition(borrower, 1e18, loanAmount);
        p = bound(p, 1e30, PRICE);
        price.setPrice(p);
        uint256 owed = market.loanOf(borrower);
        vm.assume(owed > _maxLoan(1e18, p));
        repayAmount = bound(repayAmount, 1, owed * 2);
        _fund(loan, liquidator, repayAmount, address(market));
        vm.prank(liquidator);
        try market.liquidate(borrower, repayAmount) returns (uint256 repaid, uint256 seized) {
            assertGt(seized, 0);
            uint256 heldValue = (1e18 * p + PRICE_SCALE - 1) / PRICE_SCALE;
            if (heldValue < owed) {
                // Underwater: what is seized is worth the repayment times the incentive, to rounding.
                assertLe(repaid, _coverFor(1e18, p));
                assertApproxEqAbs(_seizedFor(repaid, p) > 1e18 ? 1e18 : _seizedFor(repaid, p), seized, 0);
                if (repaid == _coverFor(1e18, p)) {
                    assertEq(seized, 1e18);
                    assertEq(market.totalLoss(), owed - repaid);
                }
            }
            _assertIdentity(market);
        } catch (bytes memory err) {
            assertEq(bytes4(err), IMarket.NothingSeized.selector);
            uint256 toRepay = repayAmount < owed ? repayAmount : owed;
            assertEq(_seizedFor(toRepay, p), 0, "a repayment that seizes collateral was refused");
        }
    }

    function test_lossWrittenOffWhenCollateralRunsOut() public {
        _openPosition(borrower, 1e18, 1700e18);
        uint256 depositsBefore = market.deposits();
        uint256 receiptValueBefore = market.valueOf(1e24);
        // Price halves: collateral worth 1000, loan 1700.
        uint256 p = PRICE / 2;
        price.setPrice(p);
        // The liquidator offers 1000, which would buy collateral worth 1043.8, more than there is. The
        // market takes only what the 1 unit covers at the incentive (958.0) and seizes it all.
        uint256 repayAmount = 1000e18;
        assertGt(_seizedFor(repayAmount, p), 1e18);
        uint256 cover = _coverFor(1e18, p);
        uint256 expectedLoss = 1700e18 - cover;
        _fund(loan, liquidator, repayAmount, address(market));
        vm.expectEmit(true, true, true, true);
        emit IMarket.LossWrittenOff(borrower, expectedLoss, expectedLoss, 0);
        vm.prank(liquidator);
        (uint256 repaid, uint256 seized) = market.liquidate(borrower, repayAmount);
        assertEq(repaid, cover);
        assertEq(seized, 1e18);
        assertEq(market.collateralOf(borrower), 0);
        assertEq(market.loanOf(borrower), 0);
        assertEq(market.loanUnitsOf(borrower), 0);
        assertEq(market.borrowerCount(), 0);
        assertEq(market.loans(), 0);
        assertEq(market.totalLoanUnits(), 0);
        assertEq(market.totalLoss(), expectedLoss);
        assertEq(market.deposits(), depositsBefore - expectedLoss);
        assertLt(market.valueOf(1e24), receiptValueBefore);
        _assertIdentity(market);
    }

    /// @dev A market whose only deposit is fully lent for ten years: the loan has doubled, the fee
    ///      owed is a tenth of the interest, just under 100, and nothing is unlent to pay it from.
    function _marketWithAFeeOwed() internal returns (Market m) {
        m = Market(factory.createMarket(address(loan), address(coll), address(price), 0.5e18, address(linear)));
        _deposit(m, lender2, 1000e18);
        _depositCollateral(m, borrower2, 1e18);
        _borrow(m, borrower2, 1000e18);
        skip(10 * YEAR);
        m.accrue();
        assertEq(m.unlent(), 0);
        assertGt(m.feeOwed(), 99e18);
    }

    /// @dev Fault N: a loss used to reduce the deposits first and the fee owed only once every deposit
    ///      was gone, so the fee on interest a borrower never paid was kept whole at the lenders' cost.
    function test_N_lossSmallerThanTheFeeOwed_leavesTheDepositsWhole() public {
        Market m = _marketWithAFeeOwed();
        // Collateral worth 2200 against a loan of 2000 and a limit of 1100: a liquidator who repays
        // all but 50 takes all the collateral at the incentive, and the 50 left is written off.
        price.setPrice(2200e36);
        uint256 depositsBefore = m.deposits();
        uint256 feeOwedBefore = m.feeOwed();
        uint256 loanBefore = m.loanOf(borrower2);
        uint256 loss = 50e18;
        _fund(loan, liquidator, loanBefore - loss, address(m));
        vm.expectEmit(address(m));
        emit IMarket.LossWrittenOff(borrower2, loss, 0, loss);
        vm.prank(liquidator);
        (, uint256 seized) = m.liquidate(borrower2, loanBefore - loss);
        assertEq(seized, 1e18);
        assertEq(m.loanOf(borrower2), 0);
        assertEq(m.deposits(), depositsBefore, "the lenders lose nothing");
        assertEq(m.totalLoss(), 0);
        assertEq(m.feeWrittenOff(), loss);
        assertEq(m.feeOwed(), feeOwedBefore - loss);
        _assertIdentity(m);
    }

    function test_N_lossLargerThanTheFeeOwed_takesTheFeeOwedFirst() public {
        Market m = _marketWithAFeeOwed();
        uint256 feeOwedBefore = m.feeOwed();
        uint256 depositsBefore = m.deposits();
        uint256 loanBefore = m.loanOf(borrower2);
        price.setPrice(1); // collateral worth nothing
        _fund(loan, liquidator, 1, address(m));
        uint256 loss = loanBefore - 1;
        vm.expectEmit(address(m));
        emit IMarket.LossWrittenOff(borrower2, loss, loss - feeOwedBefore, feeOwedBefore);
        vm.prank(liquidator);
        (uint256 repaid, uint256 seized) = m.liquidate(borrower2, 1);
        assertEq(repaid, 1);
        assertEq(seized, 1e18);
        assertEq(m.feeOwed(), 0, "the fee owed is gone before any deposit is touched");
        assertEq(m.feeWrittenOff(), feeOwedBefore);
        assertEq(m.totalLoss(), loss - feeOwedBefore);
        assertEq(m.deposits(), depositsBefore - (loss - feeOwedBefore));
        assertEq(m.unlent(), 1);
        _assertIdentity(m);
    }

    function test_lossNeverTouchesAnotherMarket() public {
        Market other =
            Market(factory.createMarket(address(loan), address(coll), address(price), 0.5e18, address(linear)));
        _deposit(other, lender2, 5000e18);
        _depositCollateral(other, borrower2, 2e18);
        _borrow(other, borrower2, 1000e18);
        uint256 otherDeposits = other.deposits();
        uint256 otherLoans = other.loans();
        uint256 otherUnlent = other.unlent();
        uint256 otherCollateral = other.collateral();
        uint256 otherValue = other.valueOf(1e24);

        _openPosition(borrower, 1e18, 1700e18);
        price.setPrice(PRICE / 2);
        _liquidate(market, liquidator, borrower, 1000e18);
        assertEq(market.totalLoss(), 1700e18 - _coverFor(1e18, PRICE / 2));

        assertEq(other.totalLoss(), 0);
        assertEq(other.deposits(), otherDeposits);
        assertEq(other.loans(), otherLoans);
        assertEq(other.unlent(), otherUnlent);
        assertEq(other.collateral(), otherCollateral);
        assertEq(other.valueOf(1e24), otherValue);
        assertEq(other.loanOf(borrower2), 1000e18);
        _assertIdentity(other);
    }

    function test_priceZeroOrFailingNeverPermitsLiquidation() public {
        _openPosition(borrower, 1e18, 1700e18);
        _fund(loan, liquidator, 1000e18, address(market));
        price.setPrice(0);
        vm.prank(liquidator);
        vm.expectRevert(IMarket.PriceUnavailable.selector);
        market.liquidate(borrower, 100e18);
        price.setPrice(PRICE);
        price.setReverting(true);
        vm.prank(liquidator);
        vm.expectRevert(IMarket.PriceUnavailable.selector);
        market.liquidate(borrower, 100e18);
        price.setReverting(false);
        price.setMalformed(true);
        vm.prank(liquidator);
        vm.expectRevert(IMarket.PriceUnavailable.selector);
        market.liquidate(borrower, 100e18);
    }

    function test_anyoneCanLiquidate_nobodyCanStopIt() public {
        _openPosition(borrower, 1e18, 1700e18);
        price.setPrice(PRICE * 9 / 10);
        // The borrower, the lender, a stranger: all may liquidate; nobody has a say.
        _liquidate(market, stranger, borrower, 10e18);
        _liquidate(market, lender, borrower, 10e18);
        _liquidate(market, borrower, borrower, 10e18);
        assertEq(coll.balanceOf(stranger), _seizedFor(10e18, PRICE * 9 / 10));
    }

    function test_interestAccruedMakesLoanLiquidatable() public {
        _openPosition(borrower, 1e18, 1720e18); // at the limit
        skip(1 days);
        assertGt(market.loanOf(borrower), 1720e18);
        (bool ok, address[] memory who,,) = market.loansAboveLimit(0, 10);
        assertTrue(ok);
        assertEq(who.length, 1);
        _liquidate(market, liquidator, borrower, 1e18);
    }

    function testFuzz_liquidation(uint256 loanAmount, uint256 priceDrop, uint256 repayAmount) public {
        loanAmount = bound(loanAmount, 1e18, 1720e18);
        priceDrop = bound(priceDrop, 1, 99);
        _openPosition(borrower, 1e18, loanAmount);
        uint256 p = PRICE * (100 - priceDrop) / 100;
        price.setPrice(p);
        uint256 owed = market.loanOf(borrower);
        bool above = owed > _maxLoan(1e18, p);
        repayAmount = bound(repayAmount, 1, owed * 2);
        _fund(loan, liquidator, repayAmount, address(market));
        if (!above) {
            vm.prank(liquidator);
            vm.expectRevert(IMarket.NotLiquidatable.selector);
            market.liquidate(borrower, repayAmount);
            return;
        }
        uint256 collBefore = market.collateral();
        uint256 depositsBefore = market.deposits();
        // The repayment taken: the amount offered, never above the loan, and never above what the
        // collateral covers when it is worth less than the loan.
        uint256 toRepay = repayAmount < owed ? repayAmount : owed;
        if ((1e18 * p + PRICE_SCALE - 1) / PRICE_SCALE < owed && toRepay > _coverFor(1e18, p)) {
            toRepay = _coverFor(1e18, p);
        }
        if (_seizedFor(toRepay, p) == 0) {
            vm.prank(liquidator);
            vm.expectRevert(IMarket.NothingSeized.selector);
            market.liquidate(borrower, repayAmount);
            return;
        }
        vm.prank(liquidator);
        (uint256 repaid, uint256 seized) = market.liquidate(borrower, repayAmount);
        assertEq(repaid, toRepay);
        uint256 expected = _seizedFor(repaid, p);
        if (expected >= 1e18) {
            assertEq(seized, 1e18);
            assertEq(market.collateralOf(borrower), 0);
            assertEq(market.loanOf(borrower), 0);
            assertEq(market.totalLoss(), depositsBefore - market.deposits());
        } else {
            assertEq(seized, expected);
            assertEq(market.totalLoss(), 0);
        }
        assertEq(coll.balanceOf(liquidator), seized);
        assertEq(market.collateral(), collBefore - seized);
        _assertIdentity(market);
    }
}
