// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice The few calls FLIP makes to a Uniswap V2 (or PancakeSwap V2) DEX.
interface IUniswapV2Factory {
    function getPair(address a, address b) external view returns (address);
    function createPair(address a, address b) external returns (address);
}

interface IUniswapV2Pair {
    function mint(address to) external returns (uint256 liquidity);
    function getReserves() external view returns (uint112 r0, uint112 r1, uint32 t);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @notice The wrapped native coin: WETH, or WBNB on BNB Chain.
interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function transfer(address to, uint256 value) external returns (bool);
}
