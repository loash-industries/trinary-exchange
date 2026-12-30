# trinary-exchange

Sui Move smart contracts for **Trinary Exchange** — a decentralized central limit order
book (CLOB) exchange built on [Sui](https://sui.io). This repository contains the
on-chain Move packages that power the exchange. CRED, its native fee currency,
lives in [`loash-industries/cred`](https://github.com/loash-industries/cred);
see [crednet.work](https://crednet.work/?utm_source=github&utm_medium=referral&utm_campaign=trinary-exchange&utm_content=readme) for its live issuance and on-chain addresses.

## Packages

| Package | Path | Description |
| --- | --- | --- |
| `triex` | [`packages/triex/`](packages/triex/) | The core exchange: order book, matching engine, pools (Book / State / Vault), trading account, multi-coin pool, and admin controls. |
| `triex_hub_operator_adapter` | [`packages/triex_hub_operator_adapter/`](packages/triex_hub_operator_adapter/) | The operator adapter `triex::fee_policy` pins, binding a multicoin collection's hub-share payout to its storage unit's owner. |
| `warehouse_receipts` | [`packages/warehouse_receipts/`](packages/warehouse_receipts/) | Receipts for items held in a world-contracts v1 structure whose owner cap the vault holds, minted on deposit and burned on redeem. A receipt redeems from any of the entity's Inventories; the operator can reclaim the entity at any time, so a receipt is only as good as its vault's operator, unless they have permanently renounced that. Imported from [`loash-industries/warehouse-receipts`](https://github.com/loash-industries/warehouse-receipts) branch `cycle-8` at `f713551`. |
| `tent` | [`packages/tent/`](packages/tent/) | The `TENT` governance coin (Trinary Exchange Network Token, 6 decimals), modelled on Armature's `armature_token`: registered in Sui's coin registry, with the `TreasuryCap`, `MetadataCap` and an initial mint of 100,000 TENT going to the publisher. Published on testnet at `0x9df837d97502ab44ee108a07815af6e4bccc63447e64091a3255cf781083278d`. Separate from CRED, the fee currency. |
| `multicoin` | [`packages/multicoin/`](packages/multicoin/) | Multi-asset balances keyed by collection and asset id, used by the multicoin pools and by warehouse receipts. Imported from [`Algorithmic-Warfare/multicoin`](https://github.com/Algorithmic-Warfare/multicoin) at `2772c26`. |

`triex` depends on the `token` package (the `CRED` coin) from [`loash-industries/cred`](https://github.com/loash-industries/cred)
as a git dependency pinned to a commit, and on
[`multicoin`](https://github.com/Algorithmic-Warfare/multicoin) the same way. The copy in
`packages/multicoin/` is that same commit; dependents still pin the original repo until they
are moved to the local path.

## Architecture

A `Pool` is composed of three distinct parts that define the flow for every action:

1. **Book** — reads/writes the order book; fills and places orders.
2. **State** — maintains per-user data, volumes, historic volumes, and trade parameters.
3. **Vault** — settles user funds after an action executes.

The `TradingAccount` is a shared object holding all balances for a single account.
It has one owner and up to 1000 traders, and is required as an input to (almost) all
interactions with the exchange. A single `TradingAccount` can be used across all pools.

See [`packages/triex/README.md`](packages/triex/README.md) for the full protocol
description, and [`CAPABILITIES.md`](CAPABILITIES.md) for the trust model and the full list
of admin capabilities.

## Prerequisites

- [Sui CLI](https://docs.sui.io/references/cli) (`sui move` — matching the toolchain
  in each package's `Move.lock`)
- A configured Sui client environment for the network you intend to build/deploy against

## Build & Test

Each package is a standard Sui Move package. From a package directory:

```bash
# Build
sui move build

# Run the Move unit tests (triex). The test build is larger than the Move VM's
# default 10 MB package limit, so the limit has to be raised.
cd packages/triex
sui move test --package-size 16

# Format Move sources
sui move format
```

Helper shell scripts live in
[`packages/triex/build_scripts/`](packages/triex/build_scripts/) — e.g.
`verify-bytecode-meter.sh`, which checks the compiled modules against Sui's bytecode
metering limits.

## Environments

Published package addresses per environment are declared in each package's `Move.toml`
under `[environments]` (e.g. `testnet_stillness`, `localnet`) and recorded in the accompanying `Published.toml` files. All current
deployments are on Sui testnet.

## Repository layout

```
trinary-exchange/
├── CAPABILITIES.md       # Trust model & admin capability reference
└── packages/
    └── triex/        # Core CLOB exchange package
        ├── Move.toml
        ├── sources/          # book, state, vault, pool, multicoin_pool, registry, ...
        ├── tests/            # Move unit + integration tests
        └── build_scripts/    # Bytecode-meter verification helper
```

> Note: `build/` output and `.env*` files are git-ignored and regenerated locally —
> see [`.gitignore`](.gitignore).

## Error codes

Abort constants are keyed by `(module, code)` — an abort always carries its module,
so `EInvalidFee = 1` in `pool` and in `multicoin_pool` do not collide, and the codes
stay small and readable. Codes must be unique *within* a module.

Client-facing labels are not maintained here: [`@trinaryex/sdk`][sdk] generates its
abort catalog from these sources. After adding, removing or renumbering an error
constant, regenerate it there:

```bash
npm run generate:error-codes -- --contracts <path to this repo>
```

Renaming or deleting a constant that the SDK has curated text for is a compile error
in the SDK, so it will not silently stop matching.

[sdk]: https://github.com/loash-industries/sdk

## Security

All deployments are on Sui **testnet** only and the code is **unaudited** — use at
your own risk. See [`CAPABILITIES.md`](CAPABILITIES.md) for the operator trust model.

## License

Apache-2.0 — see [LICENSE](LICENSE). The `triex` package is a modified
derivative of [DeepBook v3](https://github.com/MystenLabs/deepbookv3),
Copyright (c) Mysten Labs, Inc. (Apache-2.0); see the notice of changes in
[`packages/triex/README.md`](packages/triex/README.md#license).
