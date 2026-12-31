# warehouse_receipts

A warehouse receipt is a token that stands for items locked in an EVE Frontier
structure. Depositing items mints receipts; burning receipts frees the items.
**Whoever holds a receipt can redeem it**: it is a bearer token, with no name on
it and no list of approved holders.

This document covers what each person can do with receipts, how each action
works underneath, what limits it, and who is allowed to do what.

> **Status.** This describes the package source next to it. The published
> `live` package is recorded in [`Published.toml`](Published.toml); version 1 has
> only part of this (see [Vaults made by version 1](#vaults-made-by-version-1)).
> It describes what the contracts allow. A given app may not offer all of it.

**Contents**

- [The rules in short](#the-rules-in-short)
- [Who is involved](#who-is-involved)
- [The token](#the-token)
- [The life of a vault](#the-life-of-a-vault)
- [What a receipt holder can do](#what-a-receipt-holder-can-do)
- [What a vault operator can do](#what-a-vault-operator-can-do)
- [Who has which permissions](#who-has-which-permissions)
- [Limits to design around](#limits-to-design-around)
- [Vaults made by version 1](#vaults-made-by-version-1)
- [Retiring old versions](#retiring-old-versions)
- [Errors](#errors)
- [Events](#events)

## The rules in short

1. One receipt is an exact claim on one item type and variant in one
   vault. Receipts for the same item in the same vault are interchangeable.
2. A receipt names an item, not a compartment: any Inventory backing the vault
   pays it. Whoever deposits or redeems says which Inventory each part goes to
   or comes from; the contract does not choose.
3. Depositing and redeeming both need a ship or structure **docked** at the
   vault, and the Inventories used must be **online**. Holding, sending and
   trading receipts need neither.
4. While a vault is running, burning a receipt is the only way items leave it,
   apart from what the [game server](#what-no-vault-can-prevent) can do.
5. **The operator can take the structure back at any time, without notice**, even
   with receipts outstanding, and then remove the items. The exception is a vault
   whose operator has permanently given that up, and every vault version 1 made.
   Check `vault::reclaim_renounced` before you treat a receipt as safe.

## Who is involved

| Role | Who that is on chain |
|---|---|
| **Holder** | Whoever has the receipt (`multicoin::Balance`) |
| **Ship owner** | Holder of the docked ship's or structure's current owner cap (`AccessCap`), usually kept on their Character |
| **Operator** | Holder of the vault's `OperatorCap`. At most one exists per vault. It can be transferred or sold |
| **Structure owner** | Holder of the vault structure's current `AccessCap`. While the vault runs, that is **the vault itself**, not a person |
| **Power crew** | Characters on a list (`Manifest`) the operator chose for power controls |
| **Game server** | CCP's admin and sponsor addresses |
| **Package upgrader** | Holder of this package's `UpgradeCap` |

## The token

| Property | Value |
|---|---|
| Type | `multicoin::Balance`, a Sui object with `key` and `store` |
| Collection | One `multicoin::Collection` per vault |
| `asset_id` | `(variant_id << 32) \| type_id`; each part must fit in 32 bits |
| One unit, mass items | 0.0001 kg. 4 display decimals: `12_345` is 1.2345 kg, and 1 kg is `10_000` |
| One unit, counted items | 1 item. No decimals |
| Backing | 1:1, exact. Nothing is rounded and no fee is taken on deposit or redeem |

The world stores mass at 9 decimals, so one receipt unit is 100,000 of its base
units. `port::check_in` takes a quantity in **base units**; the receipt it returns
is in **receipt units**. `vault::receipt_unit(variant)` converts, and so does
`vault::unit_for_decimals` with the decimals the vault records for each asset
(`vault::recorded_decimals`).

**Is this receipt genuine?** Anyone can create a multicoin collection. A receipt
is real only if its `collection_id` equals `vault::collection_id` of the vault's
`VaultConfig`. That config's address can be computed from the structure's id with
`vault::vault_address`, so no index has to be trusted.

## The life of a vault

```mermaid
stateDiagram-v2
    [*] --> Open: create_vault
    Open --> Closed: close_deposits
    Closed --> Open: open_deposits
    Open --> Reclaimed: reclaim
    Closed --> Reclaimed: reclaim
    Reclaimed --> Open: resume_vault
```

A vault is never deleted. Each structure has at most one, for good. A renounced
vault moves between Open and Closed but can never become Reclaimed.

| | Open | Closed to deposits | Reclaimed |
|---|---|---|---|
| Hold, send, split, join, trade, burn receipts | Yes | Yes | Yes |
| Deposit items for receipts | Yes | No | No |
| Redeem receipts | Yes | Yes | **No** |
| Move stock between the vault's Inventories | Yes | Yes | No |
| Switch power through the vault | Yes | Yes | No |
| Who controls the structure | The vault | The vault | Its owner |

## What a receipt holder can do

### Deposit items and get a receipt

**What happens.** You dock, choose items from your ship's hold, and sign once.
The items move into the vault and a receipt for exactly that amount comes back.

```mermaid
flowchart TD
    A[Deposit from a ship] --> B{You hold the ship's owner cap?}
    B -- no --> X1[Refused]
    B -- yes --> C{Ship's Inventory online and holding the amount?}
    C -- no --> X2[Refused: power the ship's Inventory or lower the amount]
    C -- yes --> D{Vault running?}
    D -- no --> X3[Refused: vault is reclaimed]
    D -- yes --> E{Deposits open?}
    E -- no --> X4[Refused: the operator closed the vault]
    E -- yes --> H{Each Inventory named is the vault's, and online?}
    H -- no --> X7[Refused: anyone can refuel and switch on, or add an Inventory]
    H -- yes --> G{Room in each for its rows?}
    G -- no --> X6[Refused: route the rows elsewhere]
    G -- yes --> F{Ship docked at the vault?}
    F -- no --> X5[Refused: dock first]
    F -- yes --> K{Vault holds enough of this item for the receipts already out?}
    K -- no --> X8[Refused: the vault is short of it]
    K -- yes --> I[Items locked, one receipt minted]
```

**You route.** `port::check_in_batch` takes one row per part: an item, a
quantity in base units, the ship's Inventory it leaves and the vault's Inventory
it enters. One call can carry many items, from and to several Inventories. The
app reads the stacks and the room on chain and chooses; a good choice keeps each
item in as few Inventories as it can, since every stack is its own storage entry
and a redemption pays per Inventory it touches.

**Row order.** Every batch call in `port` takes its rows in the same order,
whichever way the cargo moves: `asset_ids`, `ship_inventory_ids`,
`hub_inventory_ids`, `quantities`. The Inventory ids are all `vector<u64>`, so
swapped sides still build, and then fail on an Inventory the other side lacks.

**Under the hood.** `port::check_in_batch` runs these steps in one transaction:

1. It withdraws the rows from the ship as the ship's owner, one world request per
   ship Inventory. The first time, it adds an owner-only action to the ship for
   that Inventory (`wr_out_<id>`).
2. It deposits them through the vault's `wr_deposit` actions, one request per
   vault Inventory. Those actions, and the structure's access rule for incoming
   cargo, all require a `Mint` marker that only this package can supply. The
   world checks room, power and the 0.01 kg minimum for each part.
3. For each item, it checks that before this deposit the vault held enough of it
   for the receipts already out. Then it records the item's decimals on the
   collection if they are not yet, mints one receipt of `quantity / unit` units
   for all the item's rows and emits one `ReceiptMintedEvent`.

| Call | Use it to |
|---|---|
| `port::check_in_batch` | Deposit from a ship, routed by you, one receipt per item |
| `receipt::deposit_items` | Deposit `Item`s your transaction already holds, one Inventory each |
| `port::check_in`, `receipt::deposit_for_receipt` | Version 1's calls: one item, into the primary Inventory only |

A plan made against stale balances aborts if another transaction changed them
first: read them again and retry.

**Getting the receipts out of the transaction.** `check_in_batch` and
`deposit_items` return a `vector<Balance>`, one receipt per item in the order
the items first appear in the rows. A transaction's `TransferObjects` command
cannot take a vector, so either pass it to `multicoin::batch_transfer` with the
recipient, or take each receipt out with `0x1::vector::pop_back` (last item
first) and drop the empty vector with `0x1::vector::destroy_empty`. Both were
checked on a local network.

No approval is needed from the operator, and the game server does not take part
in the deposit itself. It does sponsor the docking before it.

### Hold, send, split and join

Receipts are ordinary Sui objects. `multicoin` provides `split`, `join`,
`transfer` and their batch forms, and any object or package that accepts a
`store` object can hold one. Sending a receipt sends the claim. There is no
freeze, no allow-list, no expiry and no recovery of a lost or stolen receipt.

Two receipts join only if both the collection and the `asset_id` match. The same
ore from two vaults is two different tokens.

### Trade on Triex

Receipts trade in `triex::multicoin_pool` markets, one per vault, item and quote
currency. Anyone can open a market by paying the pool creation fee, for any quote
currency Triex has approved.

- **Quantities are receipt units**, so a mass item trades in steps of 0.0001 kg.
  Prices are in the quote currency's smallest unit per receipt unit, and the
  lowest is 1.
- **Resting orders hold the receipts.** Cancel the order, or withdraw what has
  settled, before redeeming them. They still count as outstanding meanwhile.
- **In a trading account**, the account's owner, or someone given a `WithdrawCap`,
  can take receipts out. A `TradeCap` allows trading but not withdrawing.
- A swap can also be paid straight from a wallet, without a trading account.
- **Trading does not check the vault.** Receipts of a reclaimed or emptied vault
  still trade. [Check the vault](#check-a-vault-before-you-rely-on-it) yourself.

Trading fees are set by Triex, not by this package; a share can go to the
operator. See the [Triex README](../triex/README.md).

### Redeem a receipt for items

**What happens.** You dock at the vault, choose a receipt and sign once. The
receipt is burned and the items arrive in your ship. You need not be the person
who deposited them.

```mermaid
flowchart TD
    A[Redeem a receipt] --> B{Vault running?}
    B -- no --> X1[Refused until its owner resumes the vault]
    B -- yes --> C{Receipt from this vault, with its matching item record?}
    C -- no --> X2[Refused]
    C -- yes --> W{Rows add up to exactly what the receipts claim?}
    W -- no --> X6[Refused]
    W -- yes --> F{Each Inventory named is the vault's, and online?}
    F -- no --> X4[Refused: anyone can refuel and switch on]
    F -- yes --> D{Each holds its rows?}
    D -- no --> X3[Refused: route elsewhere. If no Inventory has it, the vault is short]
    D -- yes --> E{"Mass item: each part at least 0.01 kg, and 0 or at least 0.01 kg left?"}
    E -- no --> J[Refused: change the rows, join stacks with move_stock, or join receipts]
    E -- yes, or a counted item --> G{Ship is yours, docked, has room and is online?}
    G -- no --> X5[Refused: fix the ship]
    G -- yes --> H[Receipt burned, items in your ship]
```

A refused redemption costs only gas. Burning and withdrawing happen in one
transaction, so a receipt is never burned without its items coming out.

**Under the hood.** `port::check_out_batch` takes receipts and one row per part:
an item, the ship's Inventory it enters, the vault's Inventory it leaves and a
quantity in base units. That is the [row order](#deposit-items-and-get-a-receipt)
of `check_in_batch`, ship before vault, though the cargo moves the other way. The
rows must add up to exactly what the receipts claim, item by item. It burns the
receipts, withdraws through the vault's `wr_redeem` actions, one world request
per vault Inventory, and deposits into your ship as its owner, one request per
ship Inventory. The withdrawals need a `Redeem` marker that only this package can
supply. The world's `Item` object cannot be kept in a wallet, so it must land in
an Inventory in the same transaction.

**No `Variant` needed.** Converting receipt units to base units needs the item's
decimals. The vault records them on its collection at deposit
(`vault::recorded_decimals`), so a batch redemption reads them there. Multicoin
deletes the record when the last receipt of the item burns, and the next deposit
records it again. Receipts version 1 minted, with no deposit of the item since,
have no record: anyone can add it once with `receipt::record_decimals`, passing
the item's world `Variant`.

| Call | Use it to |
|---|---|
| `port::check_out_batch` | Redeem many receipts into a ship, routed by you |
| `receipt::redeem_items` | Get the `Item`s and place them yourself in the same transaction |
| `port::check_out`, `receipt::redeem_receipt` | Version 1's calls: one receipt, from the primary Inventory only, with the item's `Variant` |

**The 0.01 kg rule for mass items.** The world refuses to move less than 0.01 kg
(100 units), or to leave a stack above zero but below that. Say a vault holds
150 units, with 60 owned by one person and 90 by another:

- Neither can redeem alone, because both amounts are under 100.
- Someone who held 100 could not redeem either, because 50 would be left.
- Whoever joins all 150 can redeem them together.

Counted items have no such minimum.

The rule applies to every part and every stack it leaves. Small stacks spread over
Inventories may be unable to pay a claim between them: 150 units in each of two
Inventories cannot pay 200. Anyone can join them first with `custody::move_stock`,
which moves stock between the vault's Inventories and leaves receipts as they are.
It works while deposits are closed, and needs room in the destination and both
Inventories online.

### Check a vault before you rely on it

```mermaid
flowchart TD
    A[Should I accept this receipt?] --> B{Collection is the vault's own?}
    B -- no --> X[Not a receipt from this vault]
    B -- yes --> C{is_reclaimed?}
    C -- yes --> R["Redeems nothing until its owner resumes the vault"]
    C -- no --> D{is_solvent for this item?}
    D -- no --> S["Items are missing: first to redeem gets paid"]
    D -- yes --> E{reclaim_renounced?}
    E -- no --> T["Backed now, but only as good as the operator"]
    E -- yes --> U["Backed, and the operator cannot take the items"]
```

| View | Answers |
|---|---|
| `vault::is_reclaimed(config)` | Has the owner taken the structure back? |
| `vault::reclaim_renounced(config)` | Has the operator permanently given that up? True for every vault version 1 made |
| `receipt::is_solvent(config, collection, entity, variant)` | Do the vault's Inventories cover every receipt for this item? False on a reclaimed vault with receipts out |
| `receipt::enabled_inventories(config, entity)` | Which Inventories can receipts redeem from? None on a reclaimed vault |
| `vault::home_entity_id(config)` | Which structure is this, reclaimed or not? |

These describe the present. On a vault that has not renounced, the operator can
reclaim in the very next transaction.

### Burn a receipt without redeeming

`multicoin::burn` destroys a receipt and gives nothing back. Its use is clearing
out receipts that can never be redeemed, such as those of a deleted structure. The
items, if they still exist, become surplus that no receipt claims.

### Give items to a vault

`port::check_in_batch`'s twin `port::donate_batch` takes the same rows and moves
the items into the vault without minting a receipt; `receipt::donate_items` does
it for `Item`s the transaction already holds. The items are given for good.

This is how a [short vault](#what-no-vault-can-prevent) is made whole: once its
Inventories hold what the outstanding receipts for an item claim, it takes
deposits of that item again. Anyone can do it, the operator included. Items given
beyond the shortfall are surplus that no receipt claims. Like a deposit, a
donation needs a docked ship and deposits open, and emits
`receipt::ItemsDonatedEvent`.

### Keep a vault running

A vault without power cannot accept or release items. Everyone has an interest in
fixing that, so anyone may:

| Action | How |
|---|---|
| Refuel | Through the game, which sponsors it |
| Switch the grid on | `upkeep::power_on` |
| Bring a generator or fuel bay online | `upkeep::generator_on`, `upkeep::fuel_bay_on` |
| Bring an Inventory online | `upkeep::inventory_on`, `upkeep::enabled_inventory_on` |
| Switch off an Inventory that overloads the grid | `upkeep::shed_inventory` |
| Several of these in one transaction | `upkeep::open_session`, then any `session_*` call, then `close_session` |
| Make a newly installed Inventory back the vault | `custody::add_inventory` |
| Join an item's stacks in one Inventory, or empty one | `custody::move_stock` |

A grid that runs dry switches itself off. **Refuelling does not switch it back
on**: call `power_on` afterwards.

Switching an Inventory on aborts with `upkeep::EWouldOverload` if the online
generators cannot carry the Firm power it draws, so nobody can trip the grid
that way. Version 1's `inventory_on` lacks that check and stays callable, so it
can still overload the grid through the primary Inventory. A grid that wants
more Firm power than it has stays off whatever `power_on` does: anyone may then
`shed_inventory` an Inventory backing the vault, which aborts unless the grid is
overloaded and the switch-off lowers its Firm load, then call `power_on`. The
vault lends its own owner cap for these calls and takes it back before the call
ends, so the caller never controls it.

**One transaction, one signature.** Each call above borrows the owner cap
through its own `Receiving` ticket, and a ticket works once per transaction. To
bring a vault back in one go, open a session: `upkeep::open_session` borrows the
cap once, `session_fuel_bay_on`, `session_generator_on`, `session_inventory_on`,
`session_shed_inventory` and `session_power_on` use it, in any order and as often
as needed, and `upkeep::close_session` returns it. The session cannot outlive the
transaction, and nothing else can use the cap meanwhile. For example, recovering
from a trip is `open_session`, `session_shed_inventory`, `session_power_on`,
`close_session`.

## What a vault operator can do

### Create a vault

`receipt::create_vault` turns a structure into a vault. The structure's owner cap
goes into the vault's custody, and the creator receives the `OperatorCap`.
`receipt::share_vault` must follow in the same transaction. If the owner cap is in
a wallet instead of on a Character, use `create_vault_with_held_cap`.

The structure must:

- have at least one Inventory, and **every** Inventory must be empty;
- be Owned, not open to everyone, with no manifest attached and no access rules;
- have an owner cap the game marked as transferable;
- have no owner actions. Using `port` with this structure as the *ship* adds some,
  which must be disabled first;
- not have had a vault before. A reclaimed one is resumed instead.

After that, all of its Inventories back the receipts, anyone may dock and refuel,
and cargo moves only by minting or redeeming.

### Add Inventories later

Once the game has installed a module, anyone can call `custody::add_inventory`.
Items already in it become surplus. Whether the game server lets a player change
modules while the vault holds the owner cap is up to the server and has not been
tested. If it does not, [reclaim](#reclaim-the-structure), change the modules and
resume.

### Day-to-day controls

| Action | Call | Notes |
|---|---|---|
| Stop new deposits | `custody::close_deposits` | Redeeming continues |
| Accept deposits again | `custody::open_deposits` | A separate transaction from closing |
| Switch the grid on or off | `upkeep::set_power_grid` | Off blocks deposits and redemptions until someone switches it on |
| Let a crew run power from the game | `upkeep::follow_manifest_for_power` | Power only, never cargo. To undo it, empty the list or point to another |
| Choose who receives the operator's share of trading fees | [`triex_hub_operator_adapter`](../triex_hub_operator_adapter/README.md) | Anyone can trigger the payout, which always goes to the chosen address |

The operator cannot mint receipts without a deposit, take back someone's receipt,
choose where items are kept, or remove them while the vault runs.

**Before the game removes an Inventory,** its items have to leave: the world destroys
whatever is inside. Anyone can move them to another Inventory with
`custody::move_stock`, whether deposits are open or closed; holders can also
redeem them.

### Reclaim the structure

`custody::reclaim` returns the structure's owner cap, at once and whatever receipts
are outstanding. The owner might want it to change modules, or for good.

```mermaid
flowchart TD
    A[Operator calls reclaim] --> B{This vault's OperatorCap?}
    B -- no --> X1[Refused]
    B -- yes --> C{Reclaim renounced, or a version 1 vault?}
    C -- yes --> X2[Refused, always]
    C -- no --> E[Owner cap sent to new_owner, OperatorCap deleted]
    E --> F[Receipts redeem nothing until a resume]
```

**For the owner:**

- The cap goes to the address given as `new_owner`: a wallet, or a Character's
  address. **A wrong address loses the structure.**
- The new owner has full control, including over the items. Nothing on chain makes
  them keep the items there.
- The vault's actions and rules are removed from the structure.

**For holders:** receipts cannot be redeemed, though they can still be sent and
traded. A buyer gets the same claim, which redeems nothing either until a
resume, and Triex markets do not check the vault, so apps should show that it is
reclaimed wherever its receipts trade. If the owner resumes with the items in
place, every receipt works again. If they took some and resume anyway, receipts
for those items are short: they share what is left, first come, first served,
and the vault takes no deposit of those items until the claims are covered
again, by [giving items](#give-items-to-a-vault) or burning receipts. If the
owner never resumes, the receipts have nothing behind them.

### Resume a reclaimed vault

`custody::resume_vault` puts the cap back into custody, on the same collection.
**Whoever owns the structure now** can do this; the old `OperatorCap` is gone and is
not needed. They receive a new one.

```mermaid
flowchart TD
    A[Structure owner calls resume_vault] --> B{This vault's structure, and its current cap?}
    B -- no --> X1[Refused]
    B -- yes --> C{Access settings and owner actions clean, as for a new vault?}
    C -- no --> X2[Refused: clear them]
    C -- yes --> F[Vault open, every installed Inventory backs it, new OperatorCap]
```

Unlike a new vault, the Inventories need not be empty, and nothing checks that
the items are still there. Whatever they hold backs the receipts again; items with
no receipt stay in the vault as surplus. An item the vault is short of takes no
deposits until its stock covers its claims again, so new depositors never pay
the old holders. An owner who means to make holders whole can
[give the missing items](#give-items-to-a-vault) after resuming. A structure
never gets a second vault, so an owner cannot leave short receipts behind and
start afresh.

### Give up reclaiming for good

`custody::renounce_reclaim` lets an operator make receipts independent of their own
word. It can be called at any time while the vault is running.

- It cannot be undone, and it binds anyone who later acquires the `OperatorCap`.
- The structure stays in the vault for good, **even once no receipt is left**.
- The day-to-day controls remain, so the operator can still interrupt redemptions
  by switching power off. Anyone can switch it on again.

### Sell or hand over the vault

Transferring the `OperatorCap` transfers the vault, including the right to reclaim
unless that was renounced. The fee payout address does not follow it: change it in
the same transaction, as the
[adapter README](../triex_hub_operator_adapter/README.md#selling-a-hub) describes.

## Who has which permissions

### By action

"Holder" means anyone who has a receipt. ✅ allowed, ❌ not allowed.

| Action | Anyone | Holder | Power crew | Operator | Game server |
|---|---|---|---|---|---|
| Dock at the vault, refuel it | ✅ | ✅ | ✅ | ✅ | Sponsors it |
| Deposit own items for a receipt | ✅ | ✅ | ✅ | ✅ | |
| Redeem a receipt | ❌ | ✅ | ❌ | ❌ | |
| Send, split, join, trade, burn a receipt | ❌ | ✅ | ❌ | ❌ | |
| Mint a receipt without a deposit | ❌ | ❌ | ❌ | ❌ | ❌ |
| Switch power on | ✅ | ✅ | ✅ | ✅ | |
| Switch the grid off | ❌ | ❌ | ✅ | ✅ | |
| Switch a generator, fuel bay or module off | ❌ | ❌ | ✅ | ❌ | |
| Enable a new Inventory, `open_docking` | ✅ | ✅ | ✅ | ✅ | |
| Install or uninstall an Inventory | ❌ | ❌ | ❌ | ❌ | ✅ |
| Close or open deposits | ❌ | ❌ | ❌ | ✅ | |
| Choose the power crew, set the fee payout address | ❌ | ❌ | ❌ | ✅ | |
| Reclaim | ❌ | ❌ | ❌ | ✅ unless renounced | |
| Renounce reclaiming | ❌ | ❌ | ❌ | ✅ | |
| Resume a reclaimed vault | Structure owner only | | | | |
| Retire old package versions (`retire_older_versions`) | ✅ | ✅ | ✅ | ✅ | |
| Move cargo between the vault and the game world | ❌ | ❌ | ❌ | ❌ | Only by [issuing a new owner cap](#what-no-vault-can-prevent) |

A person can have several roles: an operator who also holds receipts redeems them
like anyone else. Editing the power crew's list belongs to that list's author
(`ManifestCap`), who may not be the operator.

### How the structure decides

Every action on a structure asks for a permission. The vault configures the
structure so that each question has one answer:

```mermaid
flowchart TD
    A[Someone acts on the vault structure] --> B{Presents its owner cap?}
    B -- yes --> O["Allowed. Only the vault has it, and it lends it only to its own functions"]
    B -- no --> C{Which permission?}
    C -- "Cargo in" --> M{Has this package's Mint marker?}
    M -- yes --> M1[Allowed: a receipt is minted]
    M -- no --> N[Refused]
    C -- "Cargo out" --> R{Has this package's Redeem marker?}
    R -- yes --> R1[Allowed: a receipt is burned]
    R -- no --> N
    C -- "Refuel or dock" --> P[Anyone, if the game sponsors it]
    C -- "Power controls" --> Q{Operator set a power crew list?}
    Q -- "yes, and caller is on it" --> Q1[Allowed]
    Q -- otherwise --> N
    C -- "Cargo to or from the game world, or anything else" --> N
```

The markers sit in the access rule as well as in the vault's actions, so an action
added under the same name does not get around them. `custody::move_stock` uses both
markers in one call: what leaves one Inventory enters another.

Each Inventory has three vault actions: `wr_deposit_<id>` and `wr_redeem_<id>`
(no suffix on the primary Inventory), and `wr_move_<id>`, which has the same
requirements as the deposit action and is used only by `move_stock`. Closing
deposits removes the deposit actions and leaves the other two, so redeeming and
moving stock go on. Only this package can meet the `Mint` marker on the move
action, so nobody else can deposit through it.

Releasing or abandoning a structure needs its owner cap too. The vault has no
function for either, so neither can happen while it runs.

### Who can take the items

```mermaid
flowchart TD
    A[Can someone take the items without burning receipts?] --> G{The game server?}
    G -- yes, always --> G1[Trust in CCP]
    A --> U{The package upgrader?}
    U -- yes, by changing the code --> U1[Trust in whoever holds the UpgradeCap]
    A --> O{The operator?}
    O --> O1{Reclaim renounced?}
    O1 -- no --> O2[Yes: reclaim, then empty the structure]
    O1 -- yes --> O3[No]
    A --> E[Anyone else: no]
```

### What no vault can prevent

These apply to every vault, renounced ones included.

| Who | Can | Effect on receipts |
|---|---|---|
| Game server | Uninstall or migrate an Inventory, or delete the structure | The items leave the vault. Receipts without backing remain |
| Game server | Issue a new owner cap to someone | They can empty the structure. The vault's power, `add_inventory`, deposit and reclaim controls stop working |
| Game server | Refuse to sponsor docking or refuelling | Nobody new can reach the vault, or its fuel runs out |
| Package upgrader | Publish new code under the same types | Anything this document says could change |

When a vault is short of an item, every receipt for it is still an equal claim, so
**redemption is first come, first served**. The vault takes no deposits of that
item until its stock covers its claims again, so new depositors never pay old
holders. Anyone can [give the missing items](#give-items-to-a-vault) to make it
whole; burning receipts also brings the claims down. `is_solvent` tells.

## Limits to design around

**For everyone**

- Depositing and redeeming happen at the structure, with a docked ship. Only the
  receipt can travel.
- Both sides must belong to the same game tenant.
- Stock in an Inventory without power cannot be redeemed until someone switches it on.
- Mass amounts under 0.01 kg cannot be redeemed, nor be left behind.
- Deposits are open to all, so anyone can fill a vault's capacity.
- Receipts sent to a wrong address, or burned, are gone.

**For app builders**

- The `upkeep` calls take the name the game gave the power action on that structure
  (`set_power_grid`, `set_generator`, `set_fuel_bay` and `set_desired_state` on the
  `dev` deployment). Read it from the structure.
- These calls borrow the vault's owner cap, and a transaction can borrow it only
  once per vault: everything in `upkeep`, plus `add_inventory`, `open_docking`,
  `close_deposits`, `open_deposits` and `reclaim`. Use separate transactions,
  or, for the upkeep calls anyone may make, one
  [session](#keep-a-vault-running). Deposits, redemptions, donations,
  `move_stock` and `renounce_reclaim` do not borrow it.
- On a reclaimed vault the owner cap has left, so no transaction can borrow it:
  the calls that take it cannot even be built. Read `vault::is_reclaimed` first.
- Batch calls take one row per part as parallel vectors of the same length. One
  call handles any number of items; what limits it is the transaction's gas and
  its 1,000 objects, counted per stack and Inventory touched.
- Anyone can deposit, so anyone can spread an item over every Inventory on
  purpose. It costs them, and `move_stock` undoes it.
- That cap is a `Receiving` argument whose version changes with every use. Read it
  fresh, and retry if another transaction got there first.
- The fee payout address cannot be changed between a reclaim and the resume.
- Show the vault's trust level next to a receipt or its price: reclaimed, short,
  operator-dependent or renounced.

## Vaults made by version 1

After the package is upgraded, vaults made by version 1 keep their collection and
receipts. They differ in these ways:

| Version 1 vault | What to do |
|---|---|
| Players cannot dock; the structure refuses them | Anyone calls `custody::open_docking`, once |
| Only its first Inventory backs the receipts | Anyone calls `custody::add_inventory` for each other one |
| No Inventory has a move action, so `move_stock` refuses (`receipt::EMoveNotEnabled`) | Anyone calls `custody::add_inventory` for each Inventory, the primary one included |
| Its operator had no way to take the structure back | Nothing: they still have none. It counts as renounced, so `reclaim` and `renounce_reclaim` refuse it |

Its receipts were sold when the structure could not leave the vault, and the
upgrade keeps it that way. Only a vault created by version 2 or later can be
reclaimed (`vault::created_by` tells which version created it).

The version 1 functions stay callable after an upgrade, as Sui keeps old package
versions. A vault created through the old version needs the same two calls, and
can never be reclaimed either.

An app still calling version 1 to deposit or redeem uses the primary Inventory only,
and its deposits skip the check that the vault is not short of the item and record
no decimals. It cannot deposit once that is full, nor redeem what is kept in the
others. The version 1 calls in this version (`check_in`, `check_out`,
`deposit_for_receipt`, `redeem_receipt`) use the primary Inventory only too: their
signatures cannot take routing. Called through this version, they say so: a
deposit the primary Inventory has no room for aborts with `receipt::EPrimaryFull`,
and a redemption it holds too little for, while the vault's Inventories together
hold enough, aborts with `receipt::EStockElsewhere`. Both name the batch call to
use instead. Where no other Inventory could help, the world's own error stands.

## Retiring old versions

Sui keeps every published version of a package callable. To stop an old version
from being used, each function added since version 1 takes the shared
`VaultRegistry` and aborts with `vault::EVersionRetired` once the registry's
`min_version` is above the version it was published in. These are `create_vault`
(which took the registry already), everything in `custody`, the batch calls
(`port::check_in_batch`, `check_out_batch`, `receipt::deposit_items`,
`redeem_items`), donating (`port::donate_batch`, `receipt::donate_items`),
`receipt::record_decimals`, `upkeep::enabled_inventory_on`,
`upkeep::shed_inventory`, `upkeep::open_session` and every `session_*` call. A
`Session` opened through a later version has the same type, so each session call
checks its own version too.

`vault::retire_older_versions(registry)` raises `min_version` to the version of
the package it is called through. Anyone may call it, as it only moves to code
the package upgrader has already published, and it never lowers it. So an
upgrade can force itself: for example, version 3 adds a notice period to
`reclaim`; once anyone calls `retire_older_versions` through version 3, version
2's `reclaim` without notice aborts. Until then both work, so call it in the
transaction right after the upgrade. A version that wants a transition period
instead makes `retire_older_versions` do nothing, and retires in a later one.

**What stays callable.** Functions version 1 already had cannot take a new
argument, since an upgrade cannot change their signatures: depositing,
redeeming, `port` and the `upkeep` calls version 1 had (`power_on`,
`generator_on`, `fuel_bay_on`, `inventory_on`, `set_power_grid`,
`follow_manifest_for_power`). Their code in every version stays callable, so a
retired version still mints and redeems, and version 1's `inventory_on` still
switches the primary Inventory on without checking the grid can carry it. A fix
in one of them is optional for callers, and a later version cannot remove what
they allow.

**For app builders:** call these functions through the latest package id, and
pass the shared `VaultRegistry`, the one `create_vault` takes.

## Errors

The error a user is most likely to meet, and what to do about it.

| Error | Meaning | What helps |
|---|---|---|
| `vault::EVaultReclaimed` | Its owner has taken the structure back. Nothing deposits, redeems or runs upkeep | Nothing on chain: wait for the owner to resume it. The receipt still trades, but it redeems nothing for its next holder either, so an app selling it should show `vault::is_reclaimed` to the buyer |
| `receipt::EWrongEntity` | Wrong structure for this vault | Pass the vault's own, `vault::home_entity_id` |
| `receipt::EDepositsClosed` | The operator has closed the vault to deposits. Receipts still redeem | Wait, or deposit at another vault |
| `receipt::EDepositsNotEnabled` | The Inventory named does not back the vault | Route elsewhere, or `add_inventory` |
| `receipt::ERedeemNotEnabled` | The Inventory named does not back the vault | Route elsewhere, or `add_inventory` |
| `receipt::EMoveNotEnabled` | `move_stock` into an Inventory with no move action: one not added, or any Inventory of a version 1 vault | `custody::add_inventory` for it |
| `receipt::EWrongTotal` | A batch redemption's rows do not add up to what its receipts claim, item by item | Fix the rows, or split the receipts to match |
| `batch::ELengthMismatch`, `EEmptyBatch` | The batch's vectors differ in length, or are empty | One value per row in each |
| `vault::EDecimalsNotRecorded` | A receipt version 1 minted, with no record of its item's decimals | `receipt::record_decimals` once, or `port::check_out` with its `Variant` |
| `inventory::EOverCapacity` | An Inventory named has no room for its rows | Route them elsewhere |
| `inventory::item::EInsufficientQuantity` | An Inventory named holds less than its rows take | Route them elsewhere. If no Inventory has it, the vault is short |
| `inventory::item::EBelowMinimum`, `ERemainderBelowMinimum` | A mass part under 0.01 kg, or one that would leave less than that | Change the rows, `move_stock` to join stacks, or join receipts |
| `receipt::EShortOfItem` | The vault holds less of this item than its receipts claim, so it takes no deposit of it | Deposit at another vault. It reopens once someone gives the missing items (`port::donate_batch`) or enough receipts are burned |
| `receipt::EPrimaryFull` | A version 1 call: the primary Inventory has no room, but the vault has others | `port::check_in_batch`, routed to another Inventory |
| `receipt::EStockElsewhere` | A version 1 call: the primary Inventory holds too little, but the others hold the rest | `port::check_out_batch`, routed over the Inventories that hold it |
| `vault::EWrongCollection` | The receipt is from another vault | Redeem at its own vault |
| `vault::EWrongVariant` | The `Variant` passed is not this receipt's item | Pass the matching record |
| `vault::EVersionRetired` | The app called a retired version of this package | Call it through the latest package id |
| `core::entity::ENotDocked`, `EWrongSource` | The ship is not docked at the vault | Dock |
| `core::access::EOwnerOnly` | The structure's rules refuse this caller | On docking at a version 1 vault, `open_docking` |
| `power::grid_load::EOutOfFuel`, `ENoGrant`, `EModuleOff` | An Inventory used, the ship's or the vault's, is not online | Refuel, then switch on |
| `upkeep::EWouldOverload` | The online generators cannot carry the Inventory being switched on | Bring more generators or fuel online first |
| `upkeep::ENotOverloaded` | `shed_inventory` on a grid that carries its load, or on an Inventory whose switch-off would not lighten it | Nothing to shed. Call `power_on` if the grid is off |
| `upkeep::EWrongSession` | A session call, or `close_session`, given another vault's `VaultConfig` | Pass the vault the session was opened on |
| `upkeep::EInventoryNotEnabled` | `enabled_inventory_on` or `shed_inventory` named an Inventory that does not back the vault | Name one of `receipt::enabled_inventories`, or `add_inventory` first |
| `receipt::ENoReceipts` | `record_decimals` for an item with no receipt outstanding | Nothing to record: the next deposit records it |
| `vault::EDecimalsMismatch` | A deposit's item has other decimals than the vault recorded for it | Deposit at another vault. The record clears once the item's last receipt burns |

The world's errors apply to the ship's Inventories as much as the vault's.

For operators and owners:

| Error | Meaning |
|---|---|
| `vault::EVaultExists` | This structure already has a vault. Resume it |
| `vault::EWrongOperator` | The `OperatorCap` is for another vault |
| `receipt::EInventoryNotEmpty` | Empty every Inventory before creating the vault |
| `receipt::EPolicyNotClean`, `EOwnerActionsExist` | Clear the access settings or owner actions first |
| `custody::EReclaimRenounced` | Reclaiming was given up for good, or version 1 created the vault |
| `custody::EAlreadyClosed`, `EAlreadyOpen` | `close_deposits` on a closed vault, or `open_deposits` on an open one |
| `custody::EAlreadyEnabled` | `add_inventory` for an Inventory that already backs the vault |
| `custody::ENoInventory` | `add_inventory` for a component id with no Inventory installed |
| `custody::ESameInventory` | `move_stock` from an Inventory to itself |

## Events

| Event | When |
|---|---|
| `receipt::VaultInitializedEvent` | A vault is created |
| `receipt::InventoryEnabledEvent` | An Inventory starts backing the vault |
| `receipt::ReceiptMintedEvent` | A deposit |
| `receipt::ReceiptRedeemedEvent` | A redemption |
| `receipt::ItemsDonatedEvent` | Items given to the vault with no receipt |
| `custody::DepositsOpenChangedEvent` | Deposits closed or opened |
| `custody::DockingOpenedEvent` | `open_docking` ran on the vault |
| `custody::StockMovedEvent` | `move_stock` moved stock between two of the vault's Inventories |
| `custody::VaultReclaimedEvent` | The structure left the vault |
| `custody::VaultResumedEvent` | It came back, with a new `OperatorCap` |
| `custody::ReclaimRenouncedEvent` | Reclaiming was given up for good. None comes for a version 1 vault: check `reclaim_renounced` |
| `vault::VersionsRetiredEvent` | Package versions below `min_version` stopped working |

In the mint and redeem events, `quantity` is in the world's base units and `amount`
in receipt units. `receipt_decimals` applies to `amount`. Transfers, splits, joins
and burns are reported by `multicoin`. A redemption emits a `multicoin` burn event
as well, so a burn alone does not mean a receipt was discarded.

Power, docking and access rule changes are reported by the world contracts, as is
each Inventory a deposit or redemption used (`ItemDeposited`, `ItemWithdrawn`). There
can be several per receipt event, and a batch reports them as `ItemsDeposited` and
`ItemsWithdrawn`. Take vault totals from the receipt events: `move_stock` shows up
as a withdrawal and a deposit there too.

## Source

| Module | Contains |
|---|---|
| [`vault`](sources/vault.move) | The vault's record, units, minting and burning, trust views, versions |
| [`receipt`](sources/receipt.move) | Creating a vault, depositing, redeeming, solvency |
| [`batch`](sources/batch.move) | Grouping a batch's rows by Inventory |
| [`custody`](sources/custody.move) | Inventories, deposits, moving stock, reclaim, resume, renounce |
| [`port`](sources/port.move) | One-call deposit and redeem for a docked ship, batched and routed |
| [`upkeep`](sources/upkeep.move) | Power |

Run the tests from this folder with `sui move test --build-env live --package-size 16`.
