// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {IMarket} from "../../interfaces/IMarket.sol";
import {Market} from "../../src/Market.sol";
import {ReceiptToken} from "../../src/ReceiptToken.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockPriceSource} from "../mocks/MockPriceSource.sol";

/// @notice Drives one market through random sequences of every action: deposit, withdraw, collateral
///         in and out, borrow, repay, liquidate, payFee, accrue, time passing, price moves and price
///         outages. Records ghosts the invariants check.
contract Handler is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PRICE_SCALE = 1e36;
    uint256 internal constant VIRTUAL_LOAN_UNITS = 1e6;

    Market public market;
    MockERC20 public loan;
    MockERC20 public coll;
    MockPriceSource public price;
    ReceiptToken public receipt;
    uint256 public immutable basePrice;

    address[] public actors;
    address public liquidator = makeAddr("liquidator");

    // ghosts
    uint256 public calls;
    uint256 public successes;
    address public lastBorrowerActor;
    bool public lastWasBorrowerAction;
    uint256 public ghostLossEvents;
    uint256 public ghostUnowedCleared;
    uint256 public ghostLiquidations;
    uint256 public ghostBorrows;
    uint256 public ghostDeposits;
    uint256 public ghostCollateralDeposits;
    uint256 public ghostFeePaidByHandler;
    bool public ghostLossExceededDeposits;

    constructor(Market market_, MockPriceSource price_, uint256 basePrice_) {
        market = market_;
        loan = MockERC20(market_.loanToken());
        coll = MockERC20(market_.collateralToken());
        price = price_;
        receipt = ReceiptToken(market_.receiptToken());
        basePrice = basePrice_;
        for (uint256 i = 0; i < 4; ++i) {
            address a = makeAddr(string.concat("actor", vm.toString(i)));
            actors.push(a);
            vm.startPrank(a);
            loan.approve(address(market), type(uint256).max);
            coll.approve(address(market), type(uint256).max);
            vm.stopPrank();
        }
        vm.startPrank(liquidator);
        loan.approve(address(market), type(uint256).max);
        vm.stopPrank();
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    // ------------------------------------------------------------------ helpers

    modifier countCall() {
        ++calls;
        lastWasBorrowerAction = false;
        _;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _rawPrice() internal view returns (uint256) {
        if (price.reverting() || price.malformed()) return 0;
        (bool ok, bytes memory data) = address(price).staticcall(abi.encodeWithSignature("price()"));
        if (!ok || data.length < 32) return 0;
        return abi.decode(data, (uint256));
    }

    // ------------------------------------------------------------------ actions

    function deposit(uint256 seed, uint256 amount) external countCall {
        address a = _actor(seed);
        amount = bound(amount, 1, 1_000_000e18);
        loan.mint(a, amount);
        vm.prank(a);
        try market.deposit(amount, a) {
            ++successes;
            ++ghostDeposits;
        } catch {}
    }

    function withdraw(uint256 seed, uint256 fraction) external countCall {
        address a = _actor(seed);
        uint256 bal = receipt.balanceOf(a);
        if (bal == 0) return;
        uint256 amount = bound(fraction, 1, bal);
        vm.prank(a);
        try market.withdraw(amount, a) {
            ++successes;
        } catch {}
    }

    function depositCollateral(uint256 seed, uint256 amount) external countCall {
        address a = _actor(seed);
        amount = bound(amount, 1, 1000e18);
        coll.mint(a, amount);
        vm.prank(a);
        try market.depositCollateral(amount, a) {
            ++successes;
            ++ghostCollateralDeposits;
        } catch {}
    }

    function withdrawCollateral(uint256 seed, uint256 fraction) external countCall {
        address a = _actor(seed);
        uint256 held = market.collateralOf(a);
        if (held == 0) return;
        uint256 amount = bound(fraction, 1, held);
        vm.prank(a);
        try market.withdrawCollateral(amount, a) {
            ++successes;
            lastWasBorrowerAction = true;
            lastBorrowerActor = a;
        } catch {}
    }

    function borrow(uint256 seed, uint256 fraction) external countCall {
        address a = _actor(seed);
        (bool ok, uint256 cap) = market.borrowableOf(a);
        if (!ok) {
            require(cap == 0, "borrowable with no price must be zero");
            vm.prank(a);
            try market.borrow(1, a) {
                revert("borrow with no price must fail");
            } catch {}
            return;
        }
        // Prefer an actor with room to borrow, so borrowing actually happens often. The room is what
        // `borrow` will accept at this block: within the limit after both roundings, and within the
        // unlent balance.
        for (uint256 i = 0; i < actors.length; ++i) {
            address candidate = actors[(seed % actors.length + i) % actors.length];
            (, uint256 candidateRoom) = market.borrowableOf(candidate);
            if (candidateRoom != 0) {
                a = candidate;
                cap = candidateRoom;
                break;
            }
        }
        require(cap <= market.unlent(), "borrowable above the unlent balance");
        // Mostly within reach, sometimes deliberately above the limit to prove the refusal.
        uint256 amount = fraction % 10 == 0 ? bound(fraction, cap + 1, cap + 1e24) : bound(fraction, 0, cap);
        if (amount == 0) return;
        vm.prank(a);
        try market.borrow(amount, a) {
            ++successes;
            ++ghostBorrows;
            lastWasBorrowerAction = true;
            lastBorrowerActor = a;
            require(amount <= cap, "borrow above the limit or unlent succeeded");
        } catch {
            require(amount > cap, "borrow within the limit failed");
        }
    }

    function repay(uint256 seed, uint256 fraction) external countCall {
        address a = _actor(seed);
        address target = _actor(fraction);
        uint256 owed = market.loanOf(target);
        if (owed == 0) return;
        uint256 amount = bound(fraction, 1, owed + owed / 10);
        loan.mint(a, amount);
        uint256 writtenOffBefore = market.totalLoss() + market.feeWrittenOff();
        uint256 unowedAtMost = _virtualPart();
        vm.prank(a);
        try market.repay(amount, target) {
            ++successes;
            // A repayment writes off only what no borrower owes, and only by burning the last loan unit.
            uint256 writtenOff = market.totalLoss() + market.feeWrittenOff() - writtenOffBefore;
            if (writtenOff != 0) {
                ++ghostUnowedCleared;
                require(market.totalLoanUnits() == 0, "written off on a repayment with a loan still open");
                require(writtenOff <= unowedAtMost, "more written off than no borrower owed");
            }
        } catch {}
    }

    /// @dev The part of the loans the virtual loan units hold, rounded up: the most that no borrower
    ///      owes, and so the most a repayment may write off when it burns the last loan unit.
    function _virtualPart() internal view returns (uint256) {
        uint256 units = market.totalLoanUnits() + VIRTUAL_LOAN_UNITS;
        return (VIRTUAL_LOAN_UNITS * (market.loans() + 1) + units - 1) / units;
    }

    function liquidate(uint256 seed, uint256 fraction) external countCall {
        address target = _actor(seed);
        // Prefer a borrower actually above the limit, if there is one; otherwise prove the refusal.
        (bool okAll, address[] memory above,,) = market.loansAboveLimit(0, 16);
        if (okAll && above.length != 0 && seed % 4 != 0) target = above[seed % above.length];
        uint256 owed = market.loanOf(target);
        if (owed == 0) return;
        uint256 amount = bound(fraction, 1, owed);
        loan.mint(liquidator, amount);
        (bool ok, uint256 maxLoan) = market.maxLoanOf(target);
        bool liquidatable = ok && owed > maxLoan;
        uint256 depositsBefore = market.deposits();
        uint256 lossBefore = market.totalLoss();
        uint256 feeWrittenBefore = market.feeWrittenOff();
        uint256 unowedAtMost = _virtualPart();
        vm.prank(liquidator);
        try market.liquidate(target, amount) {
            ++successes;
            ++ghostLiquidations;
            require(liquidatable, "liquidation of a sound loan succeeded");
            if (market.totalLoss() > lossBefore || market.feeWrittenOff() > feeWrittenBefore) {
                ++ghostLossEvents;
                // With collateral left, the only loss is what no borrower owed, written off because
                // the last loan unit was burned, and never more than the virtual units' part.
                if (market.collateralOf(target) != 0) {
                    require(market.totalLoanUnits() == 0, "loss without exhausted collateral");
                    require(
                        market.totalLoss() + market.feeWrittenOff() - lossBefore - feeWrittenBefore <= unowedAtMost,
                        "more written off than no borrower owed"
                    );
                }
                require(market.loanOf(target) == 0, "loss with loan remaining");
            }
            if (market.feeWrittenOff() > feeWrittenBefore) {
                ghostLossExceededDeposits = true;
                require(market.deposits() == 0, "fee written off while deposits remain");
                require(market.totalLoss() - lossBefore == depositsBefore, "fee written off before every deposit");
            }
        } catch (bytes memory err) {
            if (!liquidatable) return;
            require(bytes4(err) == IMarket.NothingSeized.selector, "liquidation of an unsound loan failed");
            _requireNothingToSeize(target, owed, amount);
        }
    }

    /// @dev An unsound loan is refused only when the repayment would seize no collateral, and never
    ///      when the collateral is worth less than the loan and the repayment reaches what it covers.
    function _requireNothingToSeize(address target, uint256 owed, uint256 amount) internal view {
        uint256 p = price.price();
        uint256 incentive = market.liquidationIncentive();
        uint256 heldValue = (market.collateralOf(target) * p + PRICE_SCALE - 1) / PRICE_SCALE;
        require(
            heldValue >= owed || amount < (heldValue * WAD + incentive - 1) / incentive,
            "a repayment at the cap was refused"
        );
        require((amount * incentive / WAD) * PRICE_SCALE / p == 0, "a repayment that seizes collateral was refused");
    }

    function payFee() external countCall {
        uint256 before = loan.balanceOf(market.feeRecipient());
        uint256 paid = market.payFee();
        ++successes;
        ghostFeePaidByHandler += paid;
        require(loan.balanceOf(market.feeRecipient()) == before + paid, "fee not received");
    }

    function accrue() external countCall {
        market.accrue();
        ++successes;
    }

    function warp(uint256 secs) external countCall {
        secs = bound(secs, 1, 30 days);
        vm.warp(block.timestamp + secs);
        ++successes;
    }

    function movePrice(uint256 pct) external countCall {
        pct = bound(pct, 20, 180);
        uint256 current = _rawPrice();
        if (current == 0) current = basePrice;
        uint256 next = current * pct / 100;
        if (next < basePrice / 1000) next = basePrice / 1000;
        if (next > basePrice * 1000) next = basePrice * 1000;
        price.setReverting(false);
        price.setMalformed(false);
        price.setPrice(next);
        ++successes;
    }

    function priceCrash(uint256 pct) external countCall {
        pct = bound(pct, 5, 70);
        uint256 current = _rawPrice();
        if (current == 0) current = basePrice;
        uint256 next = current * pct / 100;
        if (next < basePrice / 1000) next = basePrice / 1000;
        price.setReverting(false);
        price.setMalformed(false);
        price.setPrice(next);
        ++successes;
    }

    function priceOutage(uint256 kind) external countCall {
        kind = kind % 6;
        if (kind == 0) {
            price.setPrice(0);
        } else if (kind == 1) {
            price.setReverting(true);
        } else if (kind == 2) {
            price.setMalformed(true);
        } else {
            // Half the time the outage ends instead.
            price.setReverting(false);
            price.setMalformed(false);
            if (_rawPrice() == 0) price.setPrice(basePrice);
        }
        ++successes;
    }

    function donate(uint256 amount) external countCall {
        // Tokens sent directly to the market are credited to nobody; the handler records them so the
        // balance identity can account for them.
        amount = bound(amount, 1, 1e24);
        loan.mint(address(market), amount);
        ghostDonations += amount;
        ++successes;
    }

    uint256 public ghostDonations;
}
