// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CurveToken} from "./CurveToken.sol";

/**
 * @title  Creates the token contracts for LaunchPadV3
 * @notice Every launch gets its own complete contract, not a proxy to a shared
 *         one. That code does not fit inside the launchpad, so it lives here.
 *         Only the launchpad that deployed this contract can use it, and it
 *         holds nothing and has no settings.
 */
contract CurveTokenMaker {
    address public immutable launchpad;

    error NotLaunchpad();

    constructor() {
        launchpad = msg.sender;
    }

    function make(string calldata name, string calldata symbol, uint256 supply, address factory, address weth)
        external
        returns (address)
    {
        if (msg.sender != launchpad) revert NotLaunchpad();
        return address(new CurveToken(name, symbol, supply, launchpad, factory, weth));
    }
}
