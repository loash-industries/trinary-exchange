# Trading Fees, Explained Simply

*A plain-language guide to how trading fees work on trinary-exchange. Every claim
here traces back to the Move source — see the file references at the bottom of
each section if you want to check the code yourself.*

## The big idea

Think of it like an airline status program, not a tax bracket.

With a tax bracket, different slices of your income get taxed at different
rates, all in the same paycheck. That's **not** how this works.

Here, you have a *status level* — eight of them — based on how active a trader
you've been recently. **Whatever level you're at when you place a trade, that
entire trade gets priced at that level's rate.** There's no blending. A
whale-sized trade from an entry-level trader is charged 100% at the entry rate.

The trading you do *right now* helps you level up for your *next* trade —
it doesn't retroactively discount the trade you're currently making.

*(Code: `state/fee_schedule.move` — the module doc states the step-function rule
outright.)*

## Your "activity score"

Your level is based on a rolling activity score, not your all-time volume.

- The exchange looks at the **fees you have actually paid** over the trailing
  **30 epochs** — think of an epoch as roughly "one day," so about a month of
  activity.
- **It counts fees, not trade size.** This trips people up: a threshold of
  "20,000 CRED" means 20,000 CRED of *fees paid*, which at the entry rate is
  roughly 2 million CRED of actual trading. The score is a measure of what
  you've contributed, not what you've moved.
- Only fees from trades that actually happened count. If you place a buy order
  and later cancel it before it fills, that never counted toward your score —
  parking a big order and cancelling it can't be used to farm a better rate.
  (The protocol does keep a share of a cancelled bid's escrow as revenue, but
  that share deliberately does *not* count toward your score either.)
- The score is a rolling window, so it ages out. If you stop trading for about a
  month, your score drains back to zero and you fall back to the entry level.

*(Code: `state/fee_turnover.move` — a 30-bucket ring buffer;
`TURNOVER_WINDOW_EPOCHS = 30` in `helper/constants.move:79`. The "retention is
revenue but not score" rule is in `state/state.move`, `recognize_retention`.)*

## Your level is exchange-wide, not per pool

Your activity score lives on **your own `TradingAccount`** — your account object
— and is tracked **per quote asset**.

That means trading on *any* pool quoted in CRED lifts your level on *every*
other pool quoted in CRED, standard and multi-coin alike. Activity doesn't reset
at the pool boundary, and you don't have to rebuild status on each new market
you touch.

The one boundary that does exist is the quote asset: your CRED score and your
USDC score are separate ladders, because a level threshold is a sum of quote
units and the two aren't comparable.

*(Code: `trading_account.move` — `TurnoverKey { quote }` keys the score by quote
asset; `pool.move` / `multicoin_pool.move` read it during order placement.)*

## What determines your rate on any given trade

1. Any fees you earned as a maker on this pool get folded into your score first.
2. The exchange finds the highest level your score qualifies for.
3. Your **entire** order is priced at that level's rate.
4. *Only after* the trade settles does the fee you just paid get added to your
   score — which might bump you up a level for your *next* trade.

This ordering matters: a trade can never discount itself.

One consequence worth knowing: if you place an order that rests on the book, the
rate is **frozen onto that order at placement**. Later fee changes, and even
your own promotion to a better level, never re-price an order that's already
resting.

*(Code: `pool.move`, `place_order_int`; `fee_policy.move`, `resolve_for_placement()`.)*

## Who sets the levels and rates, and how

There is **one shared fee-policy object** for the whole exchange. Pools do not
own their pricing — each pool stores only a 2-byte *class id* pointing into it.

A **class** is a pricing group: "standard CRED pools" is a class, "multi-coin
CRED pools" is another, and a single negotiated market-maker deal is just a class
with one pool in it. Re-pricing a class re-prices every pool in it, in one
transaction.

The exchange's admin (holding `TriexAdminCap`) configures classes. Built-in
guardrails, enforced no matter what the admin sets:

- **Up to 16 levels** per class.
- **The entry level always starts at zero activity** — every trader has a tier.
- **Thresholds must strictly increase** going up the ladder.
- **Rates can only get better (or stay the same) as you move up, never worse.**
  More trading activity is never allowed to cost you more.
- **Taker fees have a floor** of 1 basis point — never discountable to zero.
  **Maker fees have no floor**; 0% is a legal top-tier maker rate.
- Rate changes on an existing class **take effect the next epoch**, never
  mid-epoch, so nobody's in-flight trade is re-priced out from under them. The
  cancellation retention is staged with the rates and moves at the same moment.
- Moving a pool to a different class is **announced first** and cannot be
  carried out until the next epoch. Until the admin carries it out, the pool
  keeps its current class and rates.
- No rate, on any level of any class, can be set **above 20%**.

*(Code: `fee_policy.move` — `create_class`, `update_class`, `set_default_class`,
`stage_pool_fee_class`; `pool.move` / `multicoin_pool.move` —
`stage_pool_fee_class`, `apply_pool_fee_class`; `state/fee_schedule.move`,
`validate()`.)*

## Setting the exchange up at launch

The policy object **ships empty**. Until an admin configures a quote asset, *no
pool of that quote can be created at all* — pool creation looks up that quote's
default class and aborts if there isn't one.

`fee_policy::bootstrap_quote<QuoteAsset>` does the whole setup for one quote in a
single transaction: it creates the coin-pool class and the multi-coin class on
the genesis ladder below, and registers both as the defaults new pools are born
into. Run it once per approved quote, immediately after publish and before
creating any pools.

A class also carries one setting that is not a fee: how many significant figures
a limit price may have. `bootstrap_quote` starts coin pools at five and
multi-coin pools at four, and the admin changes it per class, for the next
epoch, with `update_class_price_sig_figs`.

It takes the quote's decimal scale (`1_000_000` for a 6-decimal asset like CRED
or USDC, `1_000_000_000` for SUI) because level thresholds are sums of quote
units and have to be scaled to the asset they price.

*(Code: `fee_policy.move`, `bootstrap_quote()`.)*

### The hub operator share

The other launch step is the **hub operator share**: the fraction of multi-coin
fee revenue credited to the hub that hosts a collection (class 0, 20% at
launch, set as the default every collection pays). It is set up alongside the
quote, as part of standing the exchange up, just like configuring CRED as a
quote with `bootstrap_quote`.

- **Fresh publish:** `init` seeds class 0 and the default for you. There is
  nothing to call, but decide before creating the first multi-coin pool
  whether you want the share live. The share is credited from the first fill
  whether or not a beneficiary is registered, and until one is, that revenue
  is held back from fee withdrawal. To launch with the feature off, stage
  class 0 to zero (`stage_operator_share_class`) before any multi-coin pool
  exists.
- **Upgraded deployment:** the existing `FeePolicy` never ran `init`, so the
  share is off (every collection resolves to 0%) until an admin calls
  `fee_policy::seed_operator_share_genesis`. Run it with the quote setup, before
  multi-coin pools start trading. The share is payable from the epoch of that
  call, and the `OperatorShareClassUpdated` event records that epoch as
  `from_epoch`, not epoch 0. The call is idempotent.

*(Code: `fee_policy.move` — `new_policy()`, `seed_operator_share_genesis()`,
`stage_operator_share_class()`, `GENESIS_OPERATOR_SHARE_BPS`.)*

## The actual numbers today

Both pool kinds launch on an **eight-level ladder** that halves the entry rate by
the top level. Multi-coin is the premium venue; standard coin pools price at half
of it.

| Level | Score needed (fees paid, in quote units) | Coin pool taker / maker | Multi-coin taker / maker |
|---|---|---|---|
| 0 | 0 | 1.10% / 0.90% | 2.20% / 1.80% |
| 1 | 20,000 | 1.05% / 0.86% | 2.09% / 1.71% |
| 2 | 100,000 | 0.99% / 0.81% | 1.98% / 1.62% |
| 3 | 500,000 | 0.91% / 0.75% | 1.83% / 1.49% |
| 4 | 2,000,000 | 0.83% / 0.68% | 1.65% / 1.35% |
| 5 | 10,000,000 | 0.72% / 0.59% | 1.43% / 1.17% |
| 6 | 50,000,000 | 0.61% / 0.50% | 1.21% / 0.99% |
| 7 | 200,000,000 | 0.55% / 0.45% | 1.10% / 0.90% |

Each column decreases on its own curve — the ladder was hand-tuned rather than
derived from a single discount formula. Only the entry tier holds a fixed
relationship between the two pool kinds: multi-coin prices at exactly double
the coin pool's rate. Above that, the two ladders are independent, so don't
assume a multi-coin rate is always double its coin-pool counterpart at the same
level (it happens to be at levels 0, 2, and 7, and not at the others).

These rungs target sustained institutional flow. As a rough sense of scale, level
1 is about 2 million quote of actual trading in a month; the upper rungs are
deliberately far out and function as headroom rather than as levels most traders
will see.

Each rung is a fixed discount off the entry rate — 0/8/16/24/32/38/44/50 percent
— applied to the taker and maker columns alike, so the spread between the two
sides keeps its ratio all the way up.

Bounds the admin must stay within when setting *any* level's rate:

| Rule | Value |
|---|---|
| Minimum taker fee (floor, all levels) | 0.01% (1 basis point) |
| Maximum taker or maker fee | 20% |
| Rate granularity | 0.01 basis points |
| Maximum levels per class | 16 |
| Cancellation retention (share of a cancelled bid's escrow the exchange keeps) | up to 100%; launch default 20% |

These launch numbers are a starting configuration, not a constant of the
universe — an admin can restage any class for the next epoch at any time, and
because your score is stored raw (never a cached tier), a schedule change
re-prices everyone on their next trade with no migration.

*(Code: `fee_policy.move` — `coin_taker_fees()`, `coin_maker_fees()`,
`multicoin_taker_fees()`, `multicoin_maker_fees()`, `genesis_thresholds()`,
and the `MIN_TAKER_FEE` / `MAX_TAKER_FEE` / `MAX_MAKER_FEE` /
`FEE_MULTIPLE` / `MAX_CANCEL_RETENTION_BPS` constants;
`MAX_FEE_TIERS` in `helper/constants.move:83`.)*

## Quick glossary

| Plain English | Code term |
|---|---|
| Activity score | `fee_turnover` (a `FeeTurnover` ring) |
| Rolling ~30-day window | `TURNOVER_WINDOW_EPOCHS` |
| Level / tier | `FeeTier` |
| Fee ladder | `FeeSchedule` |
| Pricing group of pools | `ClassSchedule`, keyed by a pool's `fee_class` |
| The one shared config object | `FeePolicy` |
| Someone who trades instantly against the book | taker |
| Someone whose resting order gets filled later | maker |
| Admin sets up a quote at launch | `bootstrap_quote` |
| Admin switches on the hub operator share after an upgrade | `seed_operator_share_genesis` |
| Admin re-prices a class (next epoch) | `update_class` |
| Admin changes a class's price precision (next epoch) | `update_class_price_sig_figs` |
| Admin announces a pool's move to another class | `stage_pool_fee_class` |
| Admin carries the move out (next epoch or later) | `apply_pool_fee_class` |
