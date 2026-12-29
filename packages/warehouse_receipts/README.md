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
2. A receipt names an item, not a compartment. Nobody picks an Inventory: deposits
   fill the ones backing the vault in order, and a redemption draws on as many as
   it needs.
3. Depositing and redeeming both need a ship or structure **docked** at the
   vault, and Inventories must be **online**; those that are not are passed over. Holding, sending and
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
is in **receipt units**. `vault::receipt_unit(variant)` converts.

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
    E -- yes --> H{Any of the vault's Inventories online?}
    H -- no --> X7[Refused: anyone can refuel and switch on]
    H -- yes --> G{Room in the online ones together?}
    G -- no --> X6[Refused: lower the amount]
    G -- yes --> F{Ship docked at the vault?}
    F -- no --> X5[Refused: dock first]
    F -- yes --> K{Vault holds enough of this item for the receipts already out?}
    K -- no --> X8[Refused: the vault is short of it]
    K -- yes --> I[Items locked, one receipt minted]
```

**Under the hood.** `port::check_in` runs these steps in one transaction:

1. It withdraws the items from the ship as the ship's owner. The first time, it
   adds an owner-only action to the ship for that Inventory (`wr_out_<id>`).
2. It deposits them through the vault's `wr_deposit` action. That action, and the
   structure's access rule for incoming cargo, both require a `Mint` marker that
   only this package can supply.
3. It checks that, before this deposit, the vault held enough of the item for
   the receipts already out. Then it mints one receipt of `quantity / unit`
   units and emits one `ReceiptMintedEvent`, for the total.

**Where the items go.** The primary Inventory (the one named when the vault was
created) is filled first, then the others in the order they were installed. Cargo
that does not fit in one goes on in the next. The world cannot split an `Item`, so
in that case `check_in` puts the items back in the ship and withdraws them again in
parts. For mass items no part is under
[0.01 kg](#redeem-a-receipt-for-items).

| Call | Use it to |
|---|---|
| `port::check_in` | Deposit from a ship, spread over the vault's Inventories as needed |
| `receipt::deposit_for_receipt` | Deposit an `Item` your transaction already holds. It goes whole into the first Inventory with room for it |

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
    B -- no --> X1[Refused: wait for a resume, or sell the receipt]
    B -- yes --> C{Receipt from this vault, with its matching item record?}
    C -- no --> X2[Refused]
    C -- yes --> F{Any of the vault's Inventories online?}
    F -- no --> X4[Refused: anyone can refuel and switch on]
    F -- yes --> D{Online ones together hold the whole amount?}
    D -- "no, but offline ones hold the rest" --> S[Refused: anyone can switch them on]
    D -- "no, nor do the offline ones" --> X3[Vault is short: see What no vault can prevent]
    D -- yes --> E{"Mass item: at least 0.01 kg taken, and 0 or at least 0.01 kg left?"}
    E -- no --> J[Refused: join receipts or change the amount]
    E -- yes, or a counted item --> G{Ship is yours, docked, has room and is online?}
    G -- no --> X5[Refused: fix the ship]
    G -- yes --> H[Receipt burned, items in your ship]
```

A refused redemption costs only gas. Burning and withdrawing happen in one
transaction, so a receipt is never burned without its items coming out.

**Under the hood.** `port::check_out` burns the receipt, withdraws through the
vault's `wr_redeem` action, and deposits into your ship as its owner. The withdraw
needs a `Redeem` marker that only this package can supply. The world's `Item`
object cannot be kept in a wallet, so it must land in an Inventory in the same
transaction. The caller also passes the item's world `Variant` record, which is
frozen and says how to convert units.

**Where the items come from.** If one Inventory can pay the whole claim, the first
that can does. Otherwise they are drained in order until it is paid. The burn and
its `ReceiptRedeemedEvent` are for the total either way.

| Call | Use it to |
|---|---|
| `port::check_out` | Redeem into a ship, from as many Inventories as needed |
| `receipt::redeem_receipt` | Get one `Item` and place it yourself in the same transaction. One Inventory must be able to pay all of it |

**The 0.01 kg rule for mass items.** The world refuses to move less than 0.01 kg
(100 units), or to leave a stack above zero but below that. Say a vault holds
150 units, with 60 owned by one person and 90 by another:

- Neither can redeem alone, because both amounts are under 100.
- Someone who held 100 could not redeem either, because 50 would be left.
- Whoever joins all 150 can redeem them together.

Counted items have no such minimum.

The rule applies to every stack, and `check_out` divides the claim so that each part
and each remainder meets it. In rare cases only stacks of a few hundredths of a
kilogram are left and none can pay: 150 units in each of two Inventories cannot pay
200. `check_out` then combines them in one Inventory first. That counts as a
deposit, so it needs deposits open and room.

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
| `receipt::is_solvent(config, collection, entity, variant)` | Do the vault's Inventories cover every receipt for this item? Aborts on a reclaimed vault |
| `receipt::enabled_inventories(config, entity)` | Which Inventories can receipts redeem from? Aborts on a reclaimed vault |
| `vault::home_entity_id(config)` | Which structure is this, reclaimed or not? |

These describe the present. On a vault that has not renounced, the operator can
reclaim in the very next transaction.

### Burn a receipt without redeeming

`multicoin::burn` destroys a receipt and gives nothing back. Its use is clearing
out receipts that can never be redeemed, such as those of a deleted structure. The
items, if they still exist, become surplus that no receipt claims.

### Keep a vault running

A vault without power cannot accept or release items. Everyone has an interest in
fixing that, so anyone may:

| Action | How |
|---|---|
| Refuel | Through the game, which sponsors it |
| Switch the grid on | `upkeep::power_on` |
| Bring a generator or fuel bay online | `upkeep::generator_on`, `upkeep::fuel_bay_on` |
| Bring an Inventory online | `upkeep::inventory_on`, `upkeep::enabled_inventory_on` |
| Make a newly installed Inventory back the vault | `custody::add_inventory` |

A grid that runs dry switches itself off. **Refuelling does not switch it back
on**: call `power_on` afterwards. The vault lends its own owner cap for these calls
and takes it back before the call ends, so the caller never controls it.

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
whatever is inside. The operator has no call to move them to another Inventory.
Either holders redeem them, or the operator [reclaims](#reclaim-the-structure),
moves the items and resumes. A renounced vault has only the first way.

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
traded. If the owner resumes with the items in place, every receipt works again.
If they took some and resume anyway, receipts for those items are short: they
share what is left, first come, first served, and the vault takes no deposit of
those items until the claims are covered again. If the owner never resumes, the
receipts have nothing behind them.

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
deposits until burned receipts bring its claims down to the stock, so new
depositors never pay the old holders. A structure never gets a second vault, so
an owner cannot leave short receipts behind and start afresh.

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
added under the same name does not get around them. When `check_out` combines small
stacks it uses both markers in one call: what leaves one Inventory enters another.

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
item until burned receipts bring its claims down to the stock, so new depositors
never pay old holders. `is_solvent` tells.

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
  `close_deposits`, `open_deposits` and `reclaim`. Use separate transactions.
  Deposits, redemptions and `renounce_reclaim` do not borrow it.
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
| Its operator had no way to take the structure back | Nothing: they still have none. It counts as renounced, so `reclaim` and `renounce_reclaim` refuse it |

Its receipts were sold when the structure could not leave the vault, and the
upgrade keeps it that way. Only a vault created by version 2 or later can be
reclaimed (`vault::created_by` tells which version created it).

The version 1 functions stay callable after an upgrade, as Sui keeps old package
versions. A vault created through the old version needs the same two calls, and
can never be reclaimed either.

An app still calling version 1 to deposit or redeem uses the primary Inventory only,
and its deposits skip the check that the vault is not short of the item.
It cannot deposit once that is full, nor redeem what is kept in the others.

## Retiring old versions

Sui keeps every published version of a package callable. To stop an old version
from being used, each function added since version 1 takes the shared
`VaultRegistry` and aborts with `vault::EVersionRetired` once the registry's
`min_version` is above the version it was published in. These are `create_vault`
(which took the registry already), everything in `custody` and
`upkeep::enabled_inventory_on`.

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
retired version still mints and redeems. A fix in one of them is optional for
callers, and a later version cannot remove what they allow.

**For app builders:** call these functions through the latest package id, and
pass the shared `VaultRegistry`, the one `create_vault` takes.

## Errors

The error a user is most likely to meet, and what to do about it.

| Error | Meaning | What helps |
|---|---|---|
| `receipt::EWrongEntity` | Wrong structure for this vault, or the vault is reclaimed | Check `vault::is_reclaimed` |
| `receipt::EDepositsNotEnabled` | Deposits are closed, or no Inventory is enabled | Wait, or `add_inventory` |
| `receipt::ERedeemNotEnabled` | No installed Inventory is enabled | `add_inventory` |
| `receipt::ENoRoom` | The online Inventories have no room for this | A smaller amount, or switch another on |
| `receipt::ENotEnoughStock` | The online Inventories hold less than the claim | Switch the others on. If none is off, the vault is short |
| `receipt::EMinimumAmount` | A mass amount under 0.01 kg, or one that would leave less than that | Join receipts, or change the amount |
| `receipt::ENoSingleStack` | `redeem_receipt` found no Inventory that can pay it all | `port::check_out`, or split |
| `receipt::ECannotCombine` | Small stacks have to be combined, but deposits are closed or there is no room | Change the amount |
| `receipt::EShortOfItem` | The vault holds less of this item than its receipts claim, so it takes no deposit of it | Deposit at another vault. It reopens once enough receipts for the item are burned |
| `vault::EWrongCollection` | The receipt is from another vault | Redeem at its own vault |
| `vault::EWrongVariant` | The `Variant` passed is not this receipt's item | Pass the matching record |
| `vault::EVersionRetired` | The app called a retired version of this package | Call it through the latest package id |
| `core::entity::ENotDocked`, `EWrongSource` | The ship is not docked at the vault | Dock |
| `core::access::EOwnerOnly` | The structure's rules refuse this caller | On docking at a version 1 vault, `open_docking` |
| `inventory::EOverCapacity` | The ship is full | Make room, or a smaller amount |
| `inventory::item::EInsufficientQuantity` | The ship holds less than the deposit | A smaller amount |
| `inventory::item::EBelowMinimum`, `ERemainderBelowMinimum` | The deposit is under 0.01 kg, or would leave less than that in the ship | Change the amount |
| `power::grid_load::EOutOfFuel`, `ENoGrant`, `EModuleOff` | The ship's Inventory, or all of the vault's, are not online | Refuel, then switch on |

For operators and owners:

| Error | Meaning |
|---|---|
| `vault::EVaultExists` | This structure already has a vault. Resume it |
| `vault::EWrongOperator` | The `OperatorCap` is for another vault |
| `receipt::EInventoryNotEmpty` | Empty every Inventory before creating the vault |
| `receipt::EPolicyNotClean`, `EOwnerActionsExist` | Clear the access settings or owner actions first |
| `custody::EReclaimRenounced` | Reclaiming was given up for good, or version 1 created the vault |

## Events

| Event | When |
|---|---|
| `receipt::VaultInitializedEvent` | A vault is created |
| `receipt::InventoryEnabledEvent` | An Inventory starts backing the vault |
| `receipt::ReceiptMintedEvent` | A deposit |
| `receipt::ReceiptRedeemedEvent` | A redemption |
| `custody::DepositsOpenChangedEvent` | Deposits closed or opened |
| `custody::DockingOpenedEvent` | `open_docking` ran on the vault |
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
can be several per receipt event. Take vault totals from the receipt events: moves
between the ship and itself (a split deposit) or between two of the vault's
Inventories (combined stacks) show up as a withdrawal and a deposit there too.

## Source

| Module | Contains |
|---|---|
| [`vault`](sources/vault.move) | The vault's record, units, minting and burning, trust views, versions |
| [`receipt`](sources/receipt.move) | Creating a vault, depositing, redeeming, solvency |
| [`allocation`](sources/allocation.move) | The arithmetic of dividing an amount over Inventories |
| [`custody`](sources/custody.move) | Inventories, deposits, reclaim, resume, renounce |
| [`port`](sources/port.move) | One-call deposit and redeem for a docked ship |
| [`upkeep`](sources/upkeep.move) | Power |

Run the tests from this folder with `sui move test --build-env live --package-size 16`.
