/// What happens to a vault after it is created: enabling more Inventories,
/// closing it to deposits, and handing the entity's owner cap back.
///
/// The owner cap passes every access check, so whoever holds it can empty the
/// entity. `reclaim` gives it back to the operator at any time, whatever
/// receipts are outstanding and with no notice to their holders. **A receipt is
/// therefore only as good as the vault's operator**: nothing on chain stops them
/// from reclaiming and taking the items, unless they have called
/// `renounce_reclaim`, which cannot be undone. A vault created by version 1
/// counts as renounced: its receipts were sold before reclaim existed.
/// `vault::reclaim_renounced` tells a buyer which kind of vault a receipt is from.
///
/// Every function here takes the `VaultRegistry`, so a later version can retire
/// it (see `vault`).
///
/// While the cap is out the vault is inert: nothing mints, redeems or runs
/// upkeep (see `vault`). `resume_vault` takes the cap back under the same checks
/// as `create_vault`, on the same collection. It does not look at the items: an
/// owner who leaves them in place and resumes has every holder whole again. One
/// who took some leaves those receipts short, and the vault then takes no
/// deposit of that item (see `receipt::deposit_for_receipt`), so new depositors
/// never pay old holders.
module warehouse_receipts::custody;

use core::{
    access,
    access_cap::{Self, AccessCap, ReturnReceipt},
    docking::Dock,
    entity::Entity
};
use inventory::inventory::{CargoIn, CargoOut, Inventory};
use power::{
    grid_fuel::{OperateFuelBay, Refuel},
    grid_generator::OperateGenerator,
    grid_load::OperateModule,
    power_grid::SwitchGrid
};
use sui::{clock::Clock, event, transfer::Receiving};
use warehouse_receipts::{batch, receipt, vault::{Self, OperatorCap, VaultConfig, VaultRegistry}};

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Vault is bound to a different entity";
#[error(code = 1)]
const ENoInventory: vector<u8> = b"Entity has no Inventory at this component id";
#[error(code = 2)]
const EAlreadyEnabled: vector<u8> = b"Inventory already backs this vault's receipts";
#[error(code = 3)]
const EAlreadyClosed: vector<u8> = b"Vault is already closed to deposits";
#[error(code = 4)]
const EAlreadyOpen: vector<u8> = b"Vault is already open to deposits";
#[error(code = 5)]
const EReclaimRenounced: vector<u8> =
    b"This vault can never be reclaimed: its operator renounced it, or version 1 created it";
#[error(code = 6)]
const ESameInventory: vector<u8> = b"Stock can only move between two different Inventories";

// === Events ===

public struct DepositsOpenChangedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    open: bool,
}

/// Anyone may dock at the vault now.
public struct DockingOpenedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
}

/// Stock moved between two of the vault's Inventories. Receipts are unchanged.
public struct StockMovedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    from: u64,
    to: u64,
    asset_ids: vector<u64>,
    quantities: vector<u64>,
}

/// The entity's owner cap can never leave the vault again.
public struct ReclaimRenouncedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    collection_id: ID,
}

/// The entity's owner cap left the vault for `new_owner`.
public struct VaultReclaimedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    collection_id: ID,
    access_cap_id: ID,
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
/// that no receipt was minted for. Also adds `move_stock`'s action where it is
/// missing, as on every Inventory of a vault version 1 created, the primary one
/// included.
public fun add_inventory(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    inventory_id: u64,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(entity.has_component_with_type<Inventory>(inventory_id), ENoInventory);
    let add_redeem = !entity.has_owner_action(receipt::redeem_action_for(config, inventory_id));
    let add_deposit =
        entity.has_owner_action(receipt::deposit_action())
        && !entity.has_owner_action(receipt::deposit_action_for(config, inventory_id));
    let add_move = !entity.has_owner_action(receipt::move_action_for(config, inventory_id));
    assert!(add_redeem || add_deposit || add_move, EAlreadyEnabled);

    let (cap, borrowed) = config.lend_cap(ticket);
    if (add_deposit) receipt::enable_deposits(config, entity, &cap, inventory_id, ctx);
    if (add_move) receipt::enable_move(config, entity, &cap, inventory_id, ctx);
    if (add_redeem) receipt::enable_redeem(config, entity, &cap, inventory_id, ctx)
    else receipt::emit_inventory_enabled(config, entity, inventory_id);
    // A vault created by version 1 has cargo rules for its first Inventory only.
    receipt::set_cargo_rules(entity, &cap, ctx);
    config.take_back_cap(cap, borrowed);
}

/// Let anyone dock at the vault. Only a vault created by version 1 needs it.
public fun open_docking(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let (cap, borrowed) = config.lend_cap(ticket);
    receipt::open_docking(entity, &cap, ctx);
    config.take_back_cap(cap, borrowed);
    event::emit(DockingOpenedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
    });
}

/// Move `quantities[i]` base units of receipt asset `asset_ids[i]` from the
/// vault's Inventory `from` to its Inventory `to`, e.g. to join small stacks so
/// a claim can be paid from one, or to empty one and get its storage refunded.
/// Receipts are unchanged: the items back them wherever they are. The world's
/// rules apply: both Inventories online, room in `to`, and none or at least
/// 0.01 kg left of each stack. Works while deposits are closed: it deposits
/// through `to`'s move action, which closing leaves in place (see `receipt`).
/// A vault version 1 created has none until `add_inventory` adds it.
public fun move_stock(
    registry: &VaultRegistry,
    config: &VaultConfig,
    entity: &mut Entity,
    from: u64,
    to: u64,
    asset_ids: vector<u64>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    batch::assert_rows(vector[asset_ids.length(), quantities.length()]);
    assert!(from != to, ESameInventory);
    let keys = asset_ids.map_ref!(|asset_id| config.asset_key(*asset_id));
    let items = receipt::free_items(config, entity, from, keys, quantities, clock, ctx);
    receipt::move_in_items(config, entity, to, items, clock, ctx);
    event::emit(StockMovedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        from,
        to,
        asset_ids,
        quantities,
    });
}

// === Public Functions: operator ===

/// Stop new receipts. Outstanding ones still redeem.
public fun close_deposits(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    config.assert_operator(operator);
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(entity.has_owner_action(receipt::deposit_action()), EAlreadyClosed);
    let (cap, borrowed) = config.lend_cap(ticket);
    let prefix = receipt::deposit_action();
    entity.owner_action_names().do!(|name| {
        if (name.index_of(&prefix) == 0) {
            let req = entity.disable_action(name, ctx);
            receipt::finish_as_owner(entity, req, &cap);
        }
    });
    config.take_back_cap(cap, borrowed);
    emit_deposits_open(config, false);
}

/// Take deposits again, into every Inventory that backs the vault's receipts.
public fun open_deposits(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    config.assert_operator(operator);
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(!entity.has_owner_action(receipt::deposit_action()), EAlreadyOpen);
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

/// Give up `reclaim` on this vault for good, so that its receipts no longer
/// depend on the operator's word. There is no way back: the structure stays in
/// the vault even when no receipt is left. Selling the `OperatorCap` does not
/// lift it. Everything else the operator can do stays: closing deposits and
/// switching power, so they can still interrupt redemptions but not take the items.
public fun renounce_reclaim(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    operator: &OperatorCap,
) {
    registry.assert_current();
    config.assert_operator(operator);
    assert!(!config.reclaim_renounced(), EReclaimRenounced);
    config.renounce_reclaim();
    event::emit(ReclaimRenouncedEvent {
        entity_id: config.entity_id(),
        vault_config_id: object::id(config),
        collection_id: config.collection_id(),
    });
}

/// Take the entity's owner cap back out of the vault, to `new_owner`: a wallet,
/// or the address of the owner's Character, where the game keeps structure caps.
/// A wrong address loses the structure. Aborts after `renounce_reclaim`, and on
/// a vault version 1 created.
///
/// Receipts still out redeem nothing until `resume_vault`, and then only from
/// what the entity holds by then.
///
/// The vault's actions and access rules are removed, so the entity is as it was
/// before `create_vault`. The `OperatorCap` is deleted: `resume_vault` gives a
/// new one to whoever owns the entity then. The hub-share payout address stays
/// as it is until that operator changes it.
public fun reclaim(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    operator: OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    new_owner: address,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    config.assert_operator(&operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(!config.reclaim_renounced(), EReclaimRenounced);
    vault::destroy_operator(operator);

    let (cap, borrowed) = config.lend_cap(ticket);
    unseal(entity, &cap, ctx);
    event::emit(VaultReclaimedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        collection_id: config.collection_id(),
        access_cap_id: object::id(&cap),
        new_owner,
    });
    config.release_cap(cap, borrowed, new_owner);
}

// === Public Functions: entity owner ===

/// Put a reclaimed vault back to work with its entity's current owner cap, on
/// the same collection. The entity must have no owner actions and a clean
/// access policy, as for `receipt::create_vault`. Every Inventory installed by
/// now backs the receipts. Returns the vault's new `OperatorCap`.
///
/// Whatever the Inventories hold backs the receipts again: items with no
/// receipt stay in the vault until the next reclaim, and receipts with too few
/// items behind them are short. `receipt::is_solvent` tells which.
public fun resume_vault(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: AccessCap,
    borrowed: ReturnReceipt,
    inventory_id: u64,
    ctx: &mut TxContext,
): OperatorCap {
    registry.assert_current();
    let operator = resume(config, entity, &cap, inventory_id, ctx);
    access_cap::transfer_with_receipt(cap, borrowed, config.custody_address());
    operator
}

/// `resume_vault` for an owner cap held directly in the caller's wallet.
public fun resume_vault_with_held_cap(
    registry: &VaultRegistry,
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): OperatorCap {
    registry.assert_current();
    let operator = resume(config, entity, &cap, inventory_id, ctx);
    access_cap::transfer_access(cap, config.custody_address());
    operator
}

// === Private Functions ===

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
    entity: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): OperatorCap {
    assert!(config.home_entity_id() == entity.id(), EWrongEntity);
    receipt::assert_sealable(entity, cap, inventory_id);
    let operator = config.rebind(inventory_id, object::id(cap), ctx);
    receipt::seal(config, entity, cap, ctx);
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

/// `(entity_id, open)`.
#[test_only]
public fun deposits_open_fields(e: &DepositsOpenChangedEvent): (ID, bool) { (e.entity_id, e.open) }

/// `(entity_id, new_owner)`.
#[test_only]
public fun reclaimed_fields(e: &VaultReclaimedEvent): (ID, address) {
    (e.entity_id, e.new_owner)
}

/// `(entity_id, inventory_id, operator_cap_id)`.
#[test_only]
public fun resumed_fields(e: &VaultResumedEvent): (ID, u64, ID) {
    (e.entity_id, e.inventory_id, e.operator_cap_id)
}

/// Put a vault with one Inventory in the state version 1 of this package left it
/// in: cargo rules per action, no `Dock` rule, no move action.
#[test_only]
public fun as_version_1_for_testing(
    config: &mut VaultConfig,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    ctx: &mut TxContext,
) {
    config.as_version_1_for_testing();
    let (cap, borrowed) = config.lend_cap(ticket);
    let prefix = receipt::move_action();
    entity.owner_action_names().do!(|name| {
        if (name.index_of(&prefix) == 0) {
            let req = entity.disable_action(name, ctx);
            receipt::finish_as_owner(entity, req, &cap);
        }
    });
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
