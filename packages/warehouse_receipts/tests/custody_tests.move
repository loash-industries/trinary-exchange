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
    entity::Entity,
    test_helpers::take_acl
};
use inventory::inventory as inv;
use multicoin::multicoin::{Self, Balance, Collection};
use power::{grid_load, power_grid};
use std::string;
use sui::{clock, event, test_scenario as ts};
use variant::variant::VariantKey;
use warehouse_receipts::{
    custody,
    port,
    receipt,
    receipt_tests::{
        admin_action,
        build_creation,
        check_in,
        create_vault,
        ensure_admin_sponsors,
        lens_key,
        list_stranger_for_power,
        next_tx_game_sponsored,
        ore_key,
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
const LENS_ASSET: u64 = (7 << 32) | 55;
const ORE_ASSET: u64 = (3 << 32) | 77;
const KG: u64 = 1_000_000_000;

// === Helpers ===

/// The game installs a second Inventory on the hub, as its server may at any time.
fun install_inv2(scenario: &mut ts::Scenario, hub_id: ID) {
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
        DRAW,
        power_grid::firm(),
        0,
        0,
        true,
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
    ts::next_tx(scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    custody::add_inventory(&mut config, &mut hub, ticket, INV2, scenario.ctx());
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// PLAYER checks `quantity` base units of `asset_id` in to the hub's `inventory_id`.
fun check_in_to(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    inventory_id: u64,
    asset_id: u64,
    quantity: u64,
) {
    ts::next_tx(scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let balance = port::check_in_to(
        &config,
        &mut collection,
        &mut hub,
        inventory_id,
        &mut ship,
        &cap,
        INV,
        asset_id,
        quantity,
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

/// PLAYER redeems `amount` LENS of their latest receipt from the hub's `inventory_id`.
fun check_out_from(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    inventory_id: u64,
    amount: u64,
) {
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
    port::check_out_from(
        &config,
        &mut collection,
        &mut hub,
        inventory_id,
        part,
        &lens,
        &mut ship,
        &cap,
        INV,
        &clock,
        scenario.ctx(),
    );
    if (balance.value() == 0) balance.destroy_zero()
    else transfer::public_transfer(balance, PLAYER);
    clock.destroy_for_testing();
    ts::return_immutable(lens);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

fun set_deposits(scenario: &mut ts::Scenario, hub_id: ID, open: bool) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    if (open) custody::open_deposits(&mut config, &operator, &mut hub, ticket, scenario.ctx())
    else custody::close_deposits(&mut config, &operator, &mut hub, ticket, scenario.ctx());
    ts::return_to_sender(scenario, operator);
    ts::return_shared(hub);
    ts::return_shared(config);
}

/// OPERATOR takes the hub's cap back to their wallet.
fun reclaim(scenario: &mut ts::Scenario, hub_id: ID, asset_ids: vector<u64>) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    custody::reclaim(
        &mut config,
        operator,
        &collection,
        &mut hub,
        ticket,
        asset_ids,
        OPERATOR,
        scenario.ctx(),
    );
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

/// The holder of an `OperatorCap`, `sender`, renounces reclaiming the hub's vault.
fun renounce(scenario: &mut ts::Scenario, sender: address) {
    ts::next_tx(scenario, sender);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    custody::renounce_reclaim(&mut config, &operator);
    assert!(config.reclaim_renounced());
    ts::return_to_sender(scenario, operator);
    ts::return_shared(config);
}

/// OPERATOR, holding the hub's cap again, resumes the vault.
fun resume(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let operator = custody::resume_vault_with_held_cap(
        &mut config,
        &collection,
        &mut hub,
        cap,
        INV,
        scenario.ctx(),
    );
    transfer::public_transfer(operator, OPERATOR);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

/// Anyone records the receipt unit of LENS or ORE.
fun record_unit(scenario: &mut ts::Scenario, key: VariantKey) {
    ts::next_tx(scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let item_variant = take_variant(scenario, key);
    custody::record_unit(&mut config, &item_variant);
    ts::return_immutable(item_variant);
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

// === Several Inventories ===

/// A vault covers every Inventory installed when it is created, and a receipt
/// redeems from any of them, whichever it was minted for.
#[test]
fun receipts_redeem_from_every_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);

    check_in(&mut scenario, hub_id, ship_id, 10);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 10);
    check_in_to(&mut scenario, hub_id, ship_id, INV, LENS_ASSET, 6);
    ts::next_tx(&mut scenario, PLAYER);
    let first = ts::take_from_sender<Balance>(&scenario);
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 30);
    // 36 receipts, 6 of them in INV: solvent only if both are counted.
    assert_lens(&mut scenario, hub_id, 6, 30);

    // The receipt minted for INV is redeemed from INV2.
    ts::next_tx(&mut scenario, PLAYER);
    let second = ts::take_from_sender<Balance>(&scenario);
    ts::return_to_address(PLAYER, first);
    check_out_from(&mut scenario, hub_id, ship_id, INV2, 6);
    assert_lens(&mut scenario, hub_id, 6, 24);

    // The other, for 30, is more than either holds: it redeems from both.
    ts::return_to_address(PLAYER, second);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 6);
    check_out_from(&mut scenario, hub_id, ship_id, INV2, 24);
    assert_lens(&mut scenario, hub_id, 0, 0);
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
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 20);
    assert_lens(&mut scenario, hub_id, 10, 20);

    // It can be powered like the primary one.
    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::enabled_inventory_on(
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_desired_state"),
        INV2,
        &clock,
        scenario.ctx(),
    );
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
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 20);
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

/// The operator can gather stock in one Inventory; the total does not change.
#[test]
fun operator_moves_stock_between_inventories() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    install_inv2(&mut scenario, hub_id);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    custody::move_stock(
        &config,
        &operator,
        &mut hub,
        INV,
        INV2,
        LENS_ASSET,
        7,
        &clock,
        scenario.ctx(),
    );
    let moved = event::events_by_type<custody::StockMovedEvent>();
    assert!(moved.length() == 1);
    let (entity_id, asset_id, key, quantity, from, to) = custody::stock_moved_fields(&moved[0]);
    assert!(entity_id == hub_id && asset_id == LENS_ASSET && key == lens_key());
    assert!(quantity == 7 && from == INV && to == INV2);
    clock.destroy_for_testing();
    ts::return_to_sender(&scenario, operator);
    ts::return_shared(hub);
    ts::return_shared(config);
    assert_lens(&mut scenario, hub_id, 3, 7);
    scenario.end();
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

/// A vault from version 1 keeps working, and gets docking, more Inventories and
/// reclaim without being created again.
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
    custody::open_docking(&mut config, &mut hub, ticket, scenario.ctx());
    assert!(event::events_by_type<custody::DockingOpenedEvent>().length() == 1);
    ts::return_shared(hub);
    ts::return_shared(config);
    dock_new_ship(&mut scenario, hub_id);

    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 10);
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 5);
    check_out_from(&mut scenario, hub_id, ship_id, INV2, 5);
    reclaim(&mut scenario, hub_id, vector[]);

    ts::next_tx(&mut scenario, OPERATOR);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(hub.policy().rules().is_empty() && hub.owner_action_names().is_empty());
    ts::return_shared(hub);
    scenario.end();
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
    check_out_from(&mut scenario, hub_id, ship_id, INV, 4);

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
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 2);
    assert_lens(&mut scenario, hub_id, 7, 2);
    scenario.end();
}

#[test, expected_failure(abort_code = receipt::EDepositsNotEnabled)]
fun closed_vault_refuses_deposits() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    check_in(&mut scenario, hub_id, ship_id, 10);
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

    reclaim(&mut scenario, hub_id, vector[LENS_ASSET]);
    let reclaimed = event::events_by_type<custody::VaultReclaimedEvent>();
    assert!(reclaimed.length() == 1);
    let (entity_id, owed, new_owner) = custody::reclaimed_fields(&reclaimed[0]);
    assert!(entity_id == hub_id && owed == vector[LENS_ASSET] && new_owner == OPERATOR);

    // Recorded while reclaimed, under the entity the vault belongs to, and once.
    record_unit(&mut scenario, lens_key());
    let recorded = event::events_by_type<custody::UnitRecordedEvent>();
    assert!(recorded.length() == 1);
    let (entity_id, asset_id, unit) = custody::unit_recorded_fields(&recorded[0]);
    assert!(entity_id == hub_id && asset_id == LENS_ASSET && unit == 1);
    record_unit(&mut scenario, lens_key());
    assert!(event::events_by_type<custody::UnitRecordedEvent>().is_empty());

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
    check_out_from(&mut scenario, hub_id, ship_id, INV, 10);

    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let collection_id = config.collection_id();
    ts::return_shared(config);
    let old_operator = ts::most_recent_id_for_sender<OperatorCap>(&scenario).destroy_some();

    reclaim(&mut scenario, hub_id, vector[]);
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

    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 20);
    assert_lens(&mut scenario, hub_id, 0, 20);
    scenario.end();
}

/// The owner cannot leave without the claims being written down.
#[test, expected_failure(abort_code = custody::EStockNotListed)]
fun reclaim_refuses_unlisted_stock() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    reclaim(&mut scenario, hub_id, vector[]);
    abort
}

/// Nor does listing an unowed item twice to make up the number.
#[test, expected_failure(abort_code = sui::vec_set::EKeyAlreadyExists)]
fun reclaim_refuses_a_repeated_asset() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    burn_receipt(&mut scenario);
    check_in_to(&mut scenario, hub_id, ship_id, INV, ORE_ASSET, KG);
    reclaim(&mut scenario, hub_id, vector[LENS_ASSET, LENS_ASSET]);
    abort
}

/// Stock owed in a second Inventory counts as much as in the primary one.
#[test, expected_failure(abort_code = custody::EStockNotListed)]
fun reclaim_checks_every_inventory() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 10);
    reclaim(&mut scenario, hub_id, vector[]);
    abort
}

/// Items whose receipts were burned without redeeming are not owed to anyone.
#[test]
fun burned_receipts_are_not_owed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    stock_ship_ore(&mut scenario, ship_id, 2 * KG);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    burn_receipt(&mut scenario);
    check_in_to(&mut scenario, hub_id, ship_id, INV, ORE_ASSET, KG);
    burn_receipt(&mut scenario);
    reclaim(&mut scenario, hub_id, vector[LENS_ASSET, ORE_ASSET]);

    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    assert!(config.is_reclaimed() && config.owed_assets().is_empty());
    ts::return_shared(config);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(inv::balance_of(&hub, INV, ore_key()) == KG);
    assert!(ts::has_most_recent_for_sender<AccessCap>(&scenario));
    ts::return_shared(hub);
    scenario.end();
}

/// With the cap out, the owner can rebuild the vault's action, whose
/// requirements are public. It still mints nothing: a receipt for items the
/// owner can take back out would have no backing.
#[test, expected_failure(abort_code = receipt::EWrongEntity)]
fun reclaimed_vault_cannot_mint() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id, vector[]);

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
    reclaim(&mut scenario, hub_id, vector[]);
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
    let collection = ts::take_shared<Collection>(&scenario);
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
    custody::reclaim(
        &mut config,
        operator,
        &collection,
        &mut hub,
        ticket,
        vector[],
        STRANGER,
        scenario.ctx(),
    );
    abort
}

// === Renouncing reclaim ===

/// Renounced, the cap stays put even with nothing owed.
#[test, expected_failure(abort_code = custody::EReclaimRenounced)]
fun renounced_vault_cannot_be_reclaimed() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    renounce(&mut scenario, OPERATOR);
    reclaim(&mut scenario, hub_id, vector[]);
    abort
}

/// Nor by whoever gets the `OperatorCap` next.
#[test, expected_failure(abort_code = custody::EReclaimRenounced)]
fun new_operator_cannot_reclaim_a_renounced_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    // The hub was reclaimed and resumed before: that OperatorCap renounces too.
    reclaim(&mut scenario, hub_id, vector[]);
    resume(&mut scenario, hub_id);
    renounce(&mut scenario, OPERATOR);
    ts::next_tx(&mut scenario, OPERATOR);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    transfer::public_transfer(operator, STRANGER);

    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let collection = ts::take_shared<Collection>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    custody::reclaim(
        &mut config,
        operator,
        &collection,
        &mut hub,
        ticket,
        vector[],
        STRANGER,
        scenario.ctx(),
    );
    abort
}

/// Everything but reclaim goes on: an operator can renounce on a vault already
/// in use (here from version 1), add Inventories, and close and reopen deposits.
#[test]
fun renounced_vault_keeps_working() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    as_version_1(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    renounce(&mut scenario, OPERATOR);

    install_inv2(&mut scenario, hub_id);
    add_inv2(&mut scenario, hub_id);
    set_deposits(&mut scenario, hub_id, false);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 4);
    set_deposits(&mut scenario, hub_id, true);
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 5);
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
    custody::renounce_reclaim(&mut config, &operator);
    abort
}

// === Resume ===

/// The owner may not leave a way in: here, withdrawing for anyone.
#[test, expected_failure(abort_code = receipt::EPolicyNotClean)]
fun resume_refuses_a_loosened_policy() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    reclaim(&mut scenario, hub_id, vector[]);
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
    reclaim(&mut scenario, hub_id, vector[]);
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
    reclaim(&mut scenario, hub_id, vector[LENS_ASSET]);

    ts::next_tx(&mut scenario, OPERATOR);
    let config = ts::take_shared<VaultConfig>(&scenario);
    assert!(config.owed_assets() == vector[LENS_ASSET]);
    ts::return_shared(config);

    install_inv2(&mut scenario, hub_id);
    record_unit(&mut scenario, lens_key());
    resume(&mut scenario, hub_id);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 4);
    assert_lens(&mut scenario, hub_id, 6, 0);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 6);
    check_in_to(&mut scenario, hub_id, ship_id, INV2, LENS_ASSET, 3);
    assert_lens(&mut scenario, hub_id, 0, 3);
    scenario.end();
}

/// Between reclaim and resume a receipt redeems nothing.
#[test, expected_failure(abort_code = receipt::EWrongEntity)]
fun reclaimed_vault_does_not_redeem() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    reclaim(&mut scenario, hub_id, vector[LENS_ASSET]);
    check_out_from(&mut scenario, hub_id, ship_id, INV, 10);
    abort
}

/// 2 kg claimed, 0.5 kg taken by the owner. What is left, 1.5 * 10^9 base units,
/// is far more than the 20_000 receipt units outstanding: the check must
/// compare base units.
fun reclaim_and_take_ore(scenario: &mut ts::Scenario): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    stock_ship_ore(scenario, ship_id, 2 * KG);
    create_vault(scenario, hub_id);
    check_in_to(scenario, hub_id, ship_id, INV, ORE_ASSET, 2 * KG);
    reclaim(scenario, hub_id, vector[ORE_ASSET]);
    take_ore_from_hub(scenario, hub_id, ship_id, KG / 2);
    record_unit(scenario, ore_key());
    (hub_id, ship_id)
}

/// New depositors would otherwise pay the old holders.
#[test, expected_failure(abort_code = custody::EClaimsNotCovered)]
fun resume_refuses_while_old_receipts_are_not_covered() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = reclaim_and_take_ore(&mut scenario);
    resume(&mut scenario, hub_id);
    abort
}

/// Receipts given up meanwhile are no longer a claim.
#[test]
fun resume_counts_only_receipts_still_outstanding() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _) = reclaim_and_take_ore(&mut scenario);
    // PLAYER burns 0.5 kg of the 2 kg: 1.5 kg claimed, 1.5 kg held.
    ts::next_tx(&mut scenario, PLAYER);
    let mut collection = ts::take_shared<Collection>(&scenario);
    let mut balance = ts::take_from_sender<Balance>(&scenario);
    let part = balance.split(5_000, scenario.ctx());
    multicoin::burn(&mut collection, part, scenario.ctx());
    ts::return_to_sender(&scenario, balance);
    ts::return_shared(collection);
    resume(&mut scenario, hub_id);
    scenario.end();
}

#[test, expected_failure(abort_code = vault::EUnitNotRecorded)]
fun resume_refuses_an_unrecorded_unit() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    reclaim(&mut scenario, hub_id, vector[LENS_ASSET]);
    resume(&mut scenario, hub_id);
    abort
}
