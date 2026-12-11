# triex

Sui Move package implementing [**Trinary Exchange**](../../README.md):
a decentralized central limit order book
(CLOB) derived from Mysten Labs' DeepBook (Apache-2.0). It provides
permissionless trading pools, an order matching engine, per-account balance
management, fee collection, admin controls, and a gas-price volatility
tracker.

The package ships two parallel pool implementations:

| | Standard pool | MultiCoin pool |
| --- | --- | --- |
| Module | `triex::pool` | `triex::multicoin_pool` |
| Pool type | `Pool<BaseAsset, QuoteAsset>` | `MultiCoinPool<QuoteAsset>` |
| Base asset | A Sui `Coin<BaseAsset>` type | A [multicoin](https://github.com/Algorithmic-Warfare/multicoin) balance identified at runtime by `(collection_id, asset_id)` |
| Vault storage | `Balance<BaseAsset>` + `Balance<QuoteAsset>` | Dual storage: quote/CRED in Sui `Balance`s, base in a dynamic object field keyed by `(collection_id, asset_id)` |
| Price scaling | `FLOAT_SCALING` (1e9) | `1` (prices encoded directly in quote units) |
| Registry key | `(base_type, quote_type)` | `(collection_id, asset_id, quote_type)` |

MultiCoin pools additionally require their quote currency to be on the
registry's approved-quote list.

## Architecture

Every pool is composed of three parts, and every action flows through them in
order:

1. **Book** (`sources/book/`) — the order book itself. Places, matches,
   modifies, and cancels orders; produces `Fill`s.
2. **State** (`sources/state/`) — per-account data, epoch volume history,
   trade parameters, and fee accounting. Processes each action's
   results and computes settlement amounts.
3. **Vault** (`sources/vault/`) — holds the pool's assets and settles the
   computed balances against the user's `TradingAccount` at the end of the
   action.

Two shared objects sit alongside the pools:

- **`Registry`** (`sources/registry.move`) — singleton created at publish
  time. Tracks all pools (preventing duplicates per asset pair), the treasury
  address, allowed package versions, approved quote coins, and the
  `TriexAdminCap` capability that gates all admin functions.
- **`TradingAccount`** (`sources/trading_account.move`) — holds all of one
  account's balances (both regular coins and multicoin assets) and is passed
  into nearly every exchange interaction; one account works across all pools.
  The owner authorizes each action with a `TradeProof`, generated either
  directly (`generate_proof_as_owner`) or by a delegated trader holding a
  `TradeCap` (`generate_proof_as_trader`). Scoped `DepositCap` /
  `WithdrawCap` capabilities allow delegated deposits/withdrawals.

## Trading interface

The public entry points live in `triex::pool` and
`triex::multicoin_pool` (mirrored signatures):

- **Pool creation** — `create_permissionless_pool` (burns a CRED creation
  fee), plus admin-gated `create_pool_admin` / `unregister_pool_admin`. Coin
  pools take both coins' `coin_registry::Currency` and reject a pair whose
  decimals are more than 9 apart, the widest gap a `u64` price can encode. A
  coin still on legacy `CoinMetadata` needs a one-time, permissionless
  `coin_registry::migrate_legacy_metadata` first.
- **Orders** — `place_limit_order`, `place_market_order`, `modify_order`,
  `cancel_order`, `cancel_orders`, `cancel_all_orders`. Limit orders support
  the restrictions `NO_RESTRICTION`, `IMMEDIATE_OR_CANCEL`, `FILL_OR_KILL`,
  and `POST_ONLY`, plus self-matching options (allow, cancel-taker,
  cancel-maker) and expiry timestamps. The price of an order that can rest may
  carry only as many significant figures as the pool's fee class allows — see
  [Price precision](#price-precision).
- **Swaps** — `swap_exact_base_for_quote`, `swap_exact_quote_for_base`, and
  `..._with_trading_account` variants for one-shot taker trades without
  maintaining resting orders.
- **Settlement** — `withdraw_settled_amounts` (and a
  `withdraw_settled_amounts_permissionless` variant) to move settled funds
  from the pool back to a `TradingAccount`.
- **Queries** — `price_sig_figs`, `mid_price`, `get_quantity_out`,
  `get_level2_range`, `get_level2_ticks_from_mid`, `account_open_orders`,
  `locked_balance`, `vault_balances`, and paginated order iteration via
  `triex::order_query` (`OrderPage`).

### Price precision

A limit price may have at most a set number of significant figures. At four,
`1_234_000` is a valid price and `1_234_500` is not. The step between two valid
prices therefore scales with the price: between 0.01% and 0.1% of it at four
figures, whether the price is 0.05 or 50,000. A price with no more digits than
the precision is always valid, since nothing is finer than one raw unit.

- **Who sets it.** The admin, per pricing class, on the shared `FeePolicy` the
  order already reads for its rates. Pools store nothing and creators choose
  nothing. `fee_policy::bootstrap_quote` starts coin pools at 5 figures and
  multicoin pools at 4. A class can be set anywhere from `3` to `19`: three
  figures is steps of 0.1% to 1% of the price, and `19` is every digit a price
  can have, so it restricts nothing.
- **Changing it.** `fee_policy::update_class_price_sig_figs` stages a change for
  the next epoch, for every pool of the class. A single pool gets a precision of
  its own by being moved to a class that has one.
- **What is checked.** Every limit order that can rest, when it is placed: the
  `NO_RESTRICTION` and `POST_ONLY` types, whether or not the order goes on to
  rest. An over-precise price aborts with `order_info::EOrderPriceTooPrecise`.
  An order that never rests is exempt: an immediate-or-cancel or fill-or-kill
  order, a market order, a swap. Its price is only a bound on what it will pay
  or accept, so a taker can derive it from a slippage tolerance without
  rounding, and it fills at each maker's price. An order already resting is
  never checked again, so it outlives a tighter precision.
- **Reading it.** `price_sig_figs` on either pool, or
  `fee_policy::price_sig_figs(class_id, epoch)`; ask for the next epoch to see a
  staged change. Changes are announced with `ClassPriceSigFigsUpdated`.

### Fees

Pools support two fee modes:

- **CRED fees** — fees denominated in [`CRED`](https://crednet.work/?utm_source=github&utm_medium=referral&utm_campaign=trinary-exchange&utm_content=triex-readme) (from the
  [`token`](https://github.com/loash-industries/cred) package), the protocol's neutral trading currency;
  `burn_cred` burns collected CRED. CRED is not a governance token — it is
  used only to pay fees and confers no voting or staking rights.
- **Quote fees** — the `..._with_quote_fees` order variants accrue fees in
  the pool's quote currency into a `quote_fee_reserve`
  (`triex::quote_fee`), which the admin sweeps with
  `withdraw_pool_fees`. A bid maker's fee is *escrow*, not revenue, until
  their order resolves: `locked_maker_fees` tracks it and the sweep is capped
  at `withdrawable_pool_fees` (reserve minus escrow), so an admin can never
  spend a fee still backing an open order.

Trade parameters carry separate taker and maker rates (coin pools default to
taker 1.1% / maker 0.9%; multicoin pools to taker 2.2% / maker 1.8%). They are
admin-set per pricing class on the shared `FeePolicy`, capped at 20%, and a
change is staged for the next epoch (`fee_policy::update_class`, or
`stage_pool_fee_class` / `apply_pool_fee_class` to move one pool to another
class); each order snapshots the maker rate and the retention rate at
placement and settles against them for its lifetime. Cancelling, modifying down or expiring a
resting bid refunds `10000 - cancel_retention_bps` of the escrow on the
released quantity (default 80%) and keeps the rest as revenue, so an
unexecuted order costs only the retention plus gas. `OrderCanceled`,
`OrderModified` and `OrderExpired` carry both halves of that split, and the
vault's `PoolFeesRefunded` carries the same `order_id`, so a refund is always
attributable to the order and the maker it belongs to. Fees are charged
on both sides of a trade, always denominated in quote: bid takers pay on top
of the quote they owe and bid makers lock their fee at placement, while ask
takers and ask makers have theirs deducted from the quote proceeds at fill
time. The original
DeepBook stake/proposal/vote system, flash loans, and referral system are
present in the source but disabled (commented out) — none of them are part of
this protocol. An optional
EWMA state (`triex::ewma`) tracks smoothed reference gas price mean and
variance and can add a taker-fee penalty when the current gas price's z-score
signals congestion.

### Versioning

The package uses a versioned inner-object pattern: the registry keeps a set of
allowed package versions, and the shared `FeePolicy` keeps an identical copy.
`fee_policy::enable_version` / `disable_version` change both in one call,
letting old package versions be retired after upgrades. The copy on
`FeePolicy` is the exchange-wide gate: every `TradingAccount` entry point that
creates an account, mints a cap or makes a proof takes the policy to read it,
and so does every order, swap and pool creation, so retiring a version stops
all of that at once. Deposits and withdrawals take no policy, so neither a
retired version nor a sender crowding `FeePolicy` can hold funds in an
account. Each pool also caches the registry's set for its own
gate, which covers exits as well and reaches a pool when that pool is
refreshed (`update_pool_allowed_versions`, one call per pool). Packages that
call Triex keep calling the version they were linked against, so upgrade them
before retiring the version they use.

The one-transaction emergency stop that traps nobody's funds is
`fee_policy::halt_trading`: every order already reads the shared `FeePolicy`,
so a halt stops new orders, swaps and permissionless pool creation on every
pool at once, while cancels, withdrawals, expired-order cleanup and claims stay
open.

## Source layout

```
sources/
├── pool.move             # Public trading interface (standard pools)
├── multicoin_pool.move   # Public trading interface (multicoin pools)
├── trading_account.move  # TradingAccount + TradeCap/DepositCap/WithdrawCap
├── registry.move         # Pool registry, TriexAdminCap, versioning
├── order_query.move      # Paginated order iteration (OrderPage)
├── book/                 # Order book: book, order, order_info, fill
├── state/                # state, account, history, governance, trade_params,
│                         # balances, quote_fee, ewma
├── vault/                # vault (standard), multicoin_vault (dual storage)
└── helper/               # constants, fixed-point math, utils
```

## Dependencies

Declared in [`Move.toml`](Move.toml):

- `token` — git dependency on [loash-industries/cred](https://github.com/loash-industries/cred)
  (`packages/token`), providing the `CRED` coin and its protected treasury.
- `multicoin` — git dependency on
  [Algorithmic-Warfare/multicoin](https://github.com/Algorithmic-Warfare/multicoin),
  the multi-asset balance standard used for multicoin pool base assets.

## Build & test

```bash
# From this directory
sui move build

# Run the full Move test suite
sui move test --package-size 16
```

`--package-size 16` is required. The test build is larger than the Move VM's
default 10 MB per-package arena, and without the flag every test fails with
`PACKAGE_ARENA_LIMIT_REACHED` instead of running.

Tests live under `tests/`, organized to mirror the sources: `pool/`,
`multicoin_pool/`, `book/`, `state/`, `vault/`, plus `integration/`
(end-to-end master flows, level-2 queries, trader permissions).

### Scripts

- [`build_scripts/check-fee-policy-writers.sh`](build_scripts/check-fee-policy-writers.sh)
  — checks that only the admin can ever take the shared `FeePolicy` `&mut`:
  every function a transaction can call that does (any `public` or `entry`
  function) must take `&TriexAdminCap`, and every other package or private one
  must be reachable only from such functions. Every
  order reads `FeePolicy`, so a user-reachable write would let any sender
  serialize all trading (TRIEX-149). Run it after touching `fee_policy` or the
  hub adapter; it reads the sources, so it needs no build.

- [`build_scripts/verify-bytecode-meter.sh`](build_scripts/verify-bytecode-meter.sh)
  — runs `sui client verify-bytecode-meter` over every compiled module to
  confirm the package stays within Sui's bytecode metering limits. This is a
  publish-time check on module complexity; it says nothing about what a function
  costs to call. Needs a reachable fullnode, since it fetches the protocol
  config over RPC.

  **Currently cannot run on sui 1.74.1.** `sui move build` emits Move bytecode
  version 7 with the Sui flavor (header magic `deadc0de`) and the CLI's meter
  cannot deserialize it — `--module` reports `BAD_MAGIC`, `--package` panics as
  unimplemented, both on untouched modules. There is no sound workaround:
  rewriting the header to the plain Move magic only advances the failure to
  `UNKNOWN_VERSION`, and metering doctored bytecode would not describe what
  actually publishes. The script detects this and explains it rather than
  failing cryptically. Bytecode metering is unverified until the CLI reads v7.

- [`build_scripts/gas-benchmark.sh`](build_scripts/gas-benchmark.sh) — measures
  what user-facing operations actually cost. `sui move test --gas-limit N`
  aborts a test that spends more than `N`, so the smallest `N` a benchmark
  survives is exactly the gas it needs; the script binary-searches that per
  benchmark and prints a table plus the differentials.

  ```
  ./build_scripts/gas-benchmark.sh              # everything (~10 min)
  ./build_scripts/gas-benchmark.sh bench_depth  # only matching benchmarks
  PRECISION=20 ./build_scripts/gas-benchmark.sh # 5% instead of 1%, faster
  ```

  Benchmarks live in [`benchmarks/gas_benchmarks.move`](benchmarks/gas_benchmarks.move)
  with bodies in [`benchmarks/gas_benchmark_bodies.move`](benchmarks/gas_benchmark_bodies.move).
  They are not correctness tests — each just performs a fixed amount of work, and
  is read by subtracting it from one that does strictly more. They sit outside
  `tests/` to keep them out of the test build, which is already over the Move
  VM's default 10 MB per-package arena limit (`PACKAGE_ARENA_LIMIT_REACHED`);
  the script copies them into a scratch copy of the package, drops the test
  modules they do not use, and measures there, so `sui move test` never builds
  them.

  They cover the whole order lifecycle: **creating** (`bench_depth_10/40/80`,
  which also give the cost curve against book depth), **matching**
  (`bench_taker_sweeps_*` for a crossing limit order, `bench_market_sweeps_10`
  for a market order, `bench_swap_base_for_quote_10` for the manager-less swap),
  **modifying** (`bench_modify_at_depth_80`) and **cancelling**
  (`bench_cancel_at_depth_80` for one order, `bench_cancel_all_at_depth_80` for
  `cancel_all_orders`, which loops open orders over an O(depth) cancel and is
  the most expensive call the pool exposes). `bench_ladder_1_tier` against
  `bench_ladder_8_tiers` prices tier resolution.

  Benchmarks that difference against each other must do identical work apart
  from the operation being measured — same order quantities, same book shape.
  `bench_modify_at_depth_80` and `bench_cancel_*_at_depth_80` are built to
  subtract `bench_depth_80`; the three consuming benchmarks subtract
  `bench_makers_10`.

  The numbers are **Move VM gas** (instruction and memory cost), not Sui
  computation + storage fees. Use them to compare operations against each other
  and to watch cost grow with book depth; they will not predict a mainnet fee.
  Getting real fees means publishing to a network and reading `gasUsed` from
  transaction effects, which this package is not yet set up for — neither
  `token` nor the `multicoin` git dependency declares a `localnet` environment,
  so a local publish fails on the dependency graph before it reaches the chain.

## Deployments

Environments are declared in `Move.toml` under `[environments]`. The live
publication is `testnet_stillness` (Sui testnet, chain id `4c78adac`), cycle 7;
see `Published.toml`. The earlier `testnet_stillness`, `testnet_utopia` and
`testnet_wip` publications are retired.

| Item | ID |
|---|---|
| Package (original = current) | `0xa9dfa639b89afcec3a206398510f2a3dee80478a765d238a2d33b58d14bdc8b4` |
| `Registry` (shared, isv `924520405`) | `0xc777162427090072d3034565544f285131ae6a23909dd237d51677504d65469b` |
| `FeePolicy` (shared, isv `924520405`) | `0x3285b29bb35ed4feae7b921413122e2f82a809e8a398216b47d9915531e24551` |
| `TriexAdminCap` | `0x2a5c8e66ce9eb38b3e0ce8141d71a4551877d52d05e2b6a89f57a45c7a71ba4b` |
| `UpgradeCap` | `0x0532ab5f55fc1ae984c42aae9af0e906c4eb7bf787df8c1da57891480e887f28` |
| Publish digest | `96psg7KVymC1o1ekjbLUZbBFht5nBL7BzVsdH4CkkkPm` (checkpoint `389479625`) |
| Caps held by | `0xe788b6ce6a6d972a6cf1fdc30f508de6ab76ccdd182c3f3de7d6663c4243aeab` |
| multicoin (linked, not republished) | `0xdbb778cba30e7deccf61169fbfbcd10a867654e1e2822facd789a99bd2c4e2ba` |
| token / CRED (linked, not republished) | `0xfbcbd9155669e157ce3999e073930b4c4b67255c3cf88d0d80c76342a31e6710` |

## License

Apache-2.0 — see [LICENSE](../../LICENSE).

This package is a modified derivative of
[DeepBook v3](https://github.com/MystenLabs/deepbookv3),
Copyright (c) Mysten Labs, Inc., licensed under Apache-2.0. Original copyright
and license headers are retained in the source files.

**Notice of changes** (per Apache-2.0 §4(b)): the Move sources in this package
have been modified from the original DeepBook v3 code. Notable changes include
renaming the package and modules to `triex`, replacing the DEEP token with
the `CRED` token, adding the MultiCoin pool/vault variants
(`multicoin_pool`, `multicoin_vault`) with runtime-identified base assets and
adjusted price scaling, adding quote-denominated fee collection
(`quote_fee`), adding the EWMA gas-price fee penalty (`ewma`), and disabling
the upstream staking/voting, flash loan, and referral features.
