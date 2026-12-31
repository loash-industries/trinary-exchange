/// Player-side helpers: move cargo between the caller's own Creation (their
/// "hangar": a ship or structure docked at the hub) and a receipt vault, in one
/// Move call each.
///
/// The game installs no withdraw or deposit action on a Creation, so the first
/// call enables one per Inventory, owner-only: `wr_out_<id> = [Owner, Withdraw]`
/// and `wr_in_<id> = [Owner, Deposit]`.
///
/// `check_in_batch` and `check_out_batch` move many items in one call. The caller
/// routes every row: which of the ship's Inventories and which of the vault's.
/// Every batch call here takes its rows in the same order, whichever way the
/// cargo moves: `asset_ids`, `ship_inventory_ids`, `hub_inventory_ids`,
/// `quantities`. Each Inventory on either side is used under one world request.
/// `check_in` and `check_out`, from version 1, use the vault's primary
/// Inventory only.
/// `donate_batch` moves cargo in like `check_in_batch` but mints nothing.
module warehouse_receipts::port;

use core::{access, access_cap::{Self, AccessCap}, action, entity::Entity, request::Request};
use inventory::{inventory, item::Item};
use multicoin::multicoin::{Balance, Collection};
use power::grid_load;
use std::string::String;
use sui::clock::Clock;
use variant::variant::{Variant, VariantKey};
use warehouse_receipts::{batch, receipt, vault::{VaultConfig, VaultRegistry}};

// === Public Functions ===

/// Ship cargo to receipt: withdraw `quantity` of `asset_id` from the caller's
/// docked `ship` and lock it in the vault's primary Inventory. `quantity` is in
/// the item's base units (1e-9 kg for mass); the receipt is in receipt units
/// (see `vault`). `check_in_batch` uses the other Inventories.
public fun check_in(
    config: &VaultConfig,
    collection: &mut Collection,
    hub: &mut Entity,
    ship: &mut Entity,
    ship_cap: &AccessCap,
    ship_inventory_id: u64,
    asset_id: u64,
    quantity: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Balance {
    let key = config.asset_key(asset_id);
    let item = withdraw(ship, ship_cap, ship_inventory_id, key, quantity, clock, ctx);
    receipt::deposit_for_receipt(config, collection, hub, item, clock, ctx)
}

/// Receipt to ship cargo: burn `balance` and put its items in the caller's
/// docked `ship`, from the vault's primary Inventory. `variant` is the world
/// record of the receipt's item variant (see `receipt::redeem_receipt`, also for
/// the smallest amounts the world moves). `check_out_batch` uses the others.
public fun check_out(
    config: &VaultConfig,
    collection: &mut Collection,
    hub: &mut Entity,
    balance: Balance,
    variant: &Variant,
    ship: &mut Entity,
    ship_cap: &AccessCap,
    ship_inventory_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let item = receipt::redeem_receipt(config, collection, hub, balance, variant, clock, ctx);
    deposit(ship, ship_cap, ship_inventory_id, item, clock, ctx);
}

/// Ship cargo to receipts, one row per part: `quantities[i]` base units of
/// `asset_ids[i]` from the ship's Inventory `ship_inventory_ids[i]` into the
/// vault's Inventory `hub_inventory_ids[i]`. Returns one receipt per asset, for
/// all its rows, in the order the assets first appear (see
/// `receipt::deposit_items`). A transaction's `TransferObjects` cannot take the
/// vector: pass it to `multicoin::batch_transfer`, or take each receipt out with
/// `0x1::vector::pop_back` and drop the empty vector with `0x1::vector::destroy_empty`.
public fun check_in_batch(
    registry: &VaultRegistry,
    config: &VaultConfig,
    collection: &mut Collection,
    hub: &mut Entity,
    ship: &mut Entity,
    ship_cap: &AccessCap,
    asset_ids: vector<u64>,
    ship_inventory_ids: vector<u64>,
    hub_inventory_ids: vector<u64>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Balance> {
    batch::assert_rows(vector[
        asset_ids.length(),
        ship_inventory_ids.length(),
        hub_inventory_ids.length(),
        quantities.length(),
    ]);
    let items = withdraw_rows(config, ship, ship_cap, asset_ids, ship_inventory_ids, quantities, clock, ctx);
    receipt::deposit_items(registry, config, collection, hub, items, hub_inventory_ids, clock, ctx)
}

/// Ship cargo given to the vault for good, with no receipt, one row per part as
/// in `check_in_batch`. Makes a short vault whole (see `receipt::donate_items`).
public fun donate_batch(
    registry: &VaultRegistry,
    config: &VaultConfig,
    hub: &mut Entity,
    ship: &mut Entity,
    ship_cap: &AccessCap,
    asset_ids: vector<u64>,
    ship_inventory_ids: vector<u64>,
    hub_inventory_ids: vector<u64>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    batch::assert_rows(vector[
        asset_ids.length(),
        ship_inventory_ids.length(),
        hub_inventory_ids.length(),
        quantities.length(),
    ]);
    let items = withdraw_rows(config, ship, ship_cap, asset_ids, ship_inventory_ids, quantities, clock, ctx);
    receipt::donate_items(registry, config, hub, items, hub_inventory_ids, clock, ctx)
}

/// Receipts to ship cargo, one row per part: `quantities[i]` base units of
/// `asset_ids[i]` from the vault's Inventory `hub_inventory_ids[i]` into the
/// ship's Inventory `ship_inventory_ids[i]`. The rows come in the same order as
/// `check_in_batch`'s, ship before vault, though the cargo moves the other way.
/// The rows must take exactly what `receipts` claim, per asset (see
/// `receipt::redeem_items`). Needs no `Variant`.
public fun check_out_batch(
    registry: &VaultRegistry,
    config: &VaultConfig,
    collection: &mut Collection,
    hub: &mut Entity,
    receipts: vector<Balance>,
    ship: &mut Entity,
    ship_cap: &AccessCap,
    asset_ids: vector<u64>,
    ship_inventory_ids: vector<u64>,
    hub_inventory_ids: vector<u64>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    batch::assert_rows(vector[
        asset_ids.length(),
        ship_inventory_ids.length(),
        hub_inventory_ids.length(),
        quantities.length(),
    ]);
    let items = receipt::redeem_items(
        registry,
        config,
        collection,
        hub,
        receipts,
        asset_ids,
        hub_inventory_ids,
        quantities,
        clock,
        ctx,
    );
    let mut slots = batch::slots(items.length());
    batch::scatter(&mut slots, &vector::tabulate!(items.length(), |row| row), items);
    let (ids, rows) = batch::group(&ship_inventory_ids);
    ids.zip_do!(rows, |id, rows| {
        let items = batch::take(&mut slots, &rows);
        deposit_items(ship, ship_cap, id, items, clock, ctx);
    });
    batch::destroy_empty(slots);
}

/// Withdraw from the caller's own Creation as its owner.
public fun withdraw(
    ship: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    key: VariantKey,
    quantity: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Item {
    let mut req = start_withdrawal(ship, cap, inventory_id, ctx);
    let item = inventory::withdraw(ship, &mut req, key, quantity, ctx);
    finish(ship, cap, req, clock);
    item
}

/// Deposit into the caller's own Creation as its owner.
public fun deposit(
    ship: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_deposit(ship, cap, inventory_id, ctx);
    inventory::deposit(ship, &mut req, item);
    finish(ship, cap, req, clock);
}

// === View Functions ===

public fun out_action(inventory_id: u64): String {
    let mut name = b"wr_out_".to_string();
    name.append(inventory_id.to_string());
    name
}

public fun in_action(inventory_id: u64): String {
    let mut name = b"wr_in_".to_string();
    name.append(inventory_id.to_string());
    name
}

// === Private Functions ===

/// Withdraw `quantities[i]` of `asset_ids[i]` from the ship's Inventory
/// `inventory_ids[i]`, one world request per Inventory. Returns them in row order.
fun withdraw_rows(
    config: &VaultConfig,
    ship: &mut Entity,
    ship_cap: &AccessCap,
    asset_ids: vector<u64>,
    inventory_ids: vector<u64>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Item> {
    let keys = asset_ids.map_ref!(|asset_id| config.asset_key(*asset_id));
    let mut slots = batch::slots(keys.length());
    let (ids, rows) = batch::group(&inventory_ids);
    ids.zip_do!(rows, |id, rows| {
        let items = withdraw_items(
            ship,
            ship_cap,
            id,
            batch::pick(&keys, &rows),
            batch::pick(&quantities, &rows),
            clock,
            ctx,
        );
        batch::scatter(&mut slots, &rows, items);
    });
    batch::collect(slots)
}

/// `withdraw` for several items, under one world request. Returns them in order.
fun withdraw_items(
    ship: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    keys: vector<VariantKey>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Item> {
    let mut req = start_withdrawal(ship, cap, inventory_id, ctx);
    let items = inventory::withdraw_batch(ship, &mut req, keys, quantities, ctx);
    finish(ship, cap, req, clock);
    items
}

/// `deposit` for several items, under one world request.
fun deposit_items(
    ship: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    items: vector<Item>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_deposit(ship, cap, inventory_id, ctx);
    inventory::deposit_batch(ship, &mut req, items);
    finish(ship, cap, req, clock);
}

fun start_withdrawal(
    ship: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): Request {
    let any = option::none();
    let requirement = inventory::withdraw_requirement(inventory_id, any, any, any, any);
    start(ship, cap, out_action(inventory_id), requirement, ctx)
}

fun start_deposit(
    ship: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): Request {
    let any = option::none();
    let requirement = inventory::deposit_requirement(inventory_id, any, any, any, any);
    start(ship, cap, in_action(inventory_id), requirement, ctx)
}

/// Start action `name` as the ship's owner, enabling it first if the ship has none.
fun start(
    ship: &mut Entity,
    cap: &AccessCap,
    name: String,
    requirement: core::requirement::Requirement,
    ctx: &mut TxContext,
): Request {
    if (!ship.has_owner_action(name)) {
        let act = action::new(vector[access_cap::owner_requirement(), requirement]);
        let mut req = ship.enable_action(name, act, ctx);
        ship.verify_owner(&mut req, cap);
        ship.complete_request(req);
    };
    let mut req = ship.interact(name, ctx);
    ship.verify_owner(&mut req, cap);
    req
}

fun finish(ship: &mut Entity, cap: &AccessCap, mut req: Request, clock: &Clock) {
    grid_load::assert_online(ship, &mut req, clock);
    access::verify_owner(ship, &mut req, cap);
    ship.complete_request(req);
}
