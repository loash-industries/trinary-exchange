/// Vaults over several Inventories, closing deposits, and handing the entity's
/// owner cap back. World setup comes from `receipt_tests`.
#[test_only]
module warehouse_receipts::custody_tests;

use core::{
    access,
    access_cap::AccessCap,
    action,
    admin_service,
    docking,
    entity::{Self, Entity},
    test_helpers::{claim, take_acl, take_registry}
};
use inventory::{inventory as inv, item};
use multicoin::multicoin::{Self, Balance, Collection};
use power::{grid_fuel, grid_generator, grid_load, power_grid};
use std::string;
use sui::{clock, event, test_scenario as ts};
use variant::variant::VariantKey;
use warehouse_receipts::{
    batch,
    custody,
    port,
    receipt,
    receipt_tests::{
        admin_action,
        build_creation,
        check_in,
        check_in_asset,
        create_vault,
        ensure_admin_sponsors,
        lens_key,
        list_stranger_for_power,
        next_tx_game_sponsored,
        ore_key,
        redeem_into_ship,
        stock_ship,
        stock_ship_ore,
        take_variant,
        world
    },
    upkeep,
    vault::{Self, OperatorCap, VaultConfig, VaultRegistry}
};

const ADMIN: address = @0xA;
const OPERATOR: address = @0xB;
const PLAYER: address = @0xC;
const STRANGER: address = @0xD;

const INV: u64 = 0x51;
const INV2: u64 = 0x52;
const DRAW: u64 = 1_000_000_000;
const CAPACITY: u64 = 1_000_000;
const ORE_ASSET: u64 = (3 << 32) | 77;
const LENS_ASSET: u64 = (7 << 32) | 55;
/// Base units per receipt unit of ORE, a mass item with 9 decimals.
const ORE_UNIT: u64 = 100_000;
const KG: u64 = 1_000_000_000;
const CHARACTER: u64 = 0x1C;
const GRAM: u64 = 1_000_000;

// === Helpers ===

/// The game installs a second Inventory on the hub, as its server may at any time.
fun install_inv2(scenario: &mut ts::Scenario, hub_id: ID) {
    install_inv2_drawing(scenario, hub_id, DRAW, power_grid::firm(), true);
}

fun install_inv2_drawing(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    draw: u64,
    draw_kind: power_grid::DrawKind,
    online: bool,
) {
    ts::next_tx(scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = inv::install(
        &mut hub,
        INV2,
        1,
        option::none(),
        CAPACITY,
        draw,
        draw_kind,
        0,
        0,
        online,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    hub.complete_request(req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(hub);
}

fun uninstall_inv2(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = inv::uninstall(&mut hub, INV2, &clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    hub.complete_request(req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(hub);
}

fun assert_deposits_open_event(hub_id: ID, open: bool) {
    let events = event::events_by_type<custody::DepositsOpenChangedEvent>();
    assert!(events.length() == 1);
    let (entity_id, now_open) = custody::deposits_open_fields(&events[0]);
    assert!(entity_id == hub_id && now_open == open);
}

fun assert_inventory_enabled_event(hub_id: ID, inventory_id: u64) {
    let events = event::events_by_type<receipt::InventoryEnabledEvent>();
    assert!(events.length() == 1);
    let (entity_id, _, enabled_id) = receipt::enabled_fields(&events[0]);
    assert!(entity_id == hub_id && enabled_id == inventory_id);
}

/// OPERATOR, holding the hub's cap, bridges 40 LENS from the game into `inventory_id`.
fun stock_hub(scenario: &mut ts::Scenario, hub_id: ID, inventory_id: u64) {
    ensure_admin_sponsors(scenario);
    ts::next_tx(scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let acl = take_acl(scenario);
    let any = option::none<u64>();
    admin_action(
        &mut hub,
        &acl,
        b"stock_hub",
        vector[inv::bridge_in_requirement(inventory_id, any, any, any, any)],
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(hub);

    next_tx_game_sponsored(scenario, OPERATOR);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let lens = take_variant(scenario, lens_key());
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = hub.interact(string::utf8(b"stock_hub"), scenario.ctx());
    inv::game_item_to_chain_inventory(&mut hub, &mut req, &lens, 40);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    grid_load::assert_online(&mut hub, &mut req, &clock);
    access::verify_owner(&hub, &mut req, &cap);
    hub.complete_request(req);
    clock.destroy_for_testing();
    ts::return_immutable(lens);
    ts::return_shared(acl);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(hub);
}

/// STRANGER enables INV2: it needs no permission.
fun add_inv2(scenario: &mut ts::Scenario, hub_id: ID) {
    add_inventory_at(scenario, hub_id, INV2);
}

/// STRANGER calls `add_inventory` for Inventory `inventory_id`.
fun add_inventory_at(scenario: &mut ts::Scenario, hub_id: ID, inventory_id: u64) {
    ts::next_tx(scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let registry = ts::take_shared<VaultRegistry>(scenario);
    custody::add_inventory(&registry, &mut config, &mut hub, ticket, inventory_id, scenario.ctx());
    ts::return_shared(registry);
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// Move vault stock between the hub's Inventories, to set up how it is spread.
fun shift_stock(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    from: u64,
    to: u64,
    key: VariantKey,
    quantity: u64,
) {
    ts::next_tx(scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let item = receipt::free_item(&config, &mut hub, from, key, quantity, &clock, scenario.ctx());
    receipt::lock_item(&config, &mut hub, to, item, &clock, scenario.ctx());
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// PLAYER redeems `amount` units of their latest receipt into their ship.
fun check_out(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, amount: u64) {
    ts::next_tx(scenario, PLAYER);
    let mut balance = ts::take_from_sender<Balance>(scenario);
    let part = balance.split(amount, scenario.ctx());
    if (balance.value() == 0) balance.destroy_zero()
    else transfer::public_transfer(balance, PLAYER);
    redeem_into_ship(scenario, hub_id, ship_id, part);
}

fun set_deposits(scenario: &mut ts::Scenario, hub_id: ID, open: bool) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let ctx = scenario.ctx();
    if (open) custody::open_deposits(&registry, &mut config, &operator, &mut hub, ticket, ctx)
    else custody::close_deposits(&registry, &mut config, &operator, &mut hub, ticket, ctx);
    ts::return_shared(registry);
    ts::return_to_sender(scenario, operator);
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// OPERATOR takes the hub's cap back to their wallet.
fun reclaim(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let registry = ts::take_shared<VaultRegistry>(scenario);
    custody::reclaim(&registry, &mut config, operator, &mut hub, ticket, OPERATOR, scenario.ctx());
    ts::return_shared(registry);
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// The holder of an `OperatorCap`, `sender`, renounces reclaiming the hub's vault.
fun renounce(scenario: &mut ts::Scenario, sender: address) {
    ts::next_tx(scenario, sender);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    custody::renounce_reclaim(&registry, &mut config, &operator);
    assert!(config.reclaim_renounced());
    ts::return_shared(registry);
    ts::return_to_sender(scenario, operator);
    ts::return_shared(config);
}

/// OPERATOR, holding the hub's cap again, resumes the vault.
fun resume(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let operator = custody::resume_vault_with_held_cap(
        &registry,
        &mut config,
        &mut hub,
        cap,
        INV,
        scenario.ctx(),
    );
    ts::return_shared(registry);
    transfer::public_transfer(operator, OPERATOR);
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// OPERATOR lends the reclaimed hub to PLAYER, who moves `quantity` of ORE from it
/// to the ship and removes the action that took.
fun take_ore_from_hub(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, quantity: u64) {
    ts::next_tx(scenario, OPERATOR);
    ts::take_from_sender<AccessCap>(scenario).transfer_access(PLAYER);
    ts::next_tx(scenario, PLAYER);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let hub_cap_id = hub.access_cap_id().destroy_some();
    let ship_cap_id = ship.access_cap_id().destroy_some();
    let hub_cap = ts::take_from_sender_by_id<AccessCap>(scenario, hub_cap_id);
    let ship_cap = ts::take_from_sender_by_id<AccessCap>(scenario, ship_cap_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let item = port::withdraw(
        &mut hub,
        &hub_cap,
        INV,
        ore_key(),
        quantity,
        &clock,
        scenario.ctx(),
    );
    port::deposit(&mut ship, &ship_cap, INV, item, &clock, scenario.ctx());
    let mut req = hub.disable_action(port::out_action(INV), scenario.ctx());
    hub.verify_owner(&mut req, &hub_cap);
    hub.complete_request(req);
    clock.destroy_for_testing();
    hub_cap.transfer_access(OPERATOR);
    ts::return_to_sender(scenario, ship_cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
}

/// PLAYER burns their whole receipt without redeeming it.
fun burn_receipt(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, PLAYER);
    let mut collection = ts::take_shared<Collection>(scenario);
    let balance = ts::take_from_sender<Balance>(scenario);
    multicoin::burn(&mut collection, balance, scenario.ctx());
    ts::return_shared(collection);
}

/// Base units per receipt unit of a test asset.
fun unit_of(asset_id: u64): u64 { if (asset_id == ORE_ASSET) ORE_UNIT else 1 }

/// PLAYER checks in one row per part from their ship's INV: `quantities[i]` of
/// `asset_ids[i]` into the hub's Inventory `hub_ids[i]`, and keeps the receipts.
fun check_in_rows(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    asset_ids: vector<u64>,
    hub_ids: vector<u64>,
    quantities: vector<u64>,
) {
    let ship_ids = asset_ids.map_ref!(|_| INV);
    check_in_routed(scenario, hub_id, ship_id, asset_ids, ship_ids, hub_ids, quantities);
}

/// `check_in_rows` from the ship's Inventories `ship_ids`.
fun check_in_routed(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    asset_ids: vector<u64>,
    ship_ids: vector<u64>,
    hub_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ts::next_tx(scenario, PLAYER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, ship.access_cap_id().destroy_some());
    let clock = clock::create_for_testing(scenario.ctx());
    let receipts = port::check_in_batch(
        &registry,
        &config,
        &mut collection,
        &mut hub,
        &mut ship,
        &cap,
        asset_ids,
        ship_ids,
        hub_ids,
        quantities,
        &clock,
        scenario.ctx(),
    );
    receipts.do!(|receipt| transfer::public_transfer(receipt, PLAYER));
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// PLAYER's receipt of `asset_id`, taken out of their wallet.
fun take_receipt(scenario: &ts::Scenario, asset_id: u64): Balance {
    let mut found = option::none();
    ts::ids_for_sender<Balance>(scenario).do!(|id| {
        let receipt = ts::take_from_sender_by_id<Balance>(scenario, id);
        if (found.is_none() && receipt.asset_id() == asset_id) found.fill(receipt)
        else ts::return_to_sender(scenario, receipt);
    });
    found.destroy_some()
}

/// PLAYER checks out one row per part into their ship's INV: `quantities[i]`
/// base units of `asset_ids[i]` from the hub's Inventory `hub_ids[i]`, paying
/// with exactly that much of their receipts.
fun check_out_rows(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    asset_ids: vector<u64>,
    hub_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ts::next_tx(scenario, PLAYER);
    let (assets, rows) = batch::group(&asset_ids);
    let mut held = ts::ids_for_sender<Balance>(scenario).map!(
        |id| ts::take_from_sender_by_id<Balance>(scenario, id),
    );
    let mut receipts = vector[];
    assets.zip_do!(rows, |asset_id, rows| {
        let mut total = 0;
        rows.do!(|row| total = total + quantities[row]);
        let mut i = 0;
        while (held[i].asset_id() != asset_id) i = i + 1;
        receipts.push_back((&mut held[i]).split(total / unit_of(asset_id), scenario.ctx()));
    });
    held.do!(|receipt| ts::return_to_sender(scenario, receipt));
    let ship_ids = asset_ids.map_ref!(|_| INV);
    check_out_with(scenario, hub_id, ship_id, receipts, asset_ids, ship_ids, hub_ids, quantities);
}

/// PLAYER pays `receipts` for the rows, into the ship's Inventories `ship_ids`.
fun check_out_with(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    receipts: vector<Balance>,
    asset_ids: vector<u64>,
    ship_ids: vector<u64>,
    hub_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ts::next_tx(scenario, PLAYER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, ship.access_cap_id().destroy_some());
    let clock = clock::create_for_testing(scenario.ctx());
    port::check_out_batch(
        &registry,
        &config,
        &mut collection,
        &mut hub,
        receipts,
        &mut ship,
        &cap,
        asset_ids,
        ship_ids,
        hub_ids,
        quantities,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// STRANGER moves stock between two of the vault's Inventories.
fun move_stock(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    from: u64,
    to: u64,
    asset_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    custody::move_stock(
        &registry,
        &config,
        &mut hub,
        from,
        to,
        asset_ids,
        quantities,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// The ship gets a second Inventory, INV2, and PLAYER moves `quantity` LENS into it.
fun ship_inv2_with_lens(scenario: &mut ts::Scenario, ship_id: ID, quantity: u64) {
    install_inv2(scenario, ship_id);
    ts::next_tx(scenario, PLAYER);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let item = port::withdraw(&mut ship, &cap, INV, lens_key(), quantity, &clock, scenario.ctx());
    port::deposit(&mut ship, &cap, INV2, item, &clock, scenario.ctx());
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
}

fun assert_ship_inv(
    scenario: &mut ts::Scenario,
    ship_id: ID,
    inventory_id: u64,
    key: VariantKey,
    quantity: u64,
) {
    ts::next_tx(scenario, PLAYER);
    let ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    assert!(inv::balance_of(&ship, inventory_id, key) == quantity);
    ts::return_shared(ship);
}

/// The item decimals the vault has recorded for `asset_id`, if any.
fun recorded(scenario: &mut ts::Scenario, asset_id: u64): Option<u8> {
    ts::next_tx(scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let collection = ts::take_shared<Collection>(scenario);
    let decimals = if (config.has_recorded_decimals(&collection, asset_id)) {
        option::some(config.recorded_decimals(&collection, asset_id))
    } else option::none();
    ts::return_shared(collection);
    ts::return_shared(config);
    decimals
}

/// PLAYER deposits `quantity` of ORE as version 1 did: locked, and a receipt
/// minted with no decimals recorded.
fun deposit_ore_as_version_1(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, quantity: u64) {
    ts::next_tx(scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let item = port::withdraw(&mut ship, &cap, INV, ore_key(), quantity, &clock, scenario.ctx());
    let decimals = item.decimals();
    receipt::lock_item(&config, &mut hub, INV, item, &clock, scenario.ctx());
    let ctx = scenario.ctx();
    let receipt = vault::mint(&config, &mut collection, ore_key(), quantity, decimals, ctx);
    transfer::public_transfer(receipt, PLAYER);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

/// STRANGER records ORE's decimals from the world's record.
fun record_ore_decimals(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let ore = take_variant(scenario, ore_key());
    receipt::record_decimals(&registry, &config, &mut collection, &ore);
    ts::return_immutable(ore);
    ts::return_shared(collection);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// STRANGER switches on Inventory `inventory_id`, which backs the vault.
fun enabled_on(scenario: &mut ts::Scenario, hub_id: ID, inventory_id: u64) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::enabled_inventory_on(
        &registry,
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_desired_state"),
        inventory_id,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// STRANGER opens the vault to docking.
fun open_docking(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    custody::open_docking(&registry, &mut config, &mut hub, ticket, scenario.ctx());
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// OPERATOR parks the hub cap in their wallet on a new Character, as the game
/// does. STRANGER owns the Character, so each wallet holds one cap.
fun park_hub_cap_on_character(scenario: &mut ts::Scenario): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut character = claim(&mut registry, &acl, CHARACTER, scenario.ctx());
    let character_id = character.id();
    let mut req = character.mint_access(STRANGER, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    entity::share(character);
    ts::return_shared(acl);
    ts::return_shared(registry);

    ts::next_tx(scenario, OPERATOR);
    let hub_cap = ts::take_from_sender<AccessCap>(scenario);
    hub_cap.transfer_access(character_id.to_address());
    character_id
}

/// STRANGER borrows the hub cap from the Character and resumes the vault with it.
fun resume_from_character(scenario: &mut ts::Scenario, hub_id: ID, character_id: ID) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut character = ts::take_shared_by_id<Entity>(scenario, character_id);
    let character_cap = ts::take_from_sender<AccessCap>(scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&character_id);
    let (hub_cap, borrowed) = character.borrow_access(&character_cap, ticket);
    let operator = custody::resume_vault(
        &registry,
        &mut config,
        &mut hub,
        hub_cap,
        borrowed,
        INV,
        scenario.ctx(),
    );
    transfer::public_transfer(operator, STRANGER);
    ts::return_to_sender(scenario, character_cap);
    ts::return_shared(character);
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// The vault's version record and whether it can be reclaimed.
fun assert_created_by(scenario: &mut ts::Scenario, version: u64, renounced: bool) {
    ts::next_tx(scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(scenario);
    assert!(config.created_by() == version);
    assert!(config.reclaim_renounced() == renounced);
    ts::return_shared(config);
}

fun assert_min_version(scenario: &mut ts::Scenario, min_version: u64) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    assert!(registry.min_version() == min_version);
    ts::return_shared(registry);
}

/// Anyone retires every version older than this one.
fun retire_older_versions(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, STRANGER);
    let mut registry = ts::take_shared<VaultRegistry>(scenario);
    registry.retire_older_versions();
    ts::return_shared(registry);
}

/// Retire this version of the package, as an upgrade after it would.
fun retire_this_version(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, ADMIN);
    let mut registry = ts::take_shared<VaultRegistry>(scenario);
    vault::set_min_version_for_testing(&mut registry, vault::version() + 1);
    ts::return_shared(registry);
}

fun as_version_1(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    custody::as_version_1_for_testing(&mut config, &mut hub, ticket, scenario.ctx());
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// PLAYER docks a new ship at the hub through the game's "dock" action.
fun dock_new_ship(scenario: &mut ts::Scenario, hub_id: ID) {
    let ship_id = build_creation(scenario, 9, STRANGER);
    ts::next_tx(scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let acl = take_acl(scenario);
    let requirements = vector[docking::dock_requirement()];
    admin_action(&mut hub, &acl, b"dock", requirements, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(hub);

    ensure_admin_sponsors(scenario);
    next_tx_game_sponsored(scenario, PLAYER);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let acl = take_acl(scenario);
    let mut req = hub.interact(string::utf8(b"dock"), scenario.ctx());
    docking::dock(&mut hub, &mut ship, &mut req);
    access::resolve(&hub, &mut req);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    hub.complete_request(req);
    assert!(hub.docked_entities().contains(&ship_id));
    ts::return_shared(acl);
    ts::return_shared(ship);
    ts::return_shared(hub);
}

/// Hub stock of LENS in both Inventories, and the vault is solvent.
fun assert_lens(scenario: &mut ts::Scenario, hub_id: ID, inv1: u64, inv2: u64) {
    ts::next_tx(scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let collection = ts::take_shared<Collection>(scenario);
    let hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let lens = take_variant(scenario, lens_key());
    assert!(inv::balance_of(&hub, INV, lens_key()) == inv1);
    assert!(inv::balance_of(&hub, INV2, lens_key()) == inv2);
    assert!(receipt::is_solvent(&config, &collection, &hub, &lens));
    ts::return_immutable(lens);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

fun assert_ship(scenario: &mut ts::Scenario, ship_id: ID, key: VariantKey, quantity: u64) {
    ts::next_tx(scenario, PLAYER);
    let ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    assert!(inv::balance_of(&ship, INV, key) == quantity);
    ts::return_shared(ship);
}

fun assert_ore(scenario: &mut ts::Scenario, hub_id: ID, inv1: u64, inv2: u64) {
    ts::next_tx(scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    assert!(inv::balance_of(&hub, INV, ore_key()) == inv1);
    assert!(inv::balance_of(&hub, INV2, ore_key()) == inv2);
    ts::return_shared(hub);
}

/// Switch one of the hub's Inventories off, as a power crew could.
fun switch_off(scenario: &mut ts::Scenario, hub_id: ID, inventory_id: u64) {
    set_desired(scenario, hub_id, inventory_id, false);
}

/// Ask for one of the hub's Inventories to be on or off with no check on the
/// grid, as a power crew could, or version 1's `inventory_on` for the primary.
fun set_desired(scenario: &mut ts::Scenario, hub_id: ID, inventory_id: u64, online: bool) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let clock = clock::create_for_testing(scenario.ctx());
    let (cap, borrowed) = config.lend_cap(ticket);
    let mut req = hub.interact(string::utf8(b"set_desired_state"), scenario.ctx());
    grid_load::set_desired_state(&mut hub, &mut req, inventory_id, online, &clock);
    access::verify_owner(&hub, &mut req, &cap);
    hub.complete_request(req);
    config.take_back_cap(cap, borrowed);
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// A vault over INV and INV2 where INV has room for `room` more nano-m³: the
/// rest is LENS, at 2 each. The ship has 100 LENS and 2 kg of ORE left.
fun nearly_full_vault(scenario: &mut ts::Scenario, room: u64): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    install_inv2(scenario, hub_id);
    create_vault(scenario, hub_id);
    fill_inv(scenario, hub_id, ship_id, room);
    (hub_id, ship_id)
}

fun fill_inv(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, room: u64) {
    let filler = (CAPACITY - room) / 2;
    stock_ship(scenario, ship_id, filler - 100);
    check_in(scenario, hub_id, ship_id, filler);
    burn_receipt(scenario);
    stock_ship(scenario, ship_id, 100);
    stock_ship_ore(scenario, ship_id, 2 * KG);
}

/// A vault with ORE in INV and INV2, all of it on PLAYER's one receipt.
fun ore_in_both(scenario: &mut ts::Scenario, inv1: u64, inv2: u64): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    install_inv2(scenario, hub_id);
    create_vault(scenario, hub_id);
    stock_ship_ore(scenario, ship_id, 3 * KG);
    check_in_asset(scenario, hub_id, ship_id, ORE_ASSET, inv1 + inv2);
    shift_stock(scenario, hub_id, INV, INV2, ore_key(), inv2);
    (hub_id, ship_id)
}

/// PLAYER turns `quantity` LENS into a receipt through `receipt`, as one `Item`.
fun deposit_one_item(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, quantity: u64) {
    deposit_one_item_of(scenario, hub_id, ship_id, lens_key(), quantity);
}

/// PLAYER turns `quantity` of `key` into a receipt through `receipt`, as one `Item`.
fun deposit_one_item_of(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    key: VariantKey,
    quantity: u64,
) {
    ts::next_tx(scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let item = port::withdraw(
        &mut ship,
        &cap,
        INV,
        key,
        quantity,
        &clock,
        scenario.ctx(),
    );
    let balance = receipt::deposit_for_receipt(
        &config,
        &mut collection,
        &mut hub,
        item,
        &clock,
        scenario.ctx(),
    );
    transfer::public_transfer(balance, PLAYER);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

/// PLAYER redeems `amount` LENS of their receipt through `receipt`, as one `Item`.
fun redeem_one_item(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, amount: u64) {
    ts::next_tx(scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut balance = ts::take_from_sender<Balance>(scenario);
    let lens = take_variant(scenario, lens_key());
    let clock = clock::create_for_testing(scenario.ctx());
    let part = balance.split(amount, scenario.ctx());
    let item = receipt::redeem_receipt(
        &config,
        &mut collection,
        &mut hub,
        part,
        &lens,
        &clock,
        scenario.ctx(),
    );
    assert!(item.quantity() == amount);
    port::deposit(&mut ship, &cap, INV, item, &clock, scenario.ctx());
    clock.destroy_for_testing();
    ts::return_immutable(lens);
    ts::return_to_sender(scenario, balance);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

// === Several Inventories ===

/// A vault covers every Inventory installed when it is created, and a receipt
/// redeems from one or several of them, wherever its items went.
#[test]
fun receipts_redeem_from_every_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 36);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 30);
    // 36 receipts, 6 of them in INV: solvent only if both are counted.
    assert_lens(&mut scenario, hub_id, 6, 30);

    check_out_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[10]);
    assert_lens(&mut scenario, hub_id, 6, 20);
    // One receipt, one event, items from both.
    check_out_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, LENS_ASSET],
        vector[INV, INV2],
        vector[6, 16],
    );
    let redeemed = event::events_by_type<receipt::ReceiptRedeemedEvent>();
    assert!(redeemed.length() == 1);
    let (_, _, _, quantity, amount, _, _) = receipt::redeemed_fields(&redeemed[0]);
    assert!(quantity == 22 && amount == 22);
    assert_lens(&mut scenario, hub_id, 0, 4);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[4]);
    assert_lens(&mut scenario, hub_id, 0, 0);
    assert_ship(&mut scenario, ship_id, lens_key(), 100);
    scenario.end();
}

/// Items in any Inventory would be stranded, not only in the primary one.
#[test, expected_failure(abort_code = receipt::EInventoryNotEmpty)]
fun create_vault_refuses_a_stocked_second_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    stock_hub(&mut scenario, hub_id, INV2);
    create_vault(&mut scenario, hub_id);
    abort
}

/// An Inventory installed on a working vault takes deposits once anyone adds it.
#[test]
fun anyone_can_add_a_later_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 20);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 20);
    assert_lens(&mut scenario, hub_id, 10, 20);

    // It can be powered like the primary one.
    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let registry = ts::take_shared<VaultRegistry>(&scenario);
    upkeep::enabled_inventory_on(
        &registry,
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_desired_state"),
        INV2,
        &clock,
        scenario.ctx(),
    );
    ts::return_shared(registry);
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
    scenario.end();
}

#[test, expected_failure(abort_code = receipt::EDepositsNotEnabled)]
fun a_later_inventory_takes_no_deposits_before_it_is_added() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 20);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 20);
    abort
}

#[test, expected_failure(abort_code = custody::EAlreadyEnabled)]
fun add_inventory_twice_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    abort
}

// === Routing ===

/// Every row goes where it says, and each asset gets one receipt for all its
/// rows, in the order the assets first appear.
#[test]
fun check_in_batch_puts_each_row_where_it_says() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, ORE_ASSET, LENS_ASSET],
        vector[INV, INV2, INV2],
        vector[10, KG, 20],
    );
    let minted = event::events_by_type<receipt::ReceiptMintedEvent>();
    assert!(minted.length() == 2);
    let (lens_id, lens_asset, _, lens_quantity, _, _, _) = receipt::minted_fields(&minted[0]);
    let (ore_id, ore_asset, _, ore_quantity, ore_amount, _, _) = receipt::minted_fields(&minted[1]);
    assert!(lens_asset == LENS_ASSET && lens_quantity == 30);
    assert!(ore_asset == ORE_ASSET && ore_quantity == KG && ore_amount == KG / ORE_UNIT);
    assert_lens(&mut scenario, hub_id, 10, 20);
    assert_ore(&mut scenario, hub_id, 0, KG);
    assert_ship(&mut scenario, ship_id, lens_key(), 70);
    ts::next_tx(&mut scenario, PLAYER);
    let lens = ts::take_from_sender_by_id<Balance>(&scenario, lens_id);
    let ore = ts::take_from_sender_by_id<Balance>(&scenario, ore_id);
    assert!(lens.value() == 30 && ore.value() == KG / ORE_UNIT);
    ts::return_to_sender(&scenario, lens);
    ts::return_to_sender(&scenario, ore);
    scenario.end();
}

/// Rows can come from several of the ship's Inventories and go to several of its
/// Inventories on the way out.
#[test]
fun batches_route_the_ship_side_too() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    ship_inv2_with_lens(&mut scenario, ship_id, 40);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in_routed(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, LENS_ASSET],
        vector[INV, INV2],
        vector[INV2, INV2],
        vector[10, 30],
    );
    assert_lens(&mut scenario, hub_id, 0, 40);
    assert_ship_inv(&mut scenario, ship_id, INV, lens_key(), 50);
    assert_ship_inv(&mut scenario, ship_id, INV2, lens_key(), 10);

    ts::next_tx(&mut scenario, PLAYER);
    let receipt = take_receipt(&scenario, LENS_ASSET);
    check_out_with(
        &mut scenario,
        hub_id,
        ship_id,
        vector[receipt],
        vector[LENS_ASSET, LENS_ASSET],
        vector[INV, INV2],
        vector[INV2, INV2],
        vector[15, 25],
    );
    assert_lens(&mut scenario, hub_id, 0, 0);
    assert_ship_inv(&mut scenario, ship_id, INV, lens_key(), 65);
    assert_ship_inv(&mut scenario, ship_id, INV2, lens_key(), 35);
    scenario.end();
}

/// Several items in one check-out, with no `Variant`: one event per receipt.
#[test]
fun check_out_batch_redeems_several_items() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, ORE_ASSET, ORE_ASSET],
        vector[INV, INV, INV2],
        vector[10, KG, KG / 2],
    );
    check_out_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[ORE_ASSET, LENS_ASSET, ORE_ASSET],
        vector[INV2, INV, INV],
        vector[KG / 2, 10, KG / 4],
    );
    assert!(event::events_by_type<receipt::ReceiptRedeemedEvent>().length() == 2);
    assert_lens(&mut scenario, hub_id, 0, 0);
    assert_ore(&mut scenario, hub_id, 3 * KG / 4, 0);
    assert_ship(&mut scenario, ship_id, lens_key(), 100);
    assert_ship(&mut scenario, ship_id, ore_key(), KG / 2 + 3 * KG / 4);
    scenario.end();
}

/// The same Inventory in several rows is still one request, and fine.
#[test]
fun rows_may_repeat_an_inventory_and_an_item() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, LENS_ASSET, LENS_ASSET],
        vector[INV, INV, INV],
        vector[3, 4, 5],
    );
    assert!(event::events_by_type<receipt::ReceiptMintedEvent>().length() == 1);
    check_out_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, LENS_ASSET],
        vector[INV, INV],
        vector[6, 6],
    );
    assert_ship(&mut scenario, ship_id, lens_key(), 100);
    scenario.end();
}

#[test, expected_failure(abort_code = batch::ELengthMismatch)]
fun rows_need_every_column() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV, INV], vector[3]);
    abort
}

#[test, expected_failure(abort_code = batch::EEmptyBatch)]
fun a_batch_needs_a_row() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[], vector[], vector[]);
    abort
}

#[test, expected_failure(abort_code = batch::ELengthMismatch)]
fun check_out_rows_need_every_column() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    ts::next_tx(&mut scenario, PLAYER);
    let receipt = take_receipt(&scenario, LENS_ASSET);
    check_out_with(
        &mut scenario,
        hub_id,
        ship_id,
        vector[receipt],
        vector[LENS_ASSET],
        vector[INV, INV],
        vector[INV],
        vector[10],
    );
    abort
}

/// The rows must take what the receipts claim: not less...
#[test, expected_failure(abort_code = receipt::EWrongTotal)]
fun check_out_must_take_all_the_receipts_claim() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    ts::next_tx(&mut scenario, PLAYER);
    let receipt = take_receipt(&scenario, LENS_ASSET);
    check_out_with(
        &mut scenario,
        hub_id,
        ship_id,
        vector[receipt],
        vector[LENS_ASSET],
        vector[INV],
        vector[INV],
        vector[9],
    );
    abort
}

/// ...nor more...
#[test, expected_failure(abort_code = receipt::EWrongTotal)]
fun check_out_cannot_take_more_than_the_receipts_claim() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    check_in(&mut scenario, hub_id, ship_id, 10);
    ts::next_tx(&mut scenario, PLAYER);
    let receipt = take_receipt(&scenario, LENS_ASSET);
    check_out_with(
        &mut scenario,
        hub_id,
        ship_id,
        vector[receipt],
        vector[LENS_ASSET, LENS_ASSET],
        vector[INV, INV],
        vector[INV, INV],
        vector[10, 1],
    );
    abort
}

/// ...nor an item no receipt is for.
#[test, expected_failure(abort_code = receipt::EWrongTotal)]
fun check_out_cannot_take_an_item_it_has_no_receipt_for() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG);
    ts::next_tx(&mut scenario, PLAYER);
    let receipt = take_receipt(&scenario, LENS_ASSET);
    check_out_with(
        &mut scenario,
        hub_id,
        ship_id,
        vector[receipt],
        vector[LENS_ASSET, ORE_ASSET],
        vector[INV, INV],
        vector[INV, INV],
        vector[10, KG],
    );
    abort
}

#[test, expected_failure(abort_code = receipt::EWrongTotal)]
fun check_out_needs_a_receipt() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    check_out_with(
        &mut scenario,
        hub_id,
        ship_id,
        vector[],
        vector[LENS_ASSET],
        vector[INV],
        vector[INV],
        vector[10],
    );
    abort
}

/// An Inventory the vault has not enabled takes no deposit...
#[test, expected_failure(abort_code = receipt::EDepositsNotEnabled)]
fun check_in_batch_refuses_an_inventory_not_added() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[5]);
    abort
}

/// ...and pays no receipt.
#[test, expected_failure(abort_code = receipt::ERedeemNotEnabled)]
fun check_out_batch_refuses_an_inventory_not_added() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    install_inv2(&mut scenario, hub_id);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[5]);
    abort
}

/// The world enforces room...
#[test, expected_failure(abort_code = inv::EOverCapacity)]
fun check_in_batch_aborts_in_the_world_when_full() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = nearly_full_vault(&mut scenario, 10);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[6]);
    abort
}

/// ...power...
#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun check_in_batch_aborts_in_the_world_when_offline() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    switch_off(&mut scenario, hub_id, INV2);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[5]);
    abort
}

/// ...stock...
#[test, expected_failure(abort_code = item::EInsufficientQuantity)]
fun check_out_batch_aborts_in_the_world_without_the_stock() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 4);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[5]);
    abort
}

/// ...and its 0.01 kg minimum, for what moves and for what stays.
#[test, expected_failure(abort_code = item::EBelowMinimum)]
fun check_in_batch_moves_no_part_under_0_01_kg() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[5 * GRAM]);
    abort
}

#[test, expected_failure(abort_code = item::ERemainderBelowMinimum)]
fun check_out_batch_leaves_no_stack_under_0_01_kg() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, 15 * GRAM, 15 * GRAM);
    check_out_rows(
        &mut scenario,
        hub_id,
        ship_id,
        vector[ORE_ASSET, ORE_ASSET],
        vector[INV, INV2],
        vector[10 * GRAM, 10 * GRAM],
    );
    abort
}

/// Another vault's entity has actions of the same names: the batch refuses it.
#[test, expected_failure(abort_code = receipt::EWrongEntity)]
fun check_in_batch_refuses_another_entity() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, STRANGER);
    check_in_rows(&mut scenario, other_id, ship_id, vector[LENS_ASSET], vector[INV], vector[5]);
    abort
}

/// So does a single deposit into the primary Inventory.
#[test, expected_failure(abort_code = receipt::EWrongEntity)]
fun check_in_refuses_another_entity() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, STRANGER);
    check_in(&mut scenario, other_id, ship_id, 5);
    abort
}

// === Version 1 calls: the primary Inventory only ===

/// `check_in` fills the primary Inventory and goes nowhere else, and says so
/// when the vault has room in another.
#[test, expected_failure(abort_code = receipt::EPrimaryFull)]
fun check_in_uses_the_primary_inventory_only() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = nearly_full_vault(&mut scenario, 10);
    check_in(&mut scenario, hub_id, ship_id, 6);
    abort
}

#[test, expected_failure(abort_code = receipt::EPrimaryFull)]
fun deposit_for_receipt_uses_the_primary_inventory_only() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = nearly_full_vault(&mut scenario, 10);
    deposit_one_item(&mut scenario, hub_id, ship_id, 6);
    abort
}

/// `check_out` pays from the primary Inventory only, and says so when the
/// others hold the rest...
#[test, expected_failure(abort_code = receipt::EStockElsewhere)]
fun check_out_uses_the_primary_inventory_only() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 6);
    check_out(&mut scenario, hub_id, ship_id, 5);
    abort
}

#[test, expected_failure(abort_code = receipt::EStockElsewhere)]
fun redeem_receipt_uses_the_primary_inventory_only() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 6);
    redeem_one_item(&mut scenario, hub_id, ship_id, 5);
    abort
}

/// ...which is all it needs while the stock is there.
#[test]
fun version_1_calls_work_on_the_primary_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    deposit_one_item(&mut scenario, hub_id, ship_id, 5);
    check_out(&mut scenario, hub_id, ship_id, 5);
    redeem_one_item(&mut scenario, hub_id, ship_id, 4);
    assert_lens(&mut scenario, hub_id, 6, 0);
    scenario.end();
}

/// Without power, the world's own error says what is wrong.
#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun check_in_without_power_aborts_in_the_world() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    switch_off(&mut scenario, hub_id, INV);
    check_in(&mut scenario, hub_id, ship_id, 10);
    abort
}

// === Item decimals ===

/// A deposit records its item's decimals; burning the last receipt deletes the
/// record, and the next deposit records them again.
#[test]
fun deposits_record_item_decimals_until_the_last_receipt_burns() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    assert!(recorded(&mut scenario, ORE_ASSET).is_none());
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG);
    check_in(&mut scenario, hub_id, ship_id, 10);
    assert!(recorded(&mut scenario, ORE_ASSET) == option::some(9));
    assert!(recorded(&mut scenario, LENS_ASSET) == option::some(0));
    check_out_rows(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG]);
    assert!(recorded(&mut scenario, ORE_ASSET).is_none());
    assert!(recorded(&mut scenario, LENS_ASSET) == option::some(0));
    check_in_rows(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG / 2]);
    assert!(recorded(&mut scenario, ORE_ASSET) == option::some(9));
    scenario.end();
}

/// Receipts version 1 minted have no record, so a batch cannot pay them...
#[test, expected_failure(abort_code = vault::EDecimalsNotRecorded)]
fun receipts_without_a_record_need_one_first() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    deposit_ore_as_version_1(&mut scenario, hub_id, ship_id, KG);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG]);
    abort
}

/// ...until anyone records them from the world's record.
#[test]
fun anyone_can_record_decimals_from_the_variant() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    deposit_ore_as_version_1(&mut scenario, hub_id, ship_id, KG);
    record_ore_decimals(&mut scenario);
    assert!(recorded(&mut scenario, ORE_ASSET) == option::some(9));
    check_out_rows(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG]);
    assert_ship(&mut scenario, ship_id, ore_key(), 2 * KG);
    scenario.end();
}

/// A later deposit records them too, from its `Item`.
#[test]
fun a_new_deposit_records_decimals_for_older_receipts() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    deposit_ore_as_version_1(&mut scenario, hub_id, ship_id, KG);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 2);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG / 2]);
    scenario.end();
}

/// Recording again changes nothing.
#[test]
fun recording_decimals_twice_is_harmless() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG);
    record_ore_decimals(&mut scenario);
    record_ore_decimals(&mut scenario);
    assert!(recorded(&mut scenario, ORE_ASSET) == option::some(9));
    scenario.end();
}

/// A record is never overwritten with other decimals.
#[test, expected_failure(abort_code = vault::EDecimalsMismatch)]
fun a_record_cannot_change() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG);
    ts::next_tx(&mut scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let mut collection = ts::take_shared<Collection>(&scenario);
    vault::record_decimals(&config, &mut collection, ORE_ASSET, 0);
    abort
}

/// Nothing to record without receipts out.
#[test, expected_failure(abort_code = receipt::ENoReceipts)]
fun record_decimals_needs_receipts_out() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, KG);
    create_vault(&mut scenario, hub_id);
    record_ore_decimals(&mut scenario);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_records_no_decimals() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    deposit_ore_as_version_1(&mut scenario, hub_id, ship_id, KG);
    retire_this_version(&mut scenario);
    record_ore_decimals(&mut scenario);
    abort
}

// === Moving stock ===

/// Two stacks of 0.015 kg cannot pay 0.02 kg between them; joined, one can.
/// Anyone may join them, and receipts do not change.
#[test]
fun anyone_can_join_small_stacks() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, 15 * GRAM, 15 * GRAM);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[ORE_ASSET], vector[15 * GRAM]);
    assert!(event::events_by_type<custody::StockMovedEvent>().length() == 1);
    assert_ore(&mut scenario, hub_id, 30 * GRAM, 0);
    let (assets, invs) = (vector[ORE_ASSET], vector[INV]);
    check_out_rows(&mut scenario, hub_id, ship_id, assets, invs, vector[20 * GRAM]);
    assert_ore(&mut scenario, hub_id, 10 * GRAM, 0);
    scenario.end();
}

/// Several items move under one request each way.
#[test]
fun move_stock_moves_several_items() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, KG, KG);
    check_in(&mut scenario, hub_id, ship_id, 10);
    move_stock(&mut scenario, hub_id, INV, INV2, vector[ORE_ASSET, LENS_ASSET], vector[KG, 4]);
    assert_ore(&mut scenario, hub_id, 0, 2 * KG);
    assert_lens(&mut scenario, hub_id, 6, 4);
    scenario.end();
}

#[test, expected_failure(abort_code = custody::ESameInventory)]
fun move_stock_needs_two_inventories() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = ore_in_both(&mut scenario, KG, KG);
    move_stock(&mut scenario, hub_id, INV, INV, vector[ORE_ASSET], vector[KG]);
    abort
}

/// Closing deposits does not stop stock moving: two stacks of 0.015 kg cannot
/// pay 0.02 kg between them, and nobody can deposit, yet anyone can still join
/// them so the claim is paid.
#[test]
fun move_stock_joins_stacks_while_deposits_are_closed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, 15 * GRAM, 15 * GRAM);
    set_deposits(&mut scenario, hub_id, false);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[ORE_ASSET], vector[15 * GRAM]);
    assert_ore(&mut scenario, hub_id, 30 * GRAM, 0);
    let (assets, invs) = (vector[ORE_ASSET], vector[INV]);
    check_out_rows(&mut scenario, hub_id, ship_id, assets, invs, vector[20 * GRAM]);
    assert_ore(&mut scenario, hub_id, 10 * GRAM, 0);
    scenario.end();
}

/// Without the move, the same claim cannot be paid while deposits are closed.
#[test, expected_failure(abort_code = item::EBelowMinimum)]
fun split_small_stacks_cannot_pay_a_claim() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, 15 * GRAM, 15 * GRAM);
    set_deposits(&mut scenario, hub_id, false);
    let (assets, invs) = (vector[ORE_ASSET, ORE_ASSET], vector[INV, INV2]);
    check_out_rows(&mut scenario, hub_id, ship_id, assets, invs, vector[15 * GRAM, 5 * GRAM]);
    abort
}

/// Closing deposits removes only the deposit actions.
#[test]
fun closing_deposits_keeps_the_move_actions() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = ore_in_both(&mut scenario, KG, KG);
    set_deposits(&mut scenario, hub_id, false);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(!hub.has_owner_action(b"wr_deposit".to_string()));
    assert!(!hub.has_owner_action(b"wr_deposit_82".to_string()));
    assert!(hub.has_owner_action(b"wr_move".to_string()));
    assert!(hub.has_owner_action(b"wr_move_82".to_string()));
    ts::return_shared(hub);
    scenario.end();
}

/// Nor into an Inventory the vault has not added.
#[test, expected_failure(abort_code = receipt::EMoveNotEnabled)]
fun move_stock_refuses_a_destination_not_added() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    install_inv2(&mut scenario, hub_id);
    move_stock(&mut scenario, hub_id, INV, INV2, vector[LENS_ASSET], vector[1]);
    abort
}

/// Nor into an Inventory that is offline.
#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun move_stock_refuses_an_offline_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = ore_in_both(&mut scenario, KG, KG);
    switch_off(&mut scenario, hub_id, INV2);
    move_stock(&mut scenario, hub_id, INV, INV2, vector[ORE_ASSET], vector[KG]);
    abort
}

/// Nor out of an Inventory the vault has not enabled.
#[test, expected_failure(abort_code = receipt::ERedeemNotEnabled)]
fun move_stock_refuses_an_inventory_not_added() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    install_inv2(&mut scenario, hub_id);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[LENS_ASSET], vector[1]);
    abort
}

/// The world's minimum applies to what stays.
#[test, expected_failure(abort_code = item::ERemainderBelowMinimum)]
fun move_stock_leaves_no_stack_under_0_01_kg() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = ore_in_both(&mut scenario, 15 * GRAM, 15 * GRAM);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[ORE_ASSET], vector[10 * GRAM]);
    abort
}

/// Another vault's entity has actions of the same names, so move_stock checks
/// it is this vault's.
#[test, expected_failure(abort_code = receipt::EWrongEntity)]
fun move_stock_refuses_another_entity() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    move_stock(&mut scenario, ship_id, INV, INV2, vector[LENS_ASSET], vector[1]);
    abort
}

/// Reclaiming took the move actions with the rest.
#[test, expected_failure(abort_code = vault::EVaultReclaimed)]
fun reclaimed_vault_moves_no_stock() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = ore_in_both(&mut scenario, KG, KG);
    reclaim(&mut scenario, hub_id);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[ORE_ASSET], vector[KG]);
    abort
}

/// `upkeep` lends the vault's cap to whatever action it is given, but a move
/// action asks for the `Mint` marker first, so it cannot be run there.
#[test, expected_failure(abort_code = entity::ERequirementNotComponentScoped)]
fun upkeep_cannot_run_the_move_action() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);

    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::power_on(&mut config, &mut hub, ticket, receipt::move_action(), &clock, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_moves_no_stock() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = ore_in_both(&mut scenario, KG, KG);
    retire_this_version(&mut scenario);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[ORE_ASSET], vector[KG]);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_checks_in_no_batch() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[5]);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_checks_out_no_batch() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    retire_this_version(&mut scenario);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[10]);
    abort
}

// === Docking ===

#[test]
fun anyone_can_dock_at_a_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    dock_new_ship(&mut scenario, hub_id);
    scenario.end();
}

/// The problem `open_docking` fixes on vaults from version 1.
#[test, expected_failure(abort_code = access::EOwnerOnly)]
fun nobody_can_dock_at_a_version_1_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    dock_new_ship(&mut scenario, hub_id);
    abort
}

/// A vault from version 1 keeps working, and gets docking and more Inventories
/// without being created again.
#[test]
fun version_1_vault_gets_every_new_feature() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let registry = ts::take_shared<VaultRegistry>(&scenario);
    custody::open_docking(&registry, &mut config, &mut hub, ticket, scenario.ctx());
    ts::return_shared(registry);
    assert!(event::events_by_type<custody::DockingOpenedEvent>().length() == 1);
    ts::return_shared(hub);
    ts::return_shared(config);
    dock_new_ship(&mut scenario, hub_id);

    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    check_out(&mut scenario, hub_id, ship_id, 10);
    check_in(&mut scenario, hub_id, ship_id, 5);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 5);
    check_out_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[5]);
    scenario.end();
}

/// Version 1 installed no move actions, so stock cannot move into an Inventory
/// until `add_inventory` adds its move action, the primary one's included.
#[test, expected_failure(abort_code = receipt::EMoveNotEnabled)]
fun version_1_vault_moves_no_stock_into_its_primary_inventory_at_first() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = version_1_lens_in_both(&mut scenario);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[LENS_ASSET], vector[5]);
    abort
}

#[test]
fun version_1_vault_moves_stock_once_add_inventory_adds_the_action() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = version_1_lens_in_both(&mut scenario);
    add_inventory_at(&mut scenario, hub_id, INV);
    assert_inventory_enabled_event(hub_id, INV);
    set_deposits(&mut scenario, hub_id, false);
    move_stock(&mut scenario, hub_id, INV2, INV, vector[LENS_ASSET], vector[5]);
    assert_lens(&mut scenario, hub_id, 10, 0);
    scenario.end();
}

/// An Inventory added after the upgrade gets its move action with the others.
#[test]
fun version_1_vault_moves_stock_into_a_later_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = version_1_lens_in_both(&mut scenario);
    set_deposits(&mut scenario, hub_id, false);
    move_stock(&mut scenario, hub_id, INV, INV2, vector[LENS_ASSET], vector[5]);
    assert_lens(&mut scenario, hub_id, 0, 10);
    scenario.end();
}

/// A vault version 1 created, with 5 LENS in INV and 5 in INV2, INV2 added.
fun version_1_lens_in_both(scenario: &mut ts::Scenario): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    create_vault(scenario, hub_id);
    as_version_1(scenario, hub_id);
    check_in(scenario, hub_id, ship_id, 10);
    install_inv2(scenario, hub_id);
    add_inv2(scenario, hub_id);
    shift_stock(scenario, hub_id, INV, INV2, lens_key(), 5);
    (hub_id, ship_id)
}

/// But not reclaim: its receipts were sold before reclaim existed.
#[test, expected_failure(abort_code = custody::EReclaimRenounced)]
fun version_1_vault_cannot_be_reclaimed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    assert!(config.created_by() == 1 && config.reclaim_renounced());
    ts::return_shared(config);
    reclaim(&mut scenario, hub_id);
    abort
}

/// So there is nothing to renounce.
#[test, expected_failure(abort_code = custody::EReclaimRenounced)]
fun version_1_vault_has_nothing_to_renounce() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    renounce(&mut scenario, OPERATOR);
    abort
}

// === Closing deposits ===

/// A closed vault still redeems, does not open for an Inventory added
/// meanwhile, and opens again for all of them.
#[test]
fun closed_vault_redeems_and_reopens() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    set_deposits(&mut scenario, hub_id, false);
    check_out(&mut scenario, hub_id, ship_id, 4);

    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(!hub.has_owner_action(b"wr_deposit".to_string()));
    assert!(!hub.has_owner_action(b"wr_deposit_82".to_string()));
    assert!(hub.has_owner_action(b"wr_redeem_82".to_string()));
    ts::return_shared(hub);

    set_deposits(&mut scenario, hub_id, true);
    check_in(&mut scenario, hub_id, ship_id, 1);
    check_in(&mut scenario, hub_id, ship_id, 2);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 2);
    assert_lens(&mut scenario, hub_id, 7, 2);
    scenario.end();
}

#[test, expected_failure(abort_code = receipt::EDepositsClosed)]
fun closed_vault_refuses_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    check_in(&mut scenario, hub_id, ship_id, 10);
    abort
}

/// The operator gets its own error, not the one depositors see.
#[test, expected_failure(abort_code = custody::EAlreadyClosed)]
fun closing_a_closed_vault_says_so() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    set_deposits(&mut scenario, hub_id, false);
    abort
}

#[test, expected_failure(abort_code = custody::EAlreadyOpen)]
fun opening_an_open_vault_says_so() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, true);
    abort
}

// === Events ===

/// Every step of a vault's life is announced, in the transaction that takes it.
#[test]
fun custody_changes_emit_events() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    set_deposits(&mut scenario, hub_id, false);
    assert_deposits_open_event(hub_id, false);
    set_deposits(&mut scenario, hub_id, true);
    assert_deposits_open_event(hub_id, true);

    reclaim(&mut scenario, hub_id);
    let reclaimed = event::events_by_type<custody::VaultReclaimedEvent>();
    assert!(reclaimed.length() == 1);
    let (entity_id, new_owner) = custody::reclaimed_fields(&reclaimed[0]);
    assert!(entity_id == hub_id && new_owner == OPERATOR);

    resume(&mut scenario, hub_id);
    let resumed = event::events_by_type<custody::VaultResumedEvent>();
    assert!(resumed.length() == 1);
    let (entity_id, inventory_id, operator_cap_id) = custody::resumed_fields(&resumed[0]);
    assert!(entity_id == hub_id && inventory_id == INV);
    assert_inventory_enabled_event(hub_id, INV);
    ts::next_tx(&mut scenario, OPERATOR);
    assert!(
        ts::most_recent_id_for_sender<OperatorCap>(&scenario) == option::some(operator_cap_id),
    );

    renounce(&mut scenario, OPERATOR);
    assert!(event::events_by_type<custody::ReclaimRenouncedEvent>().length() == 1);
    scenario.end();
}

/// An Inventory that was away while deposits reopened keeps its redeem action, so
/// `add_inventory` only adds the deposit one. That is announced as well.
#[test]
fun add_inventory_always_emits_an_event() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    assert_inventory_enabled_event(hub_id, INV2);

    set_deposits(&mut scenario, hub_id, false);
    uninstall_inv2(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, true);
    install_inv2(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(hub.has_owner_action(b"wr_redeem_82".to_string()));
    assert!(!hub.has_owner_action(b"wr_deposit_82".to_string()));
    ts::return_shared(hub);

    add_inv2(&mut scenario, hub_id);
    assert_inventory_enabled_event(hub_id, INV2);
    scenario.end();
}

// === Reclaim ===

/// The owner gets the cap back, the game installs a module, and the vault
/// resumes on the same collection with a new operator cap.
#[test]
fun reclaim_add_a_module_and_resume() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    // Power rules pointing at a manifest are cleared too.
    list_stranger_for_power(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    check_out(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let collection_id = config.collection_id();
    ts::return_shared(config);
    let old_operator = ts::most_recent_id_for_sender<OperatorCap>(&scenario).destroy_some();

    reclaim(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(config.is_reclaimed() && config.home_entity_id() == hub_id);
    assert!(config.entity_id() != hub_id);
    assert!(hub.policy().rules().is_empty() && hub.owner_action_names().is_empty());
    assert!(hub.access_cap_id() == ts::most_recent_id_for_sender<AccessCap>(&scenario));
    assert!(!ts::has_most_recent_for_sender<OperatorCap>(&scenario));
    ts::return_shared(hub);
    ts::return_shared(config);

    install_inv2(&mut scenario, hub_id);
    resume(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    assert!(!config.is_reclaimed() && config.entity_id() == hub_id);
    assert!(config.collection_id() == collection_id);
    assert!(object::id(&operator) != old_operator);
    config.assert_operator(&operator);
    assert!(!ts::has_most_recent_for_sender<AccessCap>(&scenario));
    ts::return_to_sender(&scenario, operator);
    ts::return_shared(config);

    check_in(&mut scenario, hub_id, ship_id, 20);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 20);
    assert_lens(&mut scenario, hub_id, 0, 20);
    // Resuming puts the move actions back on every Inventory.
    move_stock(&mut scenario, hub_id, INV2, INV, vector[LENS_ASSET], vector[20]);
    assert_lens(&mut scenario, hub_id, 20, 0);
    scenario.end();
}

/// The owner names nothing to leave: here receipts are out for two items, one
/// of them spread over two Inventories.
#[test]
fun reclaim_takes_no_list_of_stock() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 4);
    reclaim(&mut scenario, hub_id);

    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(config.is_reclaimed());
    assert!(hub.access_cap_id() == ts::most_recent_id_for_sender<AccessCap>(&scenario));
    assert!(inv::balance_of(&hub, INV, ore_key()) == KG);
    ts::return_shared(hub);
    ts::return_shared(config);
    scenario.end();
}

/// With the cap out, the owner can rebuild the vault's action, whose
/// requirements are public. It still mints nothing: a receipt for items the
/// owner can take back out would have no backing.
#[test, expected_failure(abort_code = vault::EVaultReclaimed)]
fun reclaimed_vault_cannot_mint() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);

    ts::next_tx(&mut scenario, OPERATOR);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let any = option::none();
    let deposit = action::new(vector[
        receipt::mint_requirement(),
        inv::deposit_requirement(INV, any, any, any, any),
    ]);
    let mut req = hub.enable_action(receipt::deposit_action(), deposit, scenario.ctx());
    hub.verify_owner(&mut req, &cap);
    hub.complete_request(req);
    let rule = vector[receipt::mint_requirement()];
    let mut req = access::set_rule<inv::CargoIn>(&mut hub, option::none(), rule, scenario.ctx());
    hub.verify_owner(&mut req, &cap);
    hub.complete_request(req);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(hub);

    check_in(&mut scenario, hub_id, ship_id, 10);
    abort
}

/// A second vault on the same entity would split its receipts over two collections.
#[test, expected_failure(abort_code = vault::EVaultExists)]
fun reclaimed_entity_cannot_get_a_second_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    abort
}

/// Another vault's operator cannot take this one's cap.
#[test, expected_failure(abort_code = vault::EWrongOperator)]
fun reclaim_refuses_another_vaults_operator() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, STRANGER);
    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    let mut other = ts::take_shared_by_id<Entity>(&scenario, other_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let (_pending, operator) = receipt::create_vault_with_held_cap(
        &mut registry,
        &mut other,
        cap,
        INV,
        scenario.ctx(),
    );
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    custody::reclaim(&registry, &mut config, operator, &mut hub, ticket, STRANGER, scenario.ctx());
    abort
}

// === Renouncing reclaim ===

/// Renounced, the cap stays put even with no receipt out.
#[test, expected_failure(abort_code = custody::EReclaimRenounced)]
fun renounced_vault_cannot_be_reclaimed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    renounce(&mut scenario, OPERATOR);
    reclaim(&mut scenario, hub_id);
    abort
}

/// Nor by whoever gets the `OperatorCap` next.
#[test, expected_failure(abort_code = custody::EReclaimRenounced)]
fun new_operator_cannot_reclaim_a_renounced_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    // The hub was reclaimed and resumed before: that OperatorCap renounces too.
    reclaim(&mut scenario, hub_id);
    resume(&mut scenario, hub_id);
    renounce(&mut scenario, OPERATOR);
    ts::next_tx(&mut scenario, OPERATOR);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    transfer::public_transfer(operator, STRANGER);

    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let registry = ts::take_shared<VaultRegistry>(&scenario);
    custody::reclaim(&registry, &mut config, operator, &mut hub, ticket, STRANGER, scenario.ctx());
    abort
}

/// Everything but reclaim goes on: an operator can renounce on a vault already
/// in use, add Inventories, and close and reopen deposits.
#[test]
fun renounced_vault_keeps_working() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    renounce(&mut scenario, OPERATOR);

    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    check_out(&mut scenario, hub_id, ship_id, 4);
    set_deposits(&mut scenario, hub_id, true);
    check_in(&mut scenario, hub_id, ship_id, 5);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 5);
    assert_lens(&mut scenario, hub_id, 6, 5);
    scenario.end();
}

/// A vault's reclaim is its own operator's to give up.
#[test, expected_failure(abort_code = vault::EWrongOperator)]
fun renounce_refuses_another_vaults_operator() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, STRANGER);
    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    let mut other = ts::take_shared_by_id<Entity>(&scenario, other_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let (_pending, operator) = receipt::create_vault_with_held_cap(
        &mut registry,
        &mut other,
        cap,
        INV,
        scenario.ctx(),
    );
    custody::renounce_reclaim(&registry, &mut config, &operator);
    abort
}

// === Resume ===

/// The owner may not leave a way in: here, withdrawing for anyone.
#[test, expected_failure(abort_code = receipt::EPolicyNotClean)]
fun resume_refuses_a_loosened_policy() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, OPERATOR);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = access::set_rule<inv::GameCargoOut>(
        &mut hub,
        option::none(),
        vector[],
        scenario.ctx(),
    );
    hub.verify_owner(&mut req, &cap);
    hub.complete_request(req);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(hub);
    resume(&mut scenario, hub_id);
    abort
}

/// A vault can only be resumed on its own entity.
#[test, expected_failure(abort_code = custody::EWrongEntity)]
fun resume_refuses_another_entity() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, OPERATOR);
    resume(&mut scenario, other_id);
    abort
}

// === Reclaim with receipts outstanding ===

/// The module swap: the owner takes the hub out with receipts outstanding,
/// leaves the items alone and resumes. Every holder is whole again.
#[test]
fun resume_with_the_stock_in_place_honours_old_receipts() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    reclaim(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    resume(&mut scenario, hub_id);
    check_out(&mut scenario, hub_id, ship_id, 4);
    assert_lens(&mut scenario, hub_id, 6, 0);
    check_out(&mut scenario, hub_id, ship_id, 6);
    check_in(&mut scenario, hub_id, ship_id, 3);
    shift_stock(&mut scenario, hub_id, INV, INV2, lens_key(), 3);
    assert_lens(&mut scenario, hub_id, 0, 3);
    scenario.end();
}

/// Between reclaim and resume a receipt redeems nothing.
#[test, expected_failure(abort_code = vault::EVaultReclaimed)]
fun reclaimed_vault_does_not_redeem() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    reclaim(&mut scenario, hub_id);
    check_out(&mut scenario, hub_id, ship_id, 10);
    abort
}

/// The owner takes 0.5 kg of the 2 kg the receipts claim and resumes: the vault
/// does not look. The 1.5 kg left is 1.5 * 10^9 base units, far more than the
/// 20_000 receipt units out, so the deposit check must compare base units.
fun reclaim_take_ore_and_resume(scenario: &mut ts::Scenario): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    stock_ship_ore(scenario, ship_id, 2 * KG);
    create_vault(scenario, hub_id);
    check_in_asset(scenario, hub_id, ship_id, ORE_ASSET, 2 * KG);
    reclaim(scenario, hub_id);
    take_ore_from_hub(scenario, hub_id, ship_id, KG / 2);
    resume(scenario, hub_id);
    (hub_id, ship_id)
}

/// New depositors of ORE would pay the old holders, so ORE is refused.
#[test, expected_failure(abort_code = receipt::EShortOfItem)]
fun short_vault_takes_no_deposit_of_that_item() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    abort
}

/// What is left still pays holders, first come, first served, and other items
/// still go in.
#[test]
fun short_vault_pays_what_it_holds_and_takes_other_items() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    check_out(&mut scenario, hub_id, ship_id, 15_000);
    assert_ship(&mut scenario, ship_id, ore_key(), 2 * KG);
    check_in(&mut scenario, hub_id, ship_id, 10);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(inv::balance_of(&hub, INV, ore_key()) == 0);
    assert!(inv::balance_of(&hub, INV, lens_key()) == 10);
    ts::return_shared(hub);
    scenario.end();
}

/// Burning receipts until the stock covers them opens the vault to ORE again:
/// here 0.5 kg of the 2 kg, leaving 1.5 kg claimed and 1.5 kg held.
#[test]
fun burning_the_shortfall_reopens_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    ts::next_tx(&mut scenario, PLAYER);
    let mut collection = ts::take_shared<Collection>(&scenario);
    let mut balance = ts::take_from_sender<Balance>(&scenario);
    let part = balance.split(5_000, scenario.ctx());
    multicoin::burn(&mut collection, part, scenario.ctx());
    ts::return_to_sender(&scenario, balance);
    ts::return_shared(collection);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    scenario.end();
}

// === Versions ===

/// A later version can retire this one's reclaim, e.g. for one with notice.
#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_cannot_reclaim() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    reclaim(&mut scenario, hub_id);
    abort
}

/// Nor create vaults, which would miss what the later version records on them.
#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_creates_no_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    retire_this_version(&mut scenario);
    create_vault(&mut scenario, hub_id);
    abort
}

/// Every function new since version 1 is retired with it.
#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_adds_no_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    add_inv2(&mut scenario, hub_id);
    abort
}

/// Functions version 1 already had cannot take the registry, so they go on:
/// receipts still mint and redeem.
#[test]
fun retired_version_still_mints_and_redeems() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    retire_this_version(&mut scenario);
    check_out(&mut scenario, hub_id, ship_id, 4);
    check_in(&mut scenario, hub_id, ship_id, 5);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(inv::balance_of(&hub, INV, lens_key()) == 11);
    ts::return_shared(hub);
    scenario.end();
}

/// Anyone may retire older versions; it moves only to the calling version, once.
#[test]
fun retire_older_versions_keeps_the_current_one() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, STRANGER);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    assert!(registry.min_version() == 1);
    registry.retire_older_versions();
    registry.retire_older_versions();
    assert!(registry.min_version() == vault::version());
    assert!(event::events_by_type<vault::VersionsRetiredEvent>().length() == 1);
    ts::return_shared(registry);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    scenario.end();
}

// === Versions: the record on each vault ===

/// A new vault records the version that created it, and can be reclaimed.
#[test]
fun new_vault_records_its_version() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    assert_created_by(&mut scenario, vault::version(), false);
    scenario.end();
}

/// The record stays through a reclaim and a resume, so the vault can be
/// reclaimed again.
#[test]
fun resumed_vault_keeps_its_version() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    resume(&mut scenario, hub_id);
    assert_created_by(&mut scenario, vault::version(), false);
    reclaim(&mut scenario, hub_id);
    scenario.end();
}

/// Renouncing a new vault is what makes it renounced.
#[test]
fun renounced_new_vault_keeps_its_version() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    renounce(&mut scenario, OPERATOR);
    assert_created_by(&mut scenario, vault::version(), true);
    scenario.end();
}

/// A version 1 vault keeps its other features once older versions retire.
#[test]
fun version_1_vault_works_after_retiring() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    retire_older_versions(&mut scenario);
    open_docking(&mut scenario, hub_id);
    dock_new_ship(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    set_deposits(&mut scenario, hub_id, true);
    check_out(&mut scenario, hub_id, ship_id, 10);
    assert_created_by(&mut scenario, 1, true);
    scenario.end();
}

// === Versions: what a retired version refuses ===

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_opens_no_docking() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    open_docking(&mut scenario, hub_id);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_closes_no_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    set_deposits(&mut scenario, hub_id, false);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_opens_no_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    retire_this_version(&mut scenario);
    set_deposits(&mut scenario, hub_id, true);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_cannot_renounce() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    renounce(&mut scenario, OPERATOR);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_cannot_resume_with_a_held_cap() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    resume(&mut scenario, hub_id);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_cannot_resume_with_a_parked_cap() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    let character_id = park_hub_cap_on_character(&mut scenario);
    retire_this_version(&mut scenario);
    resume_from_character(&mut scenario, hub_id, character_id);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_switches_no_added_inventory_on() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    enabled_on(&mut scenario, hub_id, INV2);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_creates_no_vault_from_a_parked_cap() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    let character_id = park_hub_cap_on_character(&mut scenario);
    retire_this_version(&mut scenario);
    ts::next_tx(&mut scenario, STRANGER);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let mut character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&character_id);
    let (hub_cap, borrowed) = character.borrow_access(&character_cap, ticket);
    let (_pending, _operator) = receipt::create_vault(
        &mut registry,
        &mut hub,
        hub_cap,
        borrowed,
        INV,
        scenario.ctx(),
    );
    abort
}

// === Versions: what a retired version still does ===

/// The version 1 calls of `receipt` go on too, each over one `Item`.
#[test]
fun retired_version_still_deposits_and_redeems_one_item() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    deposit_one_item(&mut scenario, hub_id, ship_id, 10);
    redeem_one_item(&mut scenario, hub_id, ship_id, 4);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(inv::balance_of(&hub, INV, lens_key()) == 6);
    ts::return_shared(hub);
    scenario.end();
}

/// And so do the `upkeep` calls version 1 had.
#[test]
fun retired_version_still_runs_upkeep() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);

    ts::next_tx(&mut scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::set_power_grid(
        &mut config,
        &operator,
        &mut hub,
        ticket,
        string::utf8(b"set_power_grid"),
        false,
        &clock,
        scenario.ctx(),
    );
    assert!(!power_grid::power_grid(&hub).on_at_last_settled());
    clock.destroy_for_testing();
    ts::return_to_sender(&scenario, operator);
    ts::return_shared(hub);
    ts::return_shared(config);

    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::power_on(
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_power_grid"),
        &clock,
        scenario.ctx(),
    );
    assert!(power_grid::power_grid(&hub).on_at_last_settled());
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);

    switch_off(&mut scenario, hub_id, INV);
    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::inventory_on(
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_desired_state"),
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
    check_in(&mut scenario, hub_id, ship_id, 10);
    scenario.end();
}

/// Its views still answer.
#[test]
fun retired_version_still_answers_views() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    retire_this_version(&mut scenario);
    assert_lens(&mut scenario, hub_id, 10, 0);
    ts::next_tx(&mut scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(receipt::enabled_inventories(&config, &hub) == vector[INV, INV2]);
    ts::return_shared(hub);
    ts::return_shared(config);
    scenario.end();
}

// === Versions: retiring ===

/// Every function new since version 1 works while `min_version` is this one.
#[test]
fun every_function_works_at_the_current_version() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    retire_older_versions(&mut scenario);
    assert_min_version(&mut scenario, vault::version());
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    open_docking(&mut scenario, hub_id);
    dock_new_ship(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    enabled_on(&mut scenario, hub_id, INV2);
    set_deposits(&mut scenario, hub_id, false);
    set_deposits(&mut scenario, hub_id, true);
    reclaim(&mut scenario, hub_id);
    let character_id = park_hub_cap_on_character(&mut scenario);
    resume_from_character(&mut scenario, hub_id, character_id);
    renounce(&mut scenario, STRANGER);
    switch_off(&mut scenario, hub_id, INV);
    in_one_session(&mut scenario, hub_id, vector[OP_INVENTORY], vector[INV]);
    donate(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[1]);
    check_out(&mut scenario, hub_id, ship_id, 10);
    scenario.end();
}

/// A call through an older version cannot undo a later one's retiring.
#[test]
fun retire_older_versions_never_lowers() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    vault::set_min_version_for_testing(&mut registry, vault::version() + 3);
    ts::return_shared(registry);
    retire_older_versions(&mut scenario);
    assert_min_version(&mut scenario, vault::version() + 3);
    assert!(event::events_by_type<vault::VersionsRetiredEvent>().is_empty());
    scenario.end();
}

/// The event names the version retiring moved to.
#[test]
fun retiring_emits_the_new_min_version() {
    let mut scenario = ts::begin(ADMIN);
    world(&mut scenario);
    retire_older_versions(&mut scenario);
    let events = event::events_by_type<vault::VersionsRetiredEvent>();
    assert!(events.length() == 1);
    assert!(vault::retired_min_version(&events[0]) == vault::version());
    scenario.end();
}

/// A registry nobody retired from lets every version work.
#[test]
fun fresh_registry_retires_nothing() {
    let mut scenario = ts::begin(ADMIN);
    world(&mut scenario);
    assert_min_version(&mut scenario, 1);
    scenario.end();
}

// === Short vaults: which stock counts ===

/// The check adds up every Inventory backing the vault: INV alone holds less
/// than the receipts claim, but INV and INV2 together cover them.
#[test]
fun stock_across_inventories_covers_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, KG, KG);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    assert_ore(&mut scenario, hub_id, KG + KG / 10, KG);
    scenario.end();
}

/// Stock in an Inventory that is offline still counts: it is there, only not
/// payable now.
#[test]
fun offline_stock_still_covers_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, KG, KG);
    switch_off(&mut scenario, hub_id, INV2);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    assert_ore(&mut scenario, hub_id, KG + KG / 10, KG);
    scenario.end();
}

/// Stock the game uninstalls stops counting, so the vault is short.
#[test, expected_failure(abort_code = receipt::EShortOfItem)]
fun uninstalled_stock_leaves_the_vault_short() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_in_both(&mut scenario, KG, KG);
    uninstall_inv2(&mut scenario, hub_id);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    abort
}

/// The one-`Item` deposit is refused the same way.
#[test, expected_failure(abort_code = receipt::EShortOfItem)]
fun short_vault_refuses_a_single_item_deposit() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    deposit_one_item_of(&mut scenario, hub_id, ship_id, ore_key(), KG / 10);
    abort
}

/// One receipt unit short is still short: 1.5001 kg claimed, 1.5 kg held.
#[test, expected_failure(abort_code = receipt::EShortOfItem)]
fun burning_less_than_the_shortfall_keeps_deposits_closed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    ts::next_tx(&mut scenario, PLAYER);
    let mut collection = ts::take_shared<Collection>(&scenario);
    let mut balance = ts::take_from_sender<Balance>(&scenario);
    let part = balance.split(4_999, scenario.ctx());
    multicoin::burn(&mut collection, part, scenario.ctx());
    ts::return_to_sender(&scenario, balance);
    ts::return_shared(collection);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    abort
}

// === Grid: switching on cannot trip it ===

/// More Firm power than the hub's generators give.
const HEAVY: u64 = 1_000_000 * DRAW;

/// A vault over INV and an INV2 that would overload the grid, off.
fun vault_with_heavy_inv2(scenario: &mut ts::Scenario): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    install_inv2_drawing(scenario, hub_id, HEAVY, power_grid::firm(), false);
    create_vault(scenario, hub_id);
    (hub_id, ship_id)
}

fun grid_on(scenario: &mut ts::Scenario, hub_id: ID): bool {
    ts::next_tx(scenario, STRANGER);
    let hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let on = power_grid::power_grid(&hub).on_at_last_settled();
    ts::return_shared(hub);
    on
}

/// STRANGER switches the grid on.
fun power_on(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::power_on(
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_power_grid"),
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// STRANGER switches the primary Inventory on through `inventory_on`.
fun primary_on(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::inventory_on(
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_desired_state"),
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// STRANGER sheds Inventory `inventory_id`.
fun shed(scenario: &mut ts::Scenario, hub_id: ID, inventory_id: u64) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::shed_inventory(
        &registry,
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_desired_state"),
        inventory_id,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// Before the fix, this tripped the grid and `power_on` could not bring it back.
#[test, expected_failure(abort_code = upkeep::EWouldOverload)]
fun no_one_can_switch_on_an_inventory_the_grid_cannot_carry() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = vault_with_heavy_inv2(&mut scenario);
    check_in(&mut scenario, hub_id, ship_id, 10);
    enabled_on(&mut scenario, hub_id, INV2);
    abort
}

/// `inventory_on` checks too, and refuses to add Firm load to a grid already
/// over its power.
#[test, expected_failure(abort_code = upkeep::EWouldOverload)]
fun inventory_on_adds_no_load_to_an_overloaded_grid() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = vault_with_heavy_inv2(&mut scenario);
    switch_off(&mut scenario, hub_id, INV);
    set_desired(&mut scenario, hub_id, INV2, true);
    assert!(!grid_on(&mut scenario, hub_id));
    primary_on(&mut scenario, hub_id);
    abort
}

#[test]
fun an_inventory_that_fits_still_switches_on() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2_drawing(&mut scenario, hub_id, DRAW, power_grid::firm(), false);
    create_vault(&mut scenario, hub_id);
    enabled_on(&mut scenario, hub_id, INV2);
    switch_off(&mut scenario, hub_id, INV);
    primary_on(&mut scenario, hub_id);
    assert!(grid_on(&mut scenario, hub_id));
    check_in(&mut scenario, hub_id, ship_id, 10);
    scenario.end();
}

/// Switching on an Elastic Inventory adds no Firm load, so it never trips.
#[test]
fun an_elastic_inventory_switches_on_whatever_it_draws() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    install_inv2_drawing(&mut scenario, hub_id, HEAVY, power_grid::elastic(), false);
    create_vault(&mut scenario, hub_id);
    enabled_on(&mut scenario, hub_id, INV2);
    assert!(grid_on(&mut scenario, hub_id));
    scenario.end();
}

/// A switch-on that adds no Firm load passes even on an overloaded grid.
#[test]
fun a_switch_on_that_adds_no_load_passes_on_an_overloaded_grid() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = vault_with_heavy_inv2(&mut scenario);
    set_desired(&mut scenario, hub_id, INV2, true);
    enabled_on(&mut scenario, hub_id, INV2);
    assert!(!grid_on(&mut scenario, hub_id));
    scenario.end();
}

// === Grid: shedding load ===

/// A trip from outside this version, as version 1's `inventory_on` can still
/// cause: `power_on` alone can't recover, shedding the Inventory can.
#[test]
fun anyone_can_shed_an_inventory_that_trips_the_grid() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = vault_with_heavy_inv2(&mut scenario);
    check_in(&mut scenario, hub_id, ship_id, 10);
    set_desired(&mut scenario, hub_id, INV2, true);
    assert!(!grid_on(&mut scenario, hub_id));
    power_on(&mut scenario, hub_id);
    assert!(!grid_on(&mut scenario, hub_id));

    shed(&mut scenario, hub_id, INV2);
    power_on(&mut scenario, hub_id);
    assert!(grid_on(&mut scenario, hub_id));
    check_out(&mut scenario, hub_id, ship_id, 5);
    scenario.end();
}

#[test, expected_failure(abort_code = upkeep::ENotOverloaded)]
fun nothing_is_shed_from_a_grid_that_carries_its_load() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = vault_with_heavy_inv2(&mut scenario);
    shed(&mut scenario, hub_id, INV);
    abort
}

/// Shedding must lower the Firm load: an Inventory already off can't be shed.
#[test, expected_failure(abort_code = upkeep::ENotOverloaded)]
fun shedding_must_lighten_the_load() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = vault_with_heavy_inv2(&mut scenario);
    set_desired(&mut scenario, hub_id, INV2, true);
    shed(&mut scenario, hub_id, INV);
    shed(&mut scenario, hub_id, INV);
    abort
}

#[test, expected_failure(abort_code = upkeep::EInventoryNotEnabled)]
fun only_an_inventory_backing_the_vault_is_shed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2_drawing(&mut scenario, hub_id, HEAVY, power_grid::firm(), false);
    set_desired(&mut scenario, hub_id, INV2, true);
    shed(&mut scenario, hub_id, INV2);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_sheds_nothing() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = vault_with_heavy_inv2(&mut scenario);
    set_desired(&mut scenario, hub_id, INV2, true);
    retire_this_version(&mut scenario);
    shed(&mut scenario, hub_id, INV2);
    abort
}

// === Donating ===

/// PLAYER gives cargo from their ship's INV to the vault, one row per part.
fun donate(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    asset_ids: vector<u64>,
    hub_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ts::next_tx(scenario, PLAYER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, ship.access_cap_id().destroy_some());
    let clock = clock::create_for_testing(scenario.ctx());
    let ship_ids = asset_ids.map_ref!(|_| INV);
    port::donate_batch(
        &registry,
        &config,
        &mut hub,
        &mut ship,
        &cap,
        asset_ids,
        ship_ids,
        hub_ids,
        quantities,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// Whether the vault's Inventories cover every ORE receipt.
fun ore_solvent(scenario: &mut ts::Scenario, hub_id: ID): bool {
    ts::next_tx(scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let collection = ts::take_shared<Collection>(scenario);
    let hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ore = take_variant(scenario, ore_key());
    let solvent = receipt::is_solvent(&config, &collection, &hub, &ore);
    ts::return_immutable(ore);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
    solvent
}

/// Before, a short vault refused the item until holders burned receipts that
/// had nothing behind them. Anyone can now give the missing items instead, and
/// deposits of that item reopen.
#[test]
fun a_donation_makes_a_short_vault_whole() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    assert!(!ore_solvent(&mut scenario, hub_id));
    donate(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG / 2]);
    assert!(ore_solvent(&mut scenario, hub_id));
    stock_ship_ore(&mut scenario, ship_id, KG);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    assert!(ore_solvent(&mut scenario, hub_id));
    scenario.end();
}

/// Giving less than the shortfall leaves the item closed to deposits.
#[test, expected_failure(abort_code = receipt::EShortOfItem)]
fun a_donation_short_of_the_shortfall_keeps_deposits_closed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    donate(&mut scenario, hub_id, ship_id, vector[ORE_ASSET], vector[INV], vector[KG / 4]);
    stock_ship_ore(&mut scenario, ship_id, KG);
    check_in_asset(&mut scenario, hub_id, ship_id, ORE_ASSET, KG / 10);
    abort
}

/// A donation mints nothing, lands where its rows say and is announced.
#[test]
fun a_donation_mints_no_receipt() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    donate(
        &mut scenario,
        hub_id,
        ship_id,
        vector[LENS_ASSET, LENS_ASSET],
        vector[INV, INV2],
        vector[3, 4],
    );
    let events = event::events_by_type<receipt::ItemsDonatedEvent>();
    assert!(events.length() == 1);
    let (entity_id, asset_ids, inventory_ids, quantities, donor) = receipt::donated_fields(
        &events[0],
    );
    assert!(entity_id == hub_id && asset_ids == vector[LENS_ASSET, LENS_ASSET]);
    assert!(inventory_ids == vector[INV, INV2] && quantities == vector[3, 4] && donor == PLAYER);
    assert!(event::events_by_type<receipt::ReceiptMintedEvent>().is_empty());
    ts::next_tx(&mut scenario, PLAYER);
    assert!(ts::ids_for_sender<Balance>(&scenario).is_empty());
    assert_lens(&mut scenario, hub_id, 3, 4);
    scenario.end();
}

#[test, expected_failure(abort_code = receipt::EDepositsClosed)]
fun a_donation_waits_for_open_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    donate(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[3]);
    abort
}

#[test, expected_failure(abort_code = vault::EVaultReclaimed)]
fun a_reclaimed_vault_takes_no_donation() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    donate(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[3]);
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_takes_no_donation() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    donate(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[3]);
    abort
}

// === Errors that say what is wrong ===

#[test, expected_failure(abort_code = vault::EVaultReclaimed)]
fun reclaimed_vault_says_so_to_a_batch() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV], vector[5]);
    abort
}

/// An Inventory the vault never added still gets its own error while deposits are open.
#[test, expected_failure(abort_code = receipt::EDepositsNotEnabled)]
fun open_vault_names_an_inventory_it_does_not_use() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    check_in_rows(&mut scenario, hub_id, ship_id, vector[LENS_ASSET], vector[INV2], vector[5]);
    abort
}

/// The views answer for a reclaimed vault instead of aborting: no Inventory
/// backs it, so receipts out are not covered.
#[test]
fun views_answer_for_a_reclaimed_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    reclaim(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let collection = ts::take_shared<Collection>(&scenario);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let lens = take_variant(&scenario, lens_key());
    assert!(receipt::enabled_inventories(&config, &hub).is_empty());
    assert!(!receipt::is_solvent(&config, &collection, &hub, &lens));
    ts::return_immutable(lens);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
    scenario.end();
}

/// They still refuse another entity, reclaimed vault or not.
#[test, expected_failure(abort_code = receipt::EWrongEntity)]
fun views_refuse_another_entity_for_a_reclaimed_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, STRANGER);
    ts::next_tx(&mut scenario, STRANGER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let other = ts::take_shared_by_id<Entity>(&scenario, other_id);
    receipt::enabled_inventories(&config, &other);
    abort
}

// === Version 1 calls: the world's errors where they are right ===

/// The room check is the world's own: a deposit that just fits goes in.
#[test]
fun check_in_fills_the_primary_to_its_last_unit() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = nearly_full_vault(&mut scenario, 10);
    check_in(&mut scenario, hub_id, ship_id, 5);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let inv = inv::inventory(&hub, INV);
    assert!(inv.used() == inv.capacity());
    ts::return_shared(hub);
    scenario.end();
}

/// With no other Inventory, the world's error is the right one.
#[test, expected_failure(abort_code = inv::EOverCapacity)]
fun a_full_vault_with_one_inventory_keeps_the_worlds_error() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    fill_inv(&mut scenario, hub_id, ship_id, 10);
    check_in(&mut scenario, hub_id, ship_id, 6);
    abort
}

/// When no Inventory holds enough, the vault is short, and the world says so.
#[test, expected_failure(abort_code = item::EInsufficientQuantity)]
fun a_short_vault_keeps_the_worlds_error() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = reclaim_take_ore_and_resume(&mut scenario);
    check_out(&mut scenario, hub_id, ship_id, 20_000);
    abort
}

// === Upkeep sessions: several calls, one cap loan ===

const OP_GRID: u8 = 0;
const OP_GENERATOR: u8 = 1;
const OP_FUEL_BAY: u8 = 2;
const OP_INVENTORY: u8 = 3;
const OP_SHED: u8 = 4;
const GENERATOR_ID: u64 = 0x71;
const FUEL_BAY_ID: u64 = 0x72;

/// STRANGER runs `ops[i]` on `ids[i]` in one session, in one transaction.
fun in_one_session(scenario: &mut ts::Scenario, hub_id: ID, ops: vector<u8>, ids: vector<u64>) {
    ts::next_tx(scenario, STRANGER);
    let registry = ts::take_shared<VaultRegistry>(scenario);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let session = upkeep::open_session(&registry, &mut config, ticket);
    ops.zip_do!(ids, |op, id| {
        let ctx = scenario.ctx();
        if (op == OP_GRID) {
            let action = string::utf8(b"set_power_grid");
            upkeep::session_power_on(&registry, &session, &config, &mut hub, action, &clock, ctx)
        } else if (op == OP_GENERATOR) {
            let action = string::utf8(b"set_generator");
            upkeep::session_generator_on(
                &registry,
                &session,
                &config,
                &mut hub,
                action,
                id,
                &clock,
                ctx,
            )
        } else if (op == OP_FUEL_BAY) {
            let action = string::utf8(b"set_fuel_bay");
            upkeep::session_fuel_bay_on(&registry, &session, &config, &mut hub, action, id, &clock, ctx)
        } else if (op == OP_INVENTORY) {
            let action = string::utf8(b"set_desired_state");
            upkeep::session_inventory_on(
                &registry,
                &session,
                &config,
                &mut hub,
                action,
                id,
                &clock,
                ctx,
            )
        } else {
            let action = string::utf8(b"set_desired_state");
            upkeep::session_shed_inventory(
                &registry,
                &session,
                &config,
                &mut hub,
                action,
                id,
                &clock,
                ctx,
            )
        }
    });
    upkeep::close_session(session, &mut config);
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(registry);
}

/// Switch everything on the hub off, as a power crew could.
fun power_down(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let clock = clock::create_for_testing(scenario.ctx());
    let (cap, borrowed) = config.lend_cap(ticket);
    let mut req = hub.interact(string::utf8(b"set_power_grid"), scenario.ctx());
    power_grid::set_power_grid(&mut hub, &mut req, false, &clock);
    access::verify_owner(&hub, &mut req, &cap);
    hub.complete_request(req);
    let mut req = hub.interact(string::utf8(b"set_desired_state"), scenario.ctx());
    grid_load::set_desired_state(&mut hub, &mut req, INV, false, &clock);
    access::verify_owner(&hub, &mut req, &cap);
    hub.complete_request(req);
    let mut req = hub.interact(string::utf8(b"set_generator"), scenario.ctx());
    grid_generator::set_generator(&mut hub, &mut req, GENERATOR_ID, false, &clock);
    access::verify_owner(&hub, &mut req, &cap);
    hub.complete_request(req);
    let mut req = hub.interact(string::utf8(b"set_fuel_bay"), scenario.ctx());
    grid_fuel::set_fuel_bay(&mut hub, &mut req, FUEL_BAY_ID, false, &clock);
    access::verify_owner(&hub, &mut req, &cap);
    hub.complete_request(req);
    config.take_back_cap(cap, borrowed);
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// Recovering from a trip took two transactions, `shed_inventory` then
/// `power_on`. One session does both.
#[test]
fun one_session_sheds_and_powers_on() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = vault_with_heavy_inv2(&mut scenario);
    check_in(&mut scenario, hub_id, ship_id, 10);
    set_desired(&mut scenario, hub_id, INV2, true);
    assert!(!grid_on(&mut scenario, hub_id));
    in_one_session(&mut scenario, hub_id, vector[OP_SHED, OP_GRID], vector[INV2, 0]);
    assert!(grid_on(&mut scenario, hub_id));
    check_out(&mut scenario, hub_id, ship_id, 5);
    scenario.end();
}

/// A vault with everything switched off comes back in one transaction.
#[test]
fun one_session_brings_a_dead_vault_back() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    power_down(&mut scenario, hub_id);
    assert!(!grid_on(&mut scenario, hub_id));
    in_one_session(
        &mut scenario,
        hub_id,
        vector[OP_FUEL_BAY, OP_GENERATOR, OP_INVENTORY, OP_GRID],
        vector[FUEL_BAY_ID, GENERATOR_ID, INV, 0],
    );
    assert!(grid_on(&mut scenario, hub_id));
    check_in(&mut scenario, hub_id, ship_id, 10);
    scenario.end();
}

/// A session keeps the overload check.
#[test, expected_failure(abort_code = upkeep::EWouldOverload)]
fun a_session_cannot_trip_the_grid() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = vault_with_heavy_inv2(&mut scenario);
    in_one_session(&mut scenario, hub_id, vector[OP_INVENTORY], vector[INV2]);
    abort
}

/// A session borrows one vault's cap and works on that vault only.
#[test, expected_failure(abort_code = upkeep::EWrongSession)]
fun a_session_is_for_one_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let other_id = build_creation(&mut scenario, 8, STRANGER);
    ts::next_tx(&mut scenario, STRANGER);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut other = ts::take_shared_by_id<Entity>(&scenario, other_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let (pending, _operator) = receipt::create_vault_with_held_cap(
        &mut registry,
        &mut other,
        cap,
        INV,
        scenario.ctx(),
    );
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let session = upkeep::open_session(&registry, &mut config, ticket);
    upkeep::session_power_on(
        &registry,
        &session,
        receipt::pending_vault_config(&pending),
        &mut other,
        string::utf8(b"set_power_grid"),
        &clock,
        scenario.ctx(),
    );
    abort
}

#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_opens_no_session() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    retire_this_version(&mut scenario);
    in_one_session(&mut scenario, hub_id, vector[OP_GRID], vector[0]);
    abort
}

/// A `Session` opened through a later version is the same type, so each
/// session call checks its own version too.
#[test, expected_failure(abort_code = vault::EVersionRetired)]
fun retired_version_runs_nothing_in_a_later_session() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    ts::next_tx(&mut scenario, STRANGER);
    let mut registry = ts::take_shared<VaultRegistry>(&scenario);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    let session = upkeep::open_session(&registry, &mut config, ticket);
    vault::set_min_version_for_testing(&mut registry, vault::version() + 1);
    upkeep::session_power_on(
        &registry,
        &session,
        &config,
        &mut hub,
        string::utf8(b"set_power_grid"),
        &clock,
        scenario.ctx(),
    );
    abort
}
