/// Upkeep for a receipt vault, whose owner cap is in the vault's custody.
///
/// Each function runs one game-defined power action on the vault entity and
/// meets the permission its handler pushes as the owner, with the custodied
/// cap. The cap is lent and returned inside the call.
///
/// Switching things on is open to anyone, so a holder can bring a vault back
/// after the grid trips. Switching an Inventory on aborts if the online
/// generators can't carry it, so no one can trip the grid that way. Switching
/// off, and choosing who may run the structure from the game client, need the
/// `OperatorCap`, with one exception: while the grid wants more Firm power than
/// its generators give, anyone may switch off an Inventory that backs the
/// vault, to bring the grid back.
///
/// Each call borrows the cap through its own `Receiving` ticket, which works
/// once a transaction. To make several in one, open a `Session`.
///
/// `action` is the name the game gave the power action on this entity (on the
/// `dev` deployment: `set_power_grid`, `set_generator`, `set_fuel_bay`,
/// `set_desired_state`). Any other action aborts in the handler or leaves the
/// request incomplete.
module warehouse_receipts::upkeep;

use core::{
    access,
    access_cap::{AccessCap, ReturnReceipt},
    entity::Entity,
    manifest::{Manifest, ManifestCap},
    request::Request
};
use power::{
    grid_fuel::{Self, OperateFuelBay},
    grid_generator::{Self, OperateGenerator},
    grid_load::{Self, OperateModule},
    power_grid::{Self, SwitchGrid}
};
use std::string::String;
use sui::{clock::Clock, transfer::Receiving};
use warehouse_receipts::{receipt, vault::{OperatorCap, VaultConfig, VaultRegistry}};

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Vault is bound to a different entity";
#[error(code = 1)]
const EInventoryNotEnabled: vector<u8> = b"Inventory does not back this vault's receipts";
#[error(code = 2)]
const EWouldOverload: vector<u8> = b"The online generators cannot carry this Inventory";
#[error(code = 3)]
const ENotOverloaded: vector<u8> = b"The grid is not overloaded, or this does not lighten it";
#[error(code = 4)]
const EWrongSession: vector<u8> = b"This upkeep session is for a different vault";

// === Structs ===

/// The vault's owner cap, lent for several upkeep calls in one transaction.
/// The cap comes in as a `Receiving` ticket, which works once a transaction, so
/// the calls that take a ticket cannot be combined. Open a session instead, make
/// any of the `session_*` calls, which are those that anyone may make, and
/// close it before the transaction ends. Nothing else can use the cap.
public struct Session {
    vault_config_id: ID,
    cap: AccessCap,
    borrowed: ReturnReceipt,
}

// === Public Functions: anyone ===

/// Switch the vault's grid on.
public fun power_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    power_grid::set_power_grid(entity, &mut req, true, clock);
    finish(config, entity, req, cap);
}

/// Bring a generator online.
public fun generator_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    generator_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    grid_generator::set_generator(entity, &mut req, generator_id, true, clock);
    finish(config, entity, req, cap);
}

/// Bring a fuel bay online.
public fun fuel_bay_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    fuel_bay_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    grid_fuel::set_fuel_bay(entity, &mut req, fuel_bay_id, true, clock);
    finish(config, entity, req, cap);
}

/// Ask for the vault's primary Inventory to be powered. Only that module.
public fun inventory_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let inventory_id = config.inventory_id();
    let mut req = start(config, entity, action, ctx);
    switch_inventory_on(config, entity, &mut req, inventory_id, clock);
    finish(config, entity, req, cap);
}

/// `inventory_on` for any Inventory that backs the vault's receipts.
public fun enabled_inventory_on(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    inventory_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    let mut req = start(config, entity, action, ctx);
    switch_inventory_on(config, entity, &mut req, inventory_id, clock);
    finish(config, entity, req, cap);
}

/// Switch off Inventory `inventory_id`, which must back the vault's receipts,
/// while the grid wants more Firm power than its generators give, as happens if
/// someone runs version 1's `inventory_on`. Aborts unless the grid is overloaded
/// and this lowers its Firm load. Call `power_on` once it fits again, or do
/// both in one transaction with a `Session`.
public fun shed_inventory(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    inventory_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    let mut req = start(config, entity, action, ctx);
    shed(config, entity, &mut req, inventory_id, clock);
    finish(config, entity, req, cap);
}

// === Public Functions: anyone, several calls in one transaction ===

/// Borrow the vault's owner cap for `session_*` calls. `close_session` returns it.
public fun open_session(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    ticket: Receiving<AccessCap>,
): Session {
    registry.assert_current();
    config.assert_not_reclaimed();
    let (cap, borrowed) = config.lend_cap(ticket);
    Session { vault_config_id: object::id(config), cap, borrowed }
}

/// Give the owner cap back to the vault.
public fun close_session(session: Session, config: &mut VaultConfig) {
    let Session { vault_config_id, cap, borrowed } = session;
    assert!(vault_config_id == object::id(config), EWrongSession);
    config.take_back_cap(cap, borrowed);
}

/// `power_on` in a session.
public fun session_power_on(
    registry: &VaultRegistry,
    session: &Session,
    config: &VaultConfig,
    entity: &mut Entity,
    action: String,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_in(registry, session, config, entity, action, ctx);
    power_grid::set_power_grid(entity, &mut req, true, clock);
    complete(entity, req, &session.cap);
}

/// `generator_on` in a session.
public fun session_generator_on(
    registry: &VaultRegistry,
    session: &Session,
    config: &VaultConfig,
    entity: &mut Entity,
    action: String,
    generator_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_in(registry, session, config, entity, action, ctx);
    grid_generator::set_generator(entity, &mut req, generator_id, true, clock);
    complete(entity, req, &session.cap);
}

/// `fuel_bay_on` in a session.
public fun session_fuel_bay_on(
    registry: &VaultRegistry,
    session: &Session,
    config: &VaultConfig,
    entity: &mut Entity,
    action: String,
    fuel_bay_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_in(registry, session, config, entity, action, ctx);
    grid_fuel::set_fuel_bay(entity, &mut req, fuel_bay_id, true, clock);
    complete(entity, req, &session.cap);
}

/// `enabled_inventory_on` in a session.
public fun session_inventory_on(
    registry: &VaultRegistry,
    session: &Session,
    config: &VaultConfig,
    entity: &mut Entity,
    action: String,
    inventory_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_in(registry, session, config, entity, action, ctx);
    switch_inventory_on(config, entity, &mut req, inventory_id, clock);
    complete(entity, req, &session.cap);
}

/// `shed_inventory` in a session.
public fun session_shed_inventory(
    registry: &VaultRegistry,
    session: &Session,
    config: &VaultConfig,
    entity: &mut Entity,
    action: String,
    inventory_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_in(registry, session, config, entity, action, ctx);
    shed(config, entity, &mut req, inventory_id, clock);
    complete(entity, req, &session.cap);
}

// === Public Functions: operator ===

/// Switch the vault's grid on or off.
public fun set_power_grid(
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    on: bool,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    let mut req = start(config, entity, action, ctx);
    power_grid::set_power_grid(entity, &mut req, on, clock);
    finish(config, entity, req, cap);
}

/// Let the characters on `manifest` run the structure's power from the game
/// client. Only the four power permissions are pointed at it. Cargo
/// permissions are never touched, and the manifest is never attached as the
/// entity's main manifest, which would cover every permission without a rule.
public fun follow_manifest_for_power(
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    manifest: &Manifest,
    manifest_cap: &ManifestCap,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let (cap, receipt) = config.lend_cap(ticket);
    let none = option::none();

    let mut req = access::set_list_rule<SwitchGrid>(entity, none, manifest, manifest_cap, ctx);
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_list_rule<OperateGenerator>(
        entity,
        none,
        manifest,
        manifest_cap,
        ctx,
    );
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_list_rule<OperateFuelBay>(entity, none, manifest, manifest_cap, ctx);
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_list_rule<OperateModule>(entity, none, manifest, manifest_cap, ctx);
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);

    config.take_back_cap(cap, receipt);
}

// === Private Functions ===

fun start(config: &VaultConfig, entity: &mut Entity, action: String, ctx: &mut TxContext): Request {
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    entity.interact(action, ctx)
}

/// `start` in `session`, which every version but the latest may be retired from.
fun start_in(
    registry: &VaultRegistry,
    session: &Session,
    config: &VaultConfig,
    entity: &mut Entity,
    action: String,
    ctx: &mut TxContext,
): Request {
    // A `Session` opened through a later version is the same type: each call
    // checks its own version.
    registry.assert_current();
    assert!(session.vault_config_id == object::id(config), EWrongSession);
    start(config, entity, action, ctx)
}

/// Switch on Inventory `inventory_id`, which must back the vault's receipts.
/// Aborts if that asks for more Firm power than the online generators give and
/// adds to the Firm load.
fun switch_inventory_on(
    config: &VaultConfig,
    entity: &mut Entity,
    req: &mut Request,
    inventory_id: u64,
    clock: &Clock,
) {
    assert_backs(config, entity, inventory_id);
    let before = power_grid::power_grid(entity).desired_firm_mw();
    grid_load::set_desired_state(entity, req, inventory_id, true, clock);
    let grid = power_grid::power_grid(entity);
    let after = grid.desired_firm_mw();
    assert!(after <= grid.capacity_mw() || after <= before, EWouldOverload);
}

/// Switch off Inventory `inventory_id`, which must back the vault's receipts,
/// if the grid is overloaded and that lowers its Firm load.
fun shed(
    config: &VaultConfig,
    entity: &mut Entity,
    req: &mut Request,
    inventory_id: u64,
    clock: &Clock,
) {
    assert_backs(config, entity, inventory_id);
    let before = power_grid::power_grid(entity).desired_firm_mw();
    grid_load::set_desired_state(entity, req, inventory_id, false, clock);
    let grid = power_grid::power_grid(entity);
    assert!(before > grid.capacity_mw() && grid.desired_firm_mw() < before, ENotOverloaded);
}

fun assert_backs(config: &VaultConfig, entity: &Entity, inventory_id: u64) {
    assert!(
        receipt::enabled_inventories(config, entity).contains(&inventory_id),
        EInventoryNotEnabled,
    );
}

/// Meet the permission the handler just pushed with the owner cap, then complete.
fun complete(entity: &mut Entity, mut req: Request, cap: &AccessCap) {
    access::verify_owner(entity, &mut req, cap);
    entity.complete_request(req);
}

/// Meet the permission the handler just pushed as the owner, then complete.
fun finish(
    config: &mut VaultConfig,
    entity: &mut Entity,
    req: Request,
    ticket: Receiving<AccessCap>,
) {
    let (cap, receipt) = config.lend_cap(ticket);
    complete(entity, req, &cap);
    config.take_back_cap(cap, receipt);
}
