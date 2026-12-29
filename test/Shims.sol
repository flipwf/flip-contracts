// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IRealFactory {
    function getPair(address a, address b) external view returns (address);
}

interface IRealPair {
    function token0() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function balanceOf(address a) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function swap(uint256 a0, uint256 a1, address to, bytes calldata data) external;
}

/// A router that only knows its factory: all the launchpad asks of one at deployment.
contract RouterShim {
    address public factory;

    constructor(address f) {
        factory = f;
    }
}
