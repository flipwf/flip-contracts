# FLIP

A token launchpad built on BNB Smart Chain, Ethereum and Base. Creators launch a token on a bonding curve, or straight into a PancakeSwap V2 or Uniswap V2 pool. Pool liquidity is burned.

Website: https://flip.wf

This repository holds the smart contracts and their tests. The website and its server are not included.

## Technology Stack

- **Blockchain**: BNB Smart Chain, Ethereum and Base
- **Smart Contracts**: Solidity 0.8.26
- **Frontend**: Next.js, wagmi and viem
- **Development**: Foundry

## Supported Networks

- **BNB Smart Chain Mainnet** (Chain ID: 56)
- **Ethereum Mainnet** (Chain ID: 1)
- **Base Mainnet** (Chain ID: 8453)

## Contract Addresses

| Network | LaunchPadV3 (bonding curve) | PoolLauncherV3 (direct to pool) | PoolRouterV2 (trades after the curve) |
|---|---|---|---|
| BNB Smart Chain | [`0xF59554CCF0c1B9e8279E6a2024389Dd42922F748`](https://bscscan.com/address/0xF59554CCF0c1B9e8279E6a2024389Dd42922F748#code) | [`0xA6Ddce074BB1B0fc3D75B6c7B9002d05F8756780`](https://bscscan.com/address/0xA6Ddce074BB1B0fc3D75B6c7B9002d05F8756780#code) | [`0x6B893A2e5732B15a50E8Ed13419e7b2837A167c8`](https://bscscan.com/address/0x6B893A2e5732B15a50E8Ed13419e7b2837A167c8#code) |
| Ethereum | [`0x516ce12C77D41779DC4AF89a22180EBFf2902a8D`](https://etherscan.io/address/0x516ce12C77D41779DC4AF89a22180EBFf2902a8D#code) | [`0xDDD86f7D57218b13935E95841Aa87a4eb437537A`](https://etherscan.io/address/0xDDD86f7D57218b13935E95841Aa87a4eb437537A#code) | [`0x6E11AD296ff9FED050b10E325cD0650302cB32c1`](https://etherscan.io/address/0x6E11AD296ff9FED050b10E325cD0650302cB32c1#code) |
| Base | [`0x5188aAE9B087c627af22CC20AD0ddB4F9ad90851`](https://basescan.org/address/0x5188aAE9B087c627af22CC20AD0ddB4F9ad90851#code) | [`0x9Be8C00099B42006048824c53f88eC02fE012e57`](https://basescan.org/address/0x9Be8C00099B42006048824c53f88eC02fE012e57#code) | [`0x7e302e3ee16f77e8BE6EBC7b890B9130fcaF905a`](https://basescan.org/address/0x7e302e3ee16f77e8BE6EBC7b890B9130fcaF905a#code) |

## Features

- **Bonding curve launches**: when the curve fills, the coins raised and the reserved tokens go into a PancakeSwap V2 or Uniswap V2 pool.
- **Direct-to-pool launches**: the whole supply goes into a pool in one transaction.
- **Burned liquidity**: pool liquidity tokens are sent to a burn address, so the liquidity cannot be withdrawn.
- **Fixed supply**: launched tokens have no owner and no mint function.
- **No pause**: LaunchPadV3 and PoolLauncherV3 have no function that stops launches, buys or sells.
- **Creator fees**: creators earn a share of the fee on curve trades.
- **Creator lock**: a creator can lock the opening buy for 30, 90 or 365 days.

## What the owner can change

- **LaunchPadV3**: the launch fee (capped), the allowed range for graduation targets, the opening wallet cap, the minimum time on the curve (up to one day), which fee options creators are offered, approved referrers, the fee recipient and the owner. The owner can also retry a pool deposit that failed at graduation, with the same amounts and the same pool.
- **PoolLauncherV3**: the launch fee, the minimum liquidity, the site trade fee (up to 1%), the tax for future launches (up to 10%), the fee recipient, the keeper and the owner. A token's tax cannot change after its launch.
- **PoolRouterV2**: the site trade fee (up to 3%), the creator's share of it, which launchpads it serves, the fee recipient and the owner.

## Security

The deployed contracts are source-verified on the block explorers. They have not been independently audited.

## Repository Layout

- `contracts/v3`: the current launchpad, pool launcher and token contracts
- `contracts/PoolRouterV2.sol`: the router for tokens that have finished their curve
- `contracts/LaunchPad.sol`: the retired first version, kept because the router imports it
- `contracts/Mocks.sol`: test helpers, never deployed to a live network
- `script/DeployV3.s.sol`: the deployment script
- `test`: unit, fuzz and invariant tests

## Build and Test

Install [Foundry](https://book.getfoundry.sh), then run:

```sh
git clone https://github.com/foundry-rs/forge-std lib/forge-std
forge build
forge test
```

Network settings for BNB Smart Chain, Ethereum and Base are in `foundry.toml`.

## Licence

MIT. `test/fixtures/UniswapV2Factory.hex` is Uniswap V2 bytecode under GPL-3.0 and is used only in tests.
