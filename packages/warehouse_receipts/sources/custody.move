/// What happens to a vault after it is created: enabling more Inventories,
/// closing it to deposits, and handing the entity's owner cap back.
///
/// The owner cap passes every access check, so whoever holds it can empty the
/// entity. The operator gets it back in one of two ways:
/// - `reclaim`, at once, when no receipt is left on anything the vault holds;
/// - `announce_reclaim`, then `finish_reclaim` once `NOTICE_MS` have passed,
///   whatever is still outstanding. The notice closes deposits, opens docking
///   and takes away the `OperatorCap` and every power permission the operator
///   had given out, so nobody but the game admin can switch the vault off while
///   holders redeem, and anyone can switch it on. It does not add fuel: a grid
///   that runs dry trips, and redemptions stop until someone, anyone, refuels it
///   and calls `upkeep::power_on`.
///
/// While the cap is out the vault is inert: nothing mints, redeems or runs
/// upkeep (see `vault`). Receipts still outstanding are then only as good as the
/// owner. `resume_vault` takes the cap back under the same checks as
/// `create_vault`, on the same collection, and only if the entity again holds
/// every item those receipts claim. So an owner can take the entity out, have a
/// module installed and resume, with holders whole; one who removes the items
/// cannot run a vault on that entity again until the claims are covered.
module warehouse_receipts::custody;

use core::{
    access,
    access_cap::{Self, AccessCap, ReturnReceipt},
    docking::Dock,
    entity::Entity
};
use inventory::inventory::{Self, CargoIn, CargoOut, Inventory};
use multicoin::multicoin::Collection;
use power::{
    grid_fuel::{OperateFuelBay, Refuel},
    grid_generator::OperateGenerator,
    grid_load::OperateModule,
    power_grid::SwitchGrid
};
use sui::{clock::Clock, event, transfer::Receiving, vec_set};
use variant::variant::Variant;
use warehouse_receipts::{receipt, vault::{Self, OperatorCap, VaultConfig}};

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Vault is bound to a different entity";
#[error(code = 1)]
const ENoInventory: vector<u8> = b"Entity has no Inventory at this component id";
#[error(code = 2)]
const EAlreadyEnabled: vector<u8> = b"Inventory already backs this vault's receipts";
#[error(code = 3)]
const EDepositsClosed: vector<u8> = b"Vault is already closed to deposits";
#[error(code = 4)]
const EDepositsOpen: vector<u8> = b"Vault is already open to deposits";
#[error(code = 5)]
const EWrongCollection: vector<u8> = b"Collection is not this vault's collection";
#[error(code = 6)]
const EReceiptsOutstanding: vector<u8> =
    b"Receipts are outstanding: give notice, or wait for it to run out";
#[error(code = 7)]
const EStockNotListed: vector<u8> = b"asset_ids must list every item the vault holds";
#[error(code = 8)]
const EWrongNotice: vector<u8> = b"ReclaimNotice belongs to a different vault";
#[error(code = 9)]
const EClaimsNotCovered: vector<u8> = b"Entity holds less than the outstanding receipts claim";

// === Constants ===

/// How long holders have to redeem after `announce_reclaim`: 7 days. A notice
/// keeps the date it was given, whatever a later version puts here.
const NOTICE_MS: u64 = 7 * 24 * 60 * 60 * 1000;

// === Structs ===

/// The operator's place while a vault is under notice: whoever holds it can
/// finish or cancel the reclaim. Stands in for the `OperatorCap`.
public struct ReclaimNotice has key, store {
    id: UID,
    vault_id: ID,
}

// === Events ===

public struct DepositsOpenChangedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    open: bool,
}

/// The owner takes the entity back from `reclaimable_at_ms` on, whatever
/// receipts are still outstanding.
public struct ReclaimAnnouncedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    collection_id: ID,
    notice_id: ID,
    reclaimable_at_ms: u64,
}

public struct ReclaimCancelledEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    collection_id: ID,
    /// The vault's new `OperatorCap`.
    operator_cap_id: ID,
}

/// The entity's owner cap left the vault for `new_owner`.
public struct VaultReclaimedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    collection_id: ID,
    access_cap_id: ID,
    /// Assets with receipts still outstanding, which the vault no longer backs.
    owed: vector<u64>,
    new_owner: address,
}

/// The entity's owner cap is back in the vault's custody.
public struct VaultResumedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    collection_id: ID,
    inventory_id: u64,
    operator_cap_id: ID,
}

// === Public Functions: anyone ===

/// Let Inventory `inventory_id`, e.g. one the game installed after the vault was
/// created, back the vault's receipts. Items already in it become vault stock
/// that no receipt was minted for.
public fun add_inventory(
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    inventory_id: u64,
    ctx: &mut TxContext,
) {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(entity.has_component_with_type<Inventory>(inventory_id), ENoInventory);
    let add_redeem = !entity.has_owner_action(receipt::redeem_action_for(config, inventory_id));
    let add_deposit =
        entity.has_owner_action(receipt::deposit_action())
        && !entity.has_owner_action(receipt::deposit_action_for(config, inventory_id));
    assert!(add_redeem || add_deposit, EAlreadyEnabled);

    let (cap, borrowed) = config.lend_cap(ticket);
    if (add_deposit) receipt::enable_deposits(config, entity, &cap, inventory_id, ctx);
    if (add_redeem) receipt::enable_redeem(config, entity, &cap, inventory_id, ctx);
    // A vault created by version 1 has cargo rules for its first Inventory only.
    receipt::set_cargo_rules(entity, &cap, ctx);
    config.take_back_cap(cap, borrowed);
}

/// Let anyone dock at the vault. Only a vault created by version 1 needs it.
public fun open_docking(
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let (cap, borrowed) = config.lend_cap(ticket);
    receipt::open_docking(entity, &cap, ctx);
    config.take_back_cap(cap, borrowed);
}

/// Keep `variant`'s receipt unit on the vault. `resume_vault` needs it for every
/// asset in `vault::owed_assets`; call this first, in the same transaction or earlier.
public fun record_unit(config: &mut VaultConfig, variant: &Variant) {
    config.record_unit(variant);
}

// === Public Functions: operator ===

/// Stop new receipts. Outstanding ones still redeem.
public fun close_deposits(
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(entity.has_owner_action(receipt::deposit_action()), EDepositsClosed);
    let (cap, borrowed) = config.lend_cap(ticket);
    disable_deposits(entity, &cap, ctx);
    config.take_back_cap(cap, borrowed);
    emit_deposits_open(config, false);
}

/// Take deposits again, into every Inventory that backs the vault's receipts.
public fun open_deposits(
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(!entity.has_owner_action(receipt::deposit_action()), EDepositsOpen);
    let (cap, borrowed) = config.lend_cap(ticket);
    // The primary action also marks the vault as open, so it comes back even if
    // the game has uninstalled the primary Inventory.
    let primary = config.inventory_id();
    receipt::enable_deposits(config, entity, &cap, primary, ctx);
    receipt::enabled_inventories(config, entity).do!(
        |id| if (id != primary) receipt::enable_deposits(config, entity, &cap, id, ctx),
    );
    config.take_back_cap(cap, borrowed);
    emit_deposits_open(config, true);
}

/// Move `quantity` base units of `asset_id` between two of the vault's
/// Inventories, e.g. to gather a stack a large receipt can redeem from at once.
/// Needs deposits open; a closed vault can open, move and close in one transaction.
public fun move_stock(
    config: &VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    from_inventory_id: u64,
    to_inventory_id: u64,
    asset_id: u64,
    quantity: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let key = config.asset_key(asset_id);
    let item = receipt::free_item(config, entity, from_inventory_id, key, quantity, clock, ctx);
    receipt::lock_item(config, entity, to_inventory_id, item, clock, ctx);
}

/// Take the entity's owner cap back out of the vault, to `new_owner`: a wallet,
/// or the address of the owner's Character, where the game keeps structure caps.
/// A wrong address loses the structure.
///
/// `asset_ids` must list every item in the vault's Inventories (empty when they
/// are empty). Aborts if a receipt is outstanding for any of them; see
/// `announce_reclaim`. Items with no receipts, e.g. after a holder burned
/// theirs, go back to the owner with the entity.
///
/// The vault's actions and access rules are removed, so the entity is as it was
/// before `create_vault`. The `OperatorCap` is deleted: `resume_vault` gives a
/// new one to whoever owns the entity then. The hub-share payout address stays
/// as it is until that operator changes it.
public fun reclaim(
    config: &mut VaultConfig,
    operator: OperatorCap,
    collection: &Collection,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    asset_ids: vector<u64>,
    new_owner: address,
    ctx: &mut TxContext,
) {
    config.assert_operator(&operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let owed = owed_of(config, collection, entity, asset_ids);
    assert!(owed.is_empty(), EReceiptsOutstanding);
    vault::destroy_operator(operator);
    release(config, entity, ticket, owed, new_owner, ctx);
}

/// Give holders `NOTICE_MS` to redeem before the owner takes the entity back.
/// Deposits close, and the vault can no longer be switched off from the
/// operator's side. The `OperatorCap` is deleted, so claim or re-point the hub
/// share first; the returned `ReclaimNotice` finishes or cancels the reclaim.
public fun announce_reclaim(
    config: &mut VaultConfig,
    operator: OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    clock: &Clock,
    ctx: &mut TxContext,
): ReclaimNotice {
    config.assert_operator(&operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let (cap, borrowed) = config.lend_cap(ticket);
    disable_deposits(entity, &cap, ctx);
    clear_power_rules(entity, &cap, ctx);
    // A vault created by version 1 does not let holders dock.
    receipt::open_docking(entity, &cap, ctx);
    config.take_back_cap(cap, borrowed);
    // Version 1's `upkeep` takes any `OperatorCap` of the vault to switch it off.
    vault::destroy_operator(operator);

    let reclaimable_at_ms = clock.timestamp_ms() + NOTICE_MS;
    config.set_notice(reclaimable_at_ms);
    let notice = ReclaimNotice { id: object::new(ctx), vault_id: object::id(config) };
    event::emit(ReclaimAnnouncedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        collection_id: config.collection_id(),
        notice_id: object::id(&notice),
        reclaimable_at_ms,
    });
    notice
}

/// Withdraw the notice. Deposits stay closed until `open_deposits`, with the
/// `OperatorCap` this returns.
public fun cancel_reclaim(
    config: &mut VaultConfig,
    notice: ReclaimNotice,
    ctx: &mut TxContext,
): OperatorCap {
    config.end_notice(notice);
    let operator = config.new_operator(ctx);
    event::emit(ReclaimCancelledEvent {
        entity_id: config.entity_id(),
        vault_config_id: object::id(config),
        collection_id: config.collection_id(),
        operator_cap_id: object::id(&operator),
    });
    operator
}

/// `reclaim` for a vault under notice. Receipts may be outstanding once the
/// notice has run out; before that, only if none are does it go through. They
/// stay valid claims that `resume_vault` insists on, but until then nothing
/// redeems them and the owner is free to move the items.
public fun finish_reclaim(
    config: &mut VaultConfig,
    notice: ReclaimNotice,
    collection: &Collection,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    asset_ids: vector<u64>,
    new_owner: address,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let reclaimable_at_ms = config.end_notice(notice);
    let owed = owed_of(config, collection, entity, asset_ids);
    assert!(
        owed.is_empty() || clock.timestamp_ms() >= reclaimable_at_ms,
        EReceiptsOutstanding,
    );
    release(config, entity, ticket, owed, new_owner, ctx);
}

// === Public Functions: entity owner ===

/// Put a reclaimed vault back to work with its entity's current owner cap, on
/// the same collection. The entity must have no owner actions and a clean
/// access policy, as for `receipt::create_vault`. Every Inventory installed by
/// now backs the receipts. Returns the vault's new `OperatorCap`.
///
/// Aborts unless the Inventories cover the receipts outstanding for every asset
/// in `vault::owed_assets`, each of which needs `record_unit` first. Any other
/// items in them stay in the vault until the next reclaim.
///
/// Receipts the game admin had left with nothing in stock behind them (see
/// `receipt`) are not in that list unless the reclaim named them, and would
/// share in new deposits of the same item. `receipt::is_solvent` tells.
public fun resume_vault(
    config: &mut VaultConfig,
    collection: &Collection,
    entity: &mut Entity,
    cap: AccessCap,
    borrowed: ReturnReceipt,
    inventory_id: u64,
    ctx: &mut TxContext,
): OperatorCap {
    let operator = resume(config, collection, entity, &cap, inventory_id, ctx);
    access_cap::transfer_with_receipt(cap, borrowed, config.custody_address());
    operator
}

/// `resume_vault` for an owner cap held directly in the caller's wallet.
public fun resume_vault_with_held_cap(
    config: &mut VaultConfig,
    collection: &Collection,
    entity: &mut Entity,
    cap: AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): OperatorCap {
    let operator = resume(config, collection, entity, &cap, inventory_id, ctx);
    access_cap::transfer_access(cap, config.custody_address());
    operator
}

// === View Functions ===

public fun notice_vault_id(notice: &ReclaimNotice): ID { notice.vault_id }

public fun notice_period_ms(): u64 { NOTICE_MS }

// === Private Functions ===

use fun end_notice as VaultConfig.end_notice;

/// Consume the vault's notice. Returns when it runs out.
fun end_notice(config: &mut VaultConfig, notice: ReclaimNotice): u64 {
    let ReclaimNotice { id, vault_id } = notice;
    assert!(vault_id == object::id(config), EWrongNotice);
    id.delete();
    config.remove_notice()
}

/// The assets in `asset_ids` with receipts outstanding. Aborts unless
/// `asset_ids` has every item in the vault's Inventories. A receipt that can be
/// redeemed is for an item some Inventory holds, so this misses none of those.
///
/// "Holds no items" would not do as the test for owing nothing: anyone can burn
/// a receipt without redeeming it (`multicoin::burn`), which leaves items
/// behind that nobody can take out.
fun owed_of(
    config: &VaultConfig,
    collection: &Collection,
    entity: &Entity,
    asset_ids: vector<u64>,
): vector<u64> {
    assert!(object::id(collection) == config.collection_id(), EWrongCollection);
    // A set, so that no repeated id can stand in for one left out.
    let asset_ids = vec_set::from_keys(asset_ids).into_keys();
    receipt::enabled_inventories(config, entity).do!(|inventory_id| {
        let items = inventory::inventory(entity, inventory_id).items();
        let listed = asset_ids.count!(|id| items.balance(config.asset_key(*id)) > 0);
        assert!(listed == items.balance_count(), EStockNotListed);
    });
    asset_ids.filter!(|id| vault::total_supply(collection, *id) > 0)
}

/// Hand the owner cap to `new_owner` and leave the vault inert.
fun release(
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    owed: vector<u64>,
    new_owner: address,
    ctx: &mut TxContext,
) {
    let (cap, borrowed) = config.lend_cap(ticket);
    unseal(entity, &cap, ctx);
    event::emit(VaultReclaimedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        collection_id: config.collection_id(),
        access_cap_id: object::id(&cap),
        owed,
        new_owner,
    });
    config.release_cap(cap, borrowed, owed, new_owner);
}

fun disable_deposits(entity: &mut Entity, cap: &AccessCap, ctx: &mut TxContext) {
    let prefix = receipt::deposit_action();
    entity.owner_action_names().do!(|name| {
        if (name.index_of(&prefix) == 0) {
            let req = entity.disable_action(name, ctx);
            receipt::finish_as_owner(entity, req, cap);
        }
    });
}

/// Remove every owner action and access rule. A vault's entity starts with none
/// and only this package can add any, so all of them are the vault's.
fun unseal(entity: &mut Entity, cap: &AccessCap, ctx: &mut TxContext) {
    entity.owner_action_names().do!(|name| {
        let req = entity.disable_action(name, ctx);
        receipt::finish_as_owner(entity, req, cap);
    });
    clear_rules<CargoIn>(entity, cap, ctx);
    clear_rules<CargoOut>(entity, cap, ctx);
    clear_rules<Refuel>(entity, cap, ctx);
    clear_rules<Dock>(entity, cap, ctx);
    clear_power_rules(entity, cap, ctx);
}

/// Undo `upkeep::follow_manifest_for_power`.
fun clear_power_rules(entity: &mut Entity, cap: &AccessCap, ctx: &mut TxContext) {
    clear_rules<SwitchGrid>(entity, cap, ctx);
    clear_rules<OperateGenerator>(entity, cap, ctx);
    clear_rules<OperateFuelBay>(entity, cap, ctx);
    clear_rules<OperateModule>(entity, cap, ctx);
}

fun clear_rules<P>(entity: &mut Entity, cap: &AccessCap, ctx: &mut TxContext) {
    let permission = access::permission_name<P>();
    entity.policy().rules().keys().do!(|key| {
        if (key.permission() == permission) {
            let req = access::clear_rule<P>(entity, key.action(), ctx);
            receipt::finish_as_owner(entity, req, cap);
        }
    });
}

fun resume(
    config: &mut VaultConfig,
    collection: &Collection,
    entity: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): OperatorCap {
    assert!(config.home_entity_id() == entity.id(), EWrongEntity);
    receipt::assert_sealable(entity, cap, inventory_id);
    assert!(object::id(collection) == config.collection_id(), EWrongCollection);
    let (operator, owed) = config.rebind(inventory_id, object::id(cap), ctx);
    receipt::seal(config, entity, cap, ctx);
    owed.do!(|asset_id| {
        let outstanding = vault::total_supply(collection, asset_id) as u128;
        if (outstanding > 0) {
            let claimed = outstanding * (config.recorded_unit(asset_id) as u128);
            let held = receipt::stock_of(config, entity, config.asset_key(asset_id));
            assert!(held >= claimed, EClaimsNotCovered);
        }
    });
    event::emit(VaultResumedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        collection_id: config.collection_id(),
        inventory_id,
        operator_cap_id: object::id(&operator),
    });
    operator
}

fun emit_deposits_open(config: &VaultConfig, open: bool) {
    event::emit(DepositsOpenChangedEvent {
        entity_id: config.entity_id(),
        vault_config_id: object::id(config),
        open,
    });
}

// === Test Functions ===

/// Put a vault with one Inventory in the state version 1 of this package left it
/// in: cargo rules per action, no `Dock` rule.
#[test_only]
public fun as_version_1_for_testing(
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    let (cap, borrowed) = config.lend_cap(ticket);
    clear_rules<CargoIn>(entity, &cap, ctx);
    clear_rules<CargoOut>(entity, &cap, ctx);
    clear_rules<Dock>(entity, &cap, ctx);
    let req = access::set_rule<CargoIn>(
        entity,
        option::some(receipt::deposit_action()),
        vector[receipt::mint_requirement()],
        ctx,
    );
    receipt::finish_as_owner(entity, req, &cap);
    let req = access::set_rule<CargoOut>(
        entity,
        option::some(receipt::redeem_action()),
        vector[receipt::redeem_requirement()],
        ctx,
    );
    receipt::finish_as_owner(entity, req, &cap);
    config.take_back_cap(cap, borrowed);
}
