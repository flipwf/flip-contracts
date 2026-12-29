`UniswapV2Factory.hex` is the creation bytecode of the official Uniswap V2
factory, copied unchanged from the `bytecode` field of
`build/UniswapV2Factory.json` in the npm package `@uniswap/v2-core@1.0.1`
(GPL-3.0). It contains the pair's creation code, so tests that deploy it run
against the same pair contract that is live on Ethereum, Base and the other
chains, not a mock. It is used only by the test suite and is never deployed
by this project.
