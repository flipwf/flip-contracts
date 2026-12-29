// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolLauncherV3} from "contracts/v3/PoolLauncherV3.sol";
import {TaxToken} from "contracts/v3/TaxToken.sol";
import {PlainToken} from "contracts/v3/PlainToken.sol";
import {IUniswapV2Pair} from "contracts/v3/Dex.sol";
import {MockWETH} from "contracts/Mocks.sol";

interface IRealPair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function token0() external view returns (address);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

interface IRealFactory2 {
    function createPair(address a, address b) external returns (address);
    function getPair(address a, address b) external view returns (address);
}

/// A creator contract that refuses ETH, to show tax payouts still go through.
contract NoEthCreator {
    receive() external payable {
        revert("no");
    }

    function launch(PoolLauncherV3 l) external payable returns (address) {
        return l.launch{value: msg.value}("NoEth", "NOETH", "", 0, 0);
    }

    function distribute(PoolLauncherV3 l, address t) external {
        l.distributeTax(t, 0);
    }
}

/**
 * Pool Launch, against the real Uniswap V2 factory and pair bytecode.
 */
contract V3PoolLauncherTest is Test {
    PoolLauncherV3 internal L;
    address internal weth;
    address internal factory;
    address internal owner = address(this);
    address internal treasury = makeAddr("treasury");
    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function setUp() public {
        bytes memory code = vm.parseBytes(vm.readFile("test/fixtures/UniswapV2Factory.hex"));
        bytes memory init = abi.encodePacked(code, abi.encode(address(0)));
        address f;
        assembly {
            f := create(0, add(init, 0x20), mload(init))
        }
        require(f != address(0), "factory deploy failed");
        factory = f;
        weth = address(new MockWETH());
        L = new PoolLauncherV3(factory, weth, treasury, 0.01 ether, 0, address(this));
        vm.deal(creator, 100 ether);
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
    }

    function _launch(uint256 liq, uint256 buyValue) internal returns (TaxToken t) {
        vm.prank(creator);
        t = TaxToken((L.launch{value: liq + buyValue}("Pool Coin", "POOL", "ipfs://x", buyValue, 0)));
    }

    function _reserves(TaxToken t) internal view returns (uint256 rT, uint256 rW) {
        address pair = L.pairOf(address(t));
        (uint112 r0, uint112 r1,) = IRealPair(pair).getReserves();
        (rT, rW) = IRealPair(pair).token0() == address(t) ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    // ───────────────────────── launch ─────────────────────────

    function test_launch_seedsPoolAndBurnsLp() public {
        TaxToken t = _launch(1 ether, 0);
        assertEq(t.totalSupply(), 1_000_000_000 ether);
        (uint256 rT, uint256 rW) = _reserves(t);
        assertEq(rT, 1_000_000_000 ether, "whole supply in the pool");
        assertEq(rW, 1 ether, "creator's ETH in the pool");
        IRealPair p = IRealPair(L.pairOf(address(t)));
        assertEq(p.balanceOf(DEAD) + 1000, p.totalSupply(), "all LP burned except Uniswap's minimum");
        assertEq(p.balanceOf(creator), 0);
        assertEq(L.taxOf(address(t)), 0, "tax-free by default");
        assertTrue(L.isPoolToken(address(t)));
        assertEq(t.balanceOf(address(L)), 0, "launcher keeps nothing");
    }

    function test_launch_openingBuyIsTaxFreeAndFirst() public {
        L.setTax(500, 5000);
        TaxToken t = _launch(1 ether, 0.5 ether);
        uint256 got = t.balanceOf(creator);
        assertGt(got, 0);
        assertEq(t.pendingTax(), 0, "opening buy pays no tax");
        // Same as a plain swap of 0.5 ETH into a 1 ETH / 1B pool.
        uint256 b = 0.5 ether; uint256 expect = (b * 997 * 1_000_000_000 ether) / (1 ether * 1000 + b * 997);
        assertEq(got, expect);
    }

    function test_launch_rejectsTooLittleLiquidity() public {
        vm.prank(creator);
        vm.expectRevert(PoolLauncherV3.NotEnoughLiquidity.selector);
        L.launch{value: 0.001 ether}("A", "A", "", 0, 0);
    }

    function test_launch_rejectsBadNames() public {
        vm.startPrank(creator);
        vm.expectRevert(PoolLauncherV3.BadName.selector);
        L.launch{value: 1 ether}("", "A", "", 0, 0);
        vm.expectRevert(PoolLauncherV3.BadName.selector);
        L.launch{value: 1 ether}("A", "ABCDEFGHIJKLMNOPQ", "", 0, 0);
        vm.stopPrank();
    }

    function test_launch_feeAccrues() public {
        L.setLaunchFee(0.002 ether, 0.01 ether);
        vm.prank(creator);
        address t = L.launch{value: 1.002 ether}("A", "A", "", 0, 0);
        (, uint256 rW) = _reserves(TaxToken(t));
        assertEq(rW, 1 ether);
        assertEq(L.protocolFees(), 0.002 ether);
        L.claimFees();
        assertEq(treasury.balance, 0.002 ether);
    }

    function test_launch_survivesPreCreatedPairWithDonation() public {
        // Predict the next clone address and front-run createPair + a WETH donation.
        address next = vm.computeCreateAddress(address(L), vm.getNonce(address(L)));
        address pair = IRealFactory2(factory).createPair(next, weth);
        MockWETH(payable(weth)).deposit{value: 0.3 ether}();
        MockWETH(payable(weth)).transfer(pair, 0.3 ether);

        TaxToken t = _launch(1 ether, 0);
        assertEq(address(t), next);
        assertEq(L.pairOf(address(t)), pair);
        (uint256 rT, uint256 rW) = _reserves(t);
        assertEq(rT, 1_000_000_000 ether);
        assertEq(rW, 1.3 ether, "the donation is just extra depth");
    }

    // ───────────────────────── trading ─────────────────────────

    function test_buyAndSell_noTax_withSiteFee() public {
        L.setTradeFeeBps(50);
        TaxToken t = _launch(1 ether, 0);
        (uint256 q,) = L.quoteBuy(address(t), 0.1 ether);
        vm.prank(alice);
        uint256 got = L.buy{value: 0.1 ether}(address(t), q, block.timestamp);
        assertEq(got, q, "quote matches");
        assertEq(L.protocolFees(), 0.0005 ether);

        (uint256 qs,) = L.quoteSell(address(t), got);
        vm.startPrank(alice);
        t.approve(address(L), got);
        uint256 before = alice.balance;
        uint256 eth = L.sell(address(t), got, qs, block.timestamp);
        vm.stopPrank();
        assertEq(eth, qs, "sell quote matches");
        assertEq(alice.balance - before, eth);
        assertLt(eth, 0.1 ether, "round trip loses fees");
    }

    function test_tax_onBuysAndSells_notOnWalletTransfers() public {
        L.setTax(500, 4000); // 5%, 40% of it to the creator
        TaxToken t = _launch(1 ether, 0);
        assertEq(t.taxBps(), 500);

        (uint256 q,) = L.quoteBuy(address(t), 0.1 ether);
        vm.prank(alice);
        uint256 got = L.buy{value: 0.1 ether}(address(t), q, block.timestamp);
        assertEq(got, q, "buy quote includes the tax");
        uint256 taxed = t.pendingTax();
        assertEq(taxed, ((got + taxed) * 500) / 10_000, "5% of what left the pool");
        assertGt(taxed, 0);

        vm.prank(alice);
        t.transfer(bob, 1000 ether);
        assertEq(t.balanceOf(bob), 1000 ether, "wallet to wallet: no tax");
        assertEq(t.pendingTax(), taxed);

        uint256 sellAmt = t.balanceOf(alice);
        (uint256 qs,) = L.quoteSell(address(t), sellAmt);
        vm.startPrank(alice);
        t.approve(address(L), sellAmt);
        uint256 eth = L.sell(address(t), sellAmt, qs, block.timestamp);
        vm.stopPrank();
        assertEq(eth, qs, "sell quote includes the tax");
        assertEq(t.pendingTax(), taxed + (sellAmt * 500) / 10_000);
    }

    function test_tax_isFixedPerToken() public {
        L.setTax(300, 5000);
        TaxToken a = _launch(1 ether, 0);
        L.setTax(1000, 5000);
        TaxToken b = _launch(1 ether, 0);
        L.setTax(0, 5000);
        assertEq(a.taxBps(), 300, "an existing token keeps its tax");
        assertEq(b.taxBps(), 1000);
    }

    function test_tax_capAndOwnerOnly() public {
        vm.expectRevert(PoolLauncherV3.BadParams.selector);
        L.setTax(1001, 5000);
        vm.expectRevert(PoolLauncherV3.BadParams.selector);
        L.setTax(100, 10_001);
        vm.expectRevert(PoolLauncherV3.BadParams.selector);
        L.setTradeFeeBps(101);
        vm.prank(alice);
        vm.expectRevert(PoolLauncherV3.NotOwner.selector);
        L.setTax(100, 5000);
    }

    function test_directPairTradesArePossibleAndTaxed() public {
        L.setTax(500, 5000);
        TaxToken t = _launch(1 ether, 0);
        address pair = L.pairOf(address(t));
        // Buy straight from the pair, as any router would.
        (uint256 rT, uint256 rW) = _reserves(t);
        uint256 inW = 0.05 ether;
        uint256 out = (inW * 997 * rT) / (rW * 1000 + inW * 997);
        vm.startPrank(bob);
        MockWETH(payable(weth)).deposit{value: inW}();
        MockWETH(payable(weth)).transfer(pair, inW);
        bool t0 = IRealPair(pair).token0() == address(t);
        IUniswapV2Pair(pair).swap(t0 ? out : 0, t0 ? 0 : out, bob, "");
        vm.stopPrank();
        assertEq(t.balanceOf(bob), out - (out * 500) / 10_000);
        assertEq(t.pendingTax(), (out * 500) / 10_000);
    }

    // ───────────────────────── tax payout ─────────────────────────

    function test_distributeTax_splitsEth() public {
        L.setTax(1000, 4000);
        TaxToken t = _launch(1 ether, 0);
        vm.prank(alice);
        L.buy{value: 1 ether}(address(t), 0, block.timestamp);
        assertGt(t.pendingTax(), 0);

        uint256 c0 = creator.balance;
        vm.prank(creator);
        uint256 eth = L.distributeTax(address(t), 0);
        assertGt(eth, 0);
        assertEq(t.pendingTax(), 0);
        uint256 toCreator = (eth * 4000) / 10_000;
        assertEq(creator.balance - c0, toCreator);
        assertEq(treasury.balance, eth - toCreator);
    }

    function test_distributeTax_restricted() public {
        L.setTax(1000, 5000);
        TaxToken t = _launch(1 ether, 0);
        vm.prank(alice);
        L.buy{value: 0.5 ether}(address(t), 0, block.timestamp);
        vm.prank(bob);
        vm.expectRevert(PoolLauncherV3.NotOwner.selector);
        L.distributeTax(address(t), 0);
        // The launcher's owner and keeper may.
        address keeper = makeAddr("keeper");
        L.setKeeper(keeper);
        vm.prank(keeper);
        L.distributeTax(address(t), 0);
        // The token itself only lets the launcher move its tax.
        vm.prank(alice);
        L.buy{value: 0.1 ether}(address(t), 0, block.timestamp);
        vm.prank(creator);
        vm.expectRevert(TaxToken.NotAllowed.selector);
        t.sendTaxToPair();
    }

    function test_distributeTax_slippageGuard() public {
        L.setTax(1000, 5000);
        TaxToken t = _launch(1 ether, 0);
        vm.prank(alice);
        L.buy{value: 0.5 ether}(address(t), 0, block.timestamp);
        vm.prank(creator);
        vm.expectRevert(PoolLauncherV3.Slippage.selector);
        L.distributeTax(address(t), 100 ether);
    }

    function test_distributeTax_creatorThatRefusesEthGetsWeth() public {
        L.setTax(1000, 5000);
        NoEthCreator c = new NoEthCreator();
        address tok = c.launch{value: 1 ether}(L);
        TaxToken t = TaxToken(tok);
        vm.prank(alice);
        L.buy{value: 0.5 ether}(tok, 0, block.timestamp);
        c.distribute(L, tok);
        assertGt(MockWETH(payable(weth)).balanceOf(address(c)), 0, "paid in WETH instead");
        assertGt(treasury.balance, 0, "platform still paid");
    }

    function test_transferCreator() public {
        L.setTax(100, 5000);
        TaxToken t = _launch(1 ether, 0);
        vm.prank(alice);
        vm.expectRevert(TaxToken.NotAllowed.selector);
        t.transferCreator(alice);
        vm.prank(creator);
        t.transferCreator(bob);
        assertEq(t.creator(), bob);
    }

    function test_ownershipIsTwoStep() public {
        L.transferOwnership(alice);
        assertEq(L.owner(), owner);
        vm.prank(bob);
        vm.expectRevert(PoolLauncherV3.NotOwner.selector);
        L.acceptOwnership();
        vm.prank(alice);
        L.acceptOwnership();
        assertEq(L.owner(), alice);
    }

    function test_buyRejectsUnknownTokenAndExpired() public {
        TaxToken t = _launch(1 ether, 0);
        vm.prank(alice);
        vm.expectRevert(PoolLauncherV3.NotPoolToken.selector);
        L.buy{value: 1}(alice, 0, block.timestamp);
        vm.prank(alice);
        vm.expectRevert(PoolLauncherV3.Expired.selector);
        L.buy{value: 1 ether}(address(t), 0, block.timestamp - 1);
    }

    function testFuzz_taxedRoundTripKeepsPoolSolvent(uint16 tax, uint96 buyWei) public {
        tax = uint16(bound(tax, 0, 1000));
        uint256 v = bound(uint256(buyWei), 1e12, 20 ether);
        L.setTax(tax, 5000);
        TaxToken t = _launch(2 ether, 0);
        vm.prank(alice);
        uint256 got = L.buy{value: v}(address(t), 0, block.timestamp);
        vm.startPrank(alice);
        t.approve(address(L), got);
        L.sell(address(t), got, 0, block.timestamp);
        vm.stopPrank();
        (uint256 rT, uint256 rW) = _reserves(t);
        assertGe(rW, 2 ether, "pool never ends with less ETH than it was seeded with");
        assertEq(t.balanceOf(L.pairOf(address(t))), rT);
        assertEq(rT + (tax == 0 ? 0 : t.pendingTax()) + t.balanceOf(alice), 1_000_000_000 ether);
    }
}
