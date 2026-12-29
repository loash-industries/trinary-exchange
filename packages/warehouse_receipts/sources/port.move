/// Player-side helpers: move cargo between the caller's own Creation (their
/// "hangar": a ship or structure docked at the hub) and a receipt vault, in one
/// Move call each.
///
/// The game installs no withdraw or deposit action on a Creation, so the first
/// call enables one per Inventory, owner-only: `wr_out_<id> = [Owner, Withdraw]`
/// and `wr_in_<id> = [Owner, Deposit]`.
module warehouse_receipts::port;

use core::{access, access_cap::{Self, AccessCap}, action, entity::Entity};
use inventory::{inventory, item::Item};
use multicoin::multicoin::{Balance, Collection};
use power::grid_load;
use std::string::String;
use sui::clock::Clock;
use variant::variant::{Variant, VariantKey};
use warehouse_receipts::{receipt, vault::VaultConfig};

// === Public Functions ===

/// Ship cargo to receipt: withdraw `quantity` of `asset_id` from the caller's
/// docked `ship` and lock it in the vault, spread over its Inventories in order
/// if the first has no room for all of it. `quantity` is in the item's base
/// units (1e-9 kg for mass); the one receipt for the total is in receipt units
/// (see `vault`).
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
    let decimals = item.decimals();
    let mut plan = receipt::plan_deposit(config, hub, &item, clock);
    if (plan.length() == 1) {
        let (hub_inventory_id, _) = plan.pop();
        receipt::lock_item(config, hub, hub_inventory_id, item, clock, ctx);
    } else {
        // Only a withdrawal divides a stack, so go back for each part.
        deposit(ship, ship_cap, ship_inventory_id, item, clock, ctx);
        let (hub_inventory_ids, parts) = plan.into_keys_values();
        hub_inventory_ids.zip_do!(parts, |hub_inventory_id, part| {
            let item = withdraw(ship, ship_cap, ship_inventory_id, key, part, clock, ctx);
            receipt::lock_item(config, hub, hub_inventory_id, item, clock, ctx);
        });
    };
    receipt::mint_receipt(config, collection, hub, key, quantity, decimals, ctx)
}

/// Receipt to ship cargo: burn `balance` and put its items in the caller's
/// docked `ship`, from as many of the vault's Inventories as it takes. `variant`
/// is the world record of the receipt's item variant (see
/// `receipt::redeem_receipt`, also for the smallest amounts the world moves).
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
    receipt::redeem_receipt_as_items(config, collection, hub, balance, variant, clock, ctx)
        .do!(|item| deposit(ship, ship_cap, ship_inventory_id, item, clock, ctx));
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
    let name = out_action(inventory_id);
    if (!ship.has_owner_action(name)) {
        let any = option::none();
        let act = action::new(vector[
            access_cap::owner_requirement(),
            inventory::withdraw_requirement(inventory_id, any, any, any, any),
        ]);
        let mut req = ship.enable_action(name, act, ctx);
        ship.verify_owner(&mut req, cap);
        ship.complete_request(req);
    };
    let mut req = ship.interact(name, ctx);
    ship.verify_owner(&mut req, cap);
    let item = inventory::withdraw(ship, &mut req, key, quantity, ctx);
    grid_load::assert_online(ship, &mut req, clock);
    access::verify_owner(ship, &mut req, cap);
    ship.complete_request(req);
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
    let name = in_action(inventory_id);
    if (!ship.has_owner_action(name)) {
        let any = option::none();
        let act = action::new(vector[
            access_cap::owner_requirement(),
            inventory::deposit_requirement(inventory_id, any, any, any, any),
        ]);
        let mut req = ship.enable_action(name, act, ctx);
        ship.verify_owner(&mut req, cap);
        ship.complete_request(req);
    };
    let mut req = ship.interact(name, ctx);
    ship.verify_owner(&mut req, cap);
    inventory::deposit(ship, &mut req, item);
    grid_load::assert_online(ship, &mut req, clock);
    access::verify_owner(ship, &mut req, cap);
    ship.complete_request(req);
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
