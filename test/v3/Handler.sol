// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";

/**
 * Invariant handler.
 *
 * The fuzzer drives these functions in random order with random arguments.
 * Everything that would otherwise revert is bounded or guarded here, so the
 * sequences stay long and actually explore state rather than bouncing off
 * input validation.
 *
 * Ghost variables track what the handler believes should be true, so the
 * invariants can compare the contract against an independent account of its
 * own history rather than against itself.
 */
contract Handler is Test {
    LaunchPadV3 public pad;
    address[] public tokens;
    address[] public actors;

    // ── ghosts ──
    uint256 public ghost_quoteIn;      // every wei sent into buys
    uint256 public ghost_quoteOut;     // every wei paid out on sells
    uint256 public ghost_refunded;     // every wei refunded on a final buy
    uint256 public ghost_feesClaimed;  // every wei claimed out of fee pots
    uint256 public ghost_seeded;       // every wei handed to the router
    uint256 public ghost_graduations;
    uint256 public ghost_buys;
    uint256 public ghost_sells;
    uint256 public ghost_rejectedBuys;

    mapping(address => bool) public everGraduated;
    mapping(address => uint256) public ghost_tokensOut;  // token -> units delivered

    uint256 private constant E18 = 1e18;

    modifier countCall(bool isBuy) {
        _;
        if (isBuy) ghost_buys++;
        else ghost_sells++;
    }

    constructor(LaunchPadV3 _pad, address[] memory _actors) {
        pad = _pad;
        actors = _actors;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _token(uint256 seed) internal view returns (address) {
        if (tokens.length == 0) return address(0);
        return tokens[seed % tokens.length];
    }

    function tokenCount() external view returns (uint256) {
        return tokens.length;
    }

    function allTokens() external view returns (address[] memory) {
        return tokens;
    }

    /* ───────────────────────── actions ───────────────────────── */

    function launch(uint256 actorSeed, uint96 target) external {
        if (tokens.length >= 4) return; // keep sequences focused
        address who = _actor(actorSeed);
        // Small enough that a realistic number of buys can fill a curve.
        // With a 20 ether target no sequence ever graduated, and the
        // graduation invariants all passed vacuously.
        uint256 t = bound(target, 0.5 ether, 4 ether);

        vm.prank(who);
        try pad.launch("H", "H", "", t) returns (address tok) {
            tokens.push(tok);
        } catch {}
    }

    function buy(uint256 actorSeed, uint256 tokenSeed, uint96 amount) external countCall(true) {
        address tok = _token(tokenSeed);
        if (tok == address(0)) return;
        address who = _actor(actorSeed);

        uint256 amt = bound(amount, 1e9, 3 ether);
        if (who.balance < amt) return;

        uint256 balBefore = who.balance;
        vm.prank(who);
        try pad.buy{value: amt}(tok, 0, address(0)) returns (uint256 out) {
            uint256 spent = balBefore - who.balance;
            ghost_quoteIn += spent;
            if (spent < amt) ghost_refunded += amt - spent;
            ghost_tokensOut[tok] += out;

            if (_graduated(tok) && !everGraduated[tok]) {
                everGraduated[tok] = true;
                ghost_graduations++;
            }
        } catch {
            ghost_rejectedBuys++;
        }
    }

    function sell(uint256 actorSeed, uint256 tokenSeed, uint16 pct) external countCall(false) {
        address tok = _token(tokenSeed);
        if (tok == address(0)) return;
        address who = _actor(actorSeed);

        uint256 held = CurveToken(tok).balanceOf(who);
        if (held == 0) return;
        uint256 amt = (held * bound(pct, 1, 10_000)) / 10_000;
        if (amt == 0) return;

        uint256 balBefore = who.balance;
        vm.startPrank(who);
        CurveToken(tok).approve(address(pad), amt);
        try pad.sell(tok, amt, 0, address(0)) {
            ghost_quoteOut += who.balance - balBefore;
            ghost_tokensOut[tok] -= amt;
        } catch {}
        vm.stopPrank();
    }

    /**
     * Deliberately pushes one token to graduation.
     *
     * Left to chance the fuzzer never got there: buys scatter across tokens,
     * the wallet cap throttles the opening window, and the min-curve-time gate
     * blocks early completion. Without this the LP-burn and
     * graduation-is-terminal invariants were vacuous, which is worse than
     * useless — a green suite that proves nothing about the riskiest path.
     */
    function graduateToken(uint256 actorSeed, uint256 tokenSeed) external {
        address tok = _token(tokenSeed);
        if (tok == address(0) || _graduated(tok)) return;
        address who = _actor(actorSeed);

        // past both gates
        vm.warp(vm.getBlockTimestamp() + 601);

        uint256 amt = 30 ether;
        if (who.balance < amt) return;

        uint256 balBefore = who.balance;
        vm.prank(who);
        try pad.buy{value: amt}(tok, 0, address(0)) returns (uint256 out) {
            uint256 spent = balBefore - who.balance;
            ghost_quoteIn += spent;
            if (spent < amt) ghost_refunded += amt - spent;
            ghost_tokensOut[tok] += out;
            if (_graduated(tok) && !everGraduated[tok]) {
                everGraduated[tok] = true;
                ghost_graduations++;
            }
        } catch {
            ghost_rejectedBuys++;
        }
    }

    /// Time moves forward only — the opening tax and the curve-time gate both
    /// depend on it, and a fuzzer that could rewind would prove nothing.
    function warp(uint32 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 400));
    }

    function claimCreatorFees(uint256 actorSeed) external {
        address who = _actor(actorSeed);
        uint256 owed = pad.creatorFees(who);
        if (owed == 0) return;
        vm.prank(who);
        try pad.claimCreatorFees() {
            ghost_feesClaimed += owed;
        } catch {}
    }

    function withdrawProtocolFees() external {
        uint256 owed = pad.protocolFees();
        if (owed == 0) return;
        try pad.withdrawProtocolFees() {
            ghost_feesClaimed += owed;
        } catch {}
    }

    function setCreatorFee(uint256 actorSeed, uint256 tokenSeed, uint16 fee) external {
        address tok = _token(tokenSeed);
        if (tok == address(0)) return;
        vm.prank(_actor(actorSeed));
        try pad.setCreatorFee(tok, uint16(bound(fee, 0, 100))) {} catch {}
    }

    /// The owner exercising its entire surface. Invariants must still hold.
    function adminPoke(uint256 seed, uint256 actorSeed) external {
        vm.startPrank(pad.owner());
        try pad.setFeeRecipient(_actor(actorSeed)) {} catch {}
        try pad.setLaunchFee(seed % 0.01 ether) {} catch {}
        try pad.setWalletCapBps(uint16(seed % 10_001)) {} catch {}
        try pad.setMinCurveSeconds(uint32(seed % 1 days)) {} catch {}
        try pad.setFeeSplitCaps(uint16(seed % 10_001), uint16(seed % 9_999), uint16(seed % 5_000)) {} catch {}
        // The fee is off again afterwards, so the launches here keep working.
        try pad.setLaunchFee(0) {} catch {}
        vm.stopPrank();
    }

    /* ───────────────────────── views ───────────────────────── */

    function _curve(address tok)
        internal
        view
        returns (uint128 vQuote, uint128 vBase, uint128 realBase, uint128 realQuote)
    {
        (vQuote, vBase, realBase, realQuote,,,,,,) = pad.curves(tok);
    }

    function _graduated(address tok) internal view returns (bool g) {
        (,,,,,, g,,,) = pad.curves(tok);
    }

    function curveReserves() external view returns (uint256 total) {
        for (uint256 i; i < tokens.length; ++i) {
            (,,, uint128 rq) = _curve(tokens[i]);
            total += rq;
        }
    }

    function owedFees() external view returns (uint256 total) {
        total = pad.protocolFees();
        for (uint256 i; i < actors.length; ++i) {
            total += pad.creatorFees(actors[i]);
            total += pad.referrerFees(actors[i]);
        }
    }

    function receiveSeeded(uint256 amount) external {
        ghost_seeded += amount;
    }

    receive() external payable {}
}
