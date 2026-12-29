// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {LaunchPadV3} from "contracts/v3/LaunchPadV3.sol";
import {PoolLauncherV3} from "contracts/v3/PoolLauncherV3.sol";

/// What is read from the launchpad that is live now (LaunchPadV2).
interface ILive {
    function VERSION() external view returns (uint8);
    function params() external view returns (
        uint256 curveSupply, uint256 lpSupply, uint256 floorVBase, uint16 protocolFeeBps, uint16 creatorFeeBps,
        uint16 maxCreatorFeeBps, uint16 referrerShareBps, uint16 migrationFeeBps, uint16 snipeTaxBps,
        uint32 snipeWindow, uint32 minCurveSeconds, uint16 walletCapBps
    );
    function maxFeeSplit() external view returns (uint16, uint16, uint16);
    function raiseMin() external view returns (uint128);
    function raiseMax() external view returns (uint128);
    function launchFee() external view returns (uint256);
    function MAX_LAUNCH_FEE() external view returns (uint256);
    function nativeTokenScale() external view returns (uint256);
    function router() external view returns (address);
    function weth() external view returns (address);
    function factory() external view returns (address);
    function feeRecipient() external view returns (address);
}

/**
 * Deploys V3: the bonding curve launchpad and the direct-to-pool launcher.
 * Every setting is copied from the launchpad that is live on the chain.
 *
 *   LIVE_LAUNCHPAD   the live LaunchPadV2
 *   NEW_OWNER        who owns both contracts afterwards (your phone wallet)
 * Optional:
 *   MIN_LIQUIDITY    fewest wei a creator must put in a pool (default 0.01 ether)
 *   TRADE_FEE_BPS    fee on pool trades made on the site (default 50 = 0.5%)
 *
 *   forge script script/DeployV3.s.sol --rpc-url "$RPC_URL"                                # dry run
 *   forge script script/DeployV3.s.sol --rpc-url "$RPC_URL" --broadcast --account deployer  # for real
 */
contract DeployV3 is Script {
    function run() external returns (LaunchPadV3 pad, PoolLauncherV3 pool) {
        ILive live = ILive(vm.envAddress("LIVE_LAUNCHPAD"));
        address newOwner = vm.envAddress("NEW_OWNER");
        uint256 minLiq = vm.envOr("MIN_LIQUIDITY", uint256(0.01 ether));
        uint256 tradeFee = vm.envOr("TRADE_FEE_BPS", uint256(50));
        require(newOwner != address(0), "NEW_OWNER");
        require(live.VERSION() == 2, "LIVE_LAUNCHPAD is not LaunchPadV2");
        require(live.nativeTokenScale() == 0, "needs a wrapped native coin (WETH/WBNB)");
        require(tradeFee <= 100, "TRADE_FEE_BPS above 1%");

        LaunchPadV3.Params memory p;
        (
            p.curveSupply, p.lpSupply, p.floorVBase, p.protocolFeeBps, p.creatorFeeBps, p.maxCreatorFeeBps,
            p.referrerShareBps, p.migrationFeeBps, p.snipeTaxBps, p.snipeWindow, p.minCurveSeconds, p.walletCapBps
        ) = live.params();
        (uint16 capL, uint16 capB, uint16 capH) = live.maxFeeSplit();

        console2.log("Copied from", address(live));
        console2.log("  router / weth        ", live.router(), live.weth());
        console2.log("  fee recipient        ", live.feeRecipient());
        console2.log("  trade fee bps        ", uint256(p.protocolFeeBps) + p.creatorFeeBps);
        console2.log("  wallet cap bps       ", p.walletCapBps);
        console2.log("  raise band           ", live.raiseMin(), live.raiseMax());
        console2.log("  launch fee / ceiling ", live.launchFee(), live.MAX_LAUNCH_FEE());
        console2.log("Pool launcher");
        console2.log("  min liquidity        ", minLiq);
        console2.log("  trade fee bps / tax  ", tradeFee, uint256(0));
        console2.log("Owner of both          ", newOwner);

        vm.startBroadcast();
        pad = new LaunchPadV3(live.router(), live.weth(), live.feeRecipient(), p, live.MAX_LAUNCH_FEE(), 0);
        pad.setRaiseBounds(live.raiseMin(), live.raiseMax());
        if (live.launchFee() > 0) pad.setLaunchFee(live.launchFee());
        if (capL != 0 || capB != 0 || capH != 0) pad.setFeeSplitCaps(capL, capB, capH);
        pad.transferOwnership(newOwner);
        pool = new PoolLauncherV3(live.factory(), live.weth(), live.feeRecipient(), minLiq, uint16(tradeFee), newOwner);
        vm.stopBroadcast();

        require(pad.owner() == newOwner && pool.owner() == newOwner, "owner");
        require(pad.VERSION() == 3 && pool.VERSION() == 3, "version");
        console2.log("");
        console2.log("LaunchPadV3     ", address(pad));
        console2.log("CurveTokenMaker ", address(pad.tokenMaker()));
        console2.log("PoolLauncherV3  ", address(pool));
        console2.log("block           ", block.number);
    }
}
