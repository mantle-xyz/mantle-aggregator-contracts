# mantle-aggregator-contracts

Mantle Aggregator V2 contracts. Active development branch: `v2-develop`.

## Toolchain

- Solidity `0.8.28`, Prague EVM, optimized IR pipeline
- OpenZeppelin Contracts / Contracts Upgradeable `v5.6.1`
- Foundry; dependencies are pinned in `foundry.lock`

## Layout

- [`src/m5`](src/m5/README.md): Router, Engine, route validation, payment context and settlement.
- `src/MantleAggregator.sol`: existing V2 placeholder, independent of the M5 Router proxy.
- `test/m5`: M5 unit, fuzz, invariant and deployment tests.
- `test/unit`: existing V2 skeleton tests.
- `script/m5/DeployM5.s.sol`: M5 deployment and initial timelock configuration payloads.

AdapterRegistry, Quoter and Executor production implementations are outside the
M5 scope; the new code provides integration interfaces and test doubles only.
See the [M5 implementation guide](src/m5/README.md) for ABI boundaries and the
design baseline.

## Verification

```sh
git submodule update --init --recursive
forge fmt --check
forge build --offline
forge test --offline
forge build --offline --sizes --skip test --skip script
```

`foundry.toml` keeps network access disabled during builds; Solidity 0.8.28 must
already be installed. The production profile uses separate output/cache paths.
