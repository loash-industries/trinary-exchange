/// Warehouse receipts on world-contracts v1 Inventories, under ADR 0007 access control.
///
/// Minting a receipt locks items in one of the vault entity's Inventories, and
/// while the vault is running, burning a receipt is the only way to free them.
/// The operator can end that at any time, without notice, by taking the entity
/// back (see `custody::reclaim`): receipts still out are then only as good as
/// the owner. A vault whose operator called `custody::renounce_reclaim` has no
/// such way out. A receipt is a bearer claim
/// on exactly its amount: one unit is 0.0001 kg of a mass item or one unit item
/// (see `vault`), and whoever holds it can redeem it.
///
/// A receipt names an item, not an Inventory, and nobody picks one: deposits
/// fill the entity's enabled Inventories in order and redemptions draw on as
/// many as they need, passing over those that are offline. `port` moves cargo
/// that way; the functions here handle a single `Item`, which is never split.
///
/// `create_vault` takes the entity's owner cap and, while it still holds it:
/// - enables two owner actions per Inventory installed at that point, all of
///   which must be empty: `[Mint, Deposit(C)]` and `[Redeem, Withdraw(C)]`, named
///   `wr_deposit` / `wr_redeem` for the primary Inventory and
///   `wr_deposit_<id>` / `wr_redeem_<id>` for the others;
/// - sets the entity's access policy so that `CargoIn` needs `Mint` and
///   `CargoOut` needs `Redeem`, on every action. No manifest is attached and the
///   entity is not open, so moving cargo to and from the game stays owner-only;
/// - lets anyone refuel and dock (the `Refuel` and `Dock` rules are empty; the
///   game sponsor is still required by both handlers);
/// - parks the cap on the new `VaultConfig`.
///
/// An Inventory installed later is enabled with `custody::add_inventory`.
///
/// `Mint` and `Redeem` are requirement types only this module can satisfy. The
/// marker sits in the policy rule as well as in the action, so an admin action
/// that shadows `wr_redeem` by name still cannot complete a withdrawal.
///
/// What this cannot stop: the game admin (`revoke_access` + `mint_access`,
/// `inventory::uninstall` / `migrate`, `entity::delete`), and whoever can
/// upgrade this package.
module warehouse_receipts::receipt;

use core::{
    access,
    access_cap::{Self, AccessCap, ReturnReceipt},
    action,
    docking::Dock,
    entity::Entity,
    request::Request,
    requirement::{Self, Requirement}
};
use inventory::{inventory::{Self, CargoIn, CargoOut, Inventory}, item::Item};
use multicoin::multicoin::{Balance, Collection};
use power::{grid_fuel::Refuel, grid_load, power_grid};
use std::{internal, string::{Self, String}};
use sui::{clock::Clock, event, vec_map::{Self, VecMap}};
use variant::variant::{Variant, VariantKey};
use warehouse_receipts::{allocation, vault::{Self, OperatorCap, VaultConfig, VaultRegistry}};

// === Errors ===

#[error(code = 0)]
const ENotOwner: vector<u8> = b"AccessCap is not the entity's current cap";
#[error(code = 1)]
const ECapNotTransferable: vector<u8> = b"AccessCap must be transferable so the vault can hold it";
#[error(code = 2)]
const ENoInventory: vector<u8> = b"Entity has no Inventory at this component id";
#[error(code = 3)]
const EWrongEntity: vector<u8> = b"Vault is bound to a different entity";
#[error(code = 4)]
const EOwnerActionsExist: vector<u8> =
    b"Entity already has owner actions; a vault must start with none";
#[error(code = 5)]
const EInventoryNotEmpty: vector<u8> = b"Every Inventory must be empty before the entity becomes a vault";
#[error(code = 6)]
const EPolicyNotClean: vector<u8> = b"Entity must be Owned, closed, with no manifest and no rules";
#[error(code = 7)]
const EActionNameTaken: vector<u8> = b"An admin action already uses a vault action name";
#[error(code = 8)]
const EWrongCollection: vector<u8> = b"Collection is not this vault's collection";
#[error(code = 9)]
const EWrongTenant: vector<u8> = b"Variant is from a different tenant than the vault";
#[error(code = 10)]
const EDepositsNotEnabled: vector<u8> = b"Vault does not take deposits into this Inventory";
#[error(code = 11)]
const ERedeemNotEnabled: vector<u8> = b"Vault does not redeem from this Inventory";
#[error(code = 12)]
const ENoRoom: vector<u8> = b"The vault's online Inventories have no room for this amount";
#[error(code = 13)]
const ENotEnoughStock: vector<u8> = b"The vault's online Inventories hold less than the receipt claims";
#[error(code = 14)]
const EMinimumAmount: vector<u8> =
    b"The world moves at least 0.01 kg and leaves none or at least 0.01 kg: join receipts";
#[error(code = 15)]
const ENoSingleStack: vector<u8> =
    b"No single Inventory can pay this receipt: use port::check_out, or split it";
#[error(code = 16)]
const ECannotCombine: vector<u8> =
    b"Stacks too small to pay this separately, and none can take the others now";
#[error(code = 17)]
const EShortOfItem: vector<u8> =
    b"The vault holds less of this item than its receipts claim, so it takes no deposit of it";

// === Constants ===

const DEPOSIT_ACTION: vector<u8> = b"wr_deposit";
const REDEEM_ACTION: vector<u8> = b"wr_redeem";

// === Structs ===

/// Requirement marker: a receipt is minted for this deposit.
public struct Mint() has drop;

/// Requirement marker: a receipt is burned for this withdrawal.
public struct Redeem() has drop;

/// A vault created by `create_vault` that the same transaction must share, so
/// downstream Move calls (hub operator registration) can read it first.
public struct PendingVault {
    config: VaultConfig,
    collection: Collection,
}

// === Events ===

public struct VaultInitializedEvent has copy, drop {
    entity_id: ID,
    inventory_id: u64,
    collection_id: ID,
    vault_config_id: ID,
    operator_cap_id: ID,
}

/// Inventory `inventory_id` now backs the vault's receipts.
public struct InventoryEnabledEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    inventory_id: u64,
}

/// `quantity` is the item's base units (1e-9 kg for mass); `amount` is the
/// receipt units minted (`quantity / unit`); `receipt_decimals` is the display
/// decimals of `amount` (4 for mass, 0 for unit items), not of `quantity`.
public struct ReceiptMintedEvent has copy, drop {
    entity_id: ID,
    collection_id: ID,
    balance_id: ID,
    asset_id: u64,
    key: VariantKey,
    quantity: u64,
    amount: u64,
    receipt_decimals: u8,
    depositor: address,
}

/// Fields as in `ReceiptMintedEvent`, for the receipt units burned.
public struct ReceiptRedeemedEvent has copy, drop {
    entity_id: ID,
    collection_id: ID,
    balance_id: ID,
    asset_id: u64,
    key: VariantKey,
    quantity: u64,
    amount: u64,
    receipt_decimals: u8,
    redeemer: address,
}

// === Public Functions ===

/// Turn `entity` into a receipt vault over all its Inventories, taking custody
/// of its owner cap. `inventory_id` is the primary one (see `VaultConfig`).
/// `cap` and `borrowed` come from `entity::borrow_access` on the owner's
/// Character, where the game parks structure caps.
public fun create_vault(
    registry: &mut VaultRegistry,
    entity: &mut Entity,
    cap: AccessCap,
    borrowed: ReturnReceipt,
    inventory_id: u64,
    ctx: &mut TxContext,
): (PendingVault, OperatorCap) {
    let (pending, operator) = configure(registry, entity, &cap, inventory_id, ctx);
    access_cap::transfer_with_receipt(cap, borrowed, pending.config.custody_address());
    (pending, operator)
}

/// `create_vault` for an owner cap held directly in the caller's wallet.
public fun create_vault_with_held_cap(
    registry: &mut VaultRegistry,
    entity: &mut Entity,
    cap: AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): (PendingVault, OperatorCap) {
    let (pending, operator) = configure(registry, entity, &cap, inventory_id, ctx);
    access_cap::transfer_access(cap, pending.config.custody_address());
    (pending, operator)
}

/// Share a pending vault's `Collection` and `VaultConfig`.
#[allow(lint(share_owned))]
public fun share_vault(self: PendingVault) {
    let PendingVault { config, collection } = self;
    transfer::public_share_object(collection);
    vault::share(config);
}

public fun pending_vault_config(self: &PendingVault): &VaultConfig { &self.config }

public fun pending_vault_collection(self: &PendingVault): &Collection { &self.collection }

/// Lock `item` in the first of the vault's Inventories with room for all of it,
/// and mint a receipt for exactly its variant and quantity, in receipt units.
/// `item` must come from an entity docked with the vault. An `Item` cannot be
/// split: `port::check_in` spreads cargo over several Inventories.
public fun deposit_for_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
): Balance {
    let (key, quantity, decimals) = (item.key(), item.quantity(), item.decimals());
    let mut fits = deposit_inventories(config, entity, clock).filter!(
        |id| room_for(entity, *id, key, item.unit_volume(), decimals) >= quantity,
    );
    assert!(!fits.is_empty(), ENoRoom);
    lock_item(config, entity, fits.swap_remove(0), item, clock, ctx);
    mint_receipt(config, collection, entity, key, quantity, decimals, ctx)
}

/// Burn `receipt` and free exactly the items it stands for as one `Item`, from
/// the first of the vault's Inventories that can pay all of it. `port::check_out`
/// also draws on several.
/// `variant` is the world's frozen record of the receipt's item variant (its
/// address is `variant::derive_id(registry, key)`); it gives the item decimals
/// that convert receipt units back to base units. The caller must deposit the
/// `Item` into an entity docked with the vault in the same transaction.
///
/// The world moves no less than 0.01 kg (100 units) of a mass item and leaves no
/// smaller stack: a receipt under that, or one that would leave less than that
/// in the vault, aborts with `EMinimumAmount`. Join receipts first.
public fun redeem_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    receipt: Balance,
    variant: &Variant,
    clock: &Clock,
    ctx: &mut TxContext,
): Item {
    let (key, quantity) = burn_receipt(config, collection, entity, receipt, variant, ctx);
    let ids = redeem_inventories(config, entity, clock);
    let min = vault::smallest_move(variant.decimals());
    assert_payable(entity, &ids, key, quantity, min);
    let mut payers = ids.filter!(
        |id| allocation::can_pay(inventory::balance_of(entity, *id, key), quantity, min),
    );
    assert!(!payers.is_empty(), ENoSingleStack);
    free_item(config, entity, payers.swap_remove(0), key, quantity, clock, ctx)
}

// === View Functions ===

public fun mint_requirement(): Requirement {
    requirement::from_config(option::none(), Mint())
}

public fun redeem_requirement(): Requirement {
    requirement::from_config(option::none(), Redeem())
}

public fun deposit_action(): String { string::utf8(DEPOSIT_ACTION) }

public fun redeem_action(): String { string::utf8(REDEEM_ACTION) }

/// Name of the vault's deposit action on Inventory `inventory_id`.
public fun deposit_action_for(config: &VaultConfig, inventory_id: u64): String {
    action_for(deposit_action(), config.inventory_id(), inventory_id)
}

/// Name of the vault's redeem action on Inventory `inventory_id`.
public fun redeem_action_for(config: &VaultConfig, inventory_id: u64): String {
    action_for(redeem_action(), config.inventory_id(), inventory_id)
}

/// Component ids of the Inventories installed on `entity` that back the vault's receipts.
public fun enabled_inventories(config: &VaultConfig, entity: &Entity): vector<u64> {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    installed_inventories(entity).filter!(
        |id| entity.has_owner_action(redeem_action_for(config, *id)),
    )
}

/// Items of `variant` held by the vault's enabled Inventories cover the
/// receipts outstanding for it.
///
/// Aborts unless `collection` and `entity` are the vault's own and `variant` is
/// in the vault's tenant: any other argument would answer for a different
/// supply or a different stock. Returns false, without aborting, when receipts
/// are outstanding and no enabled Inventory is left on the entity (the admin's
/// `inventory::uninstall` / `migrate`).
public fun is_solvent(
    config: &VaultConfig,
    collection: &Collection,
    entity: &Entity,
    variant: &Variant,
): bool {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    assert!(object::id(collection) == config.collection_id(), EWrongCollection);
    let key = variant.key();
    assert!(key.tenant() == config.tenant(), EWrongTenant);
    let outstanding = vault::total_supply(collection, vault::asset_id(&key));
    if (outstanding == 0) return true;
    // In u128: an insolvent vault's receipts could claim more than a u64 of base units.
    stock_of(config, entity, key) >=
        (outstanding as u128) * (vault::receipt_unit(variant) as u128)
}

// === Package Functions ===

/// Abort unless `entity` can be handed to a vault with `cap` as it stands.
public(package) fun assert_sealable(entity: &Entity, cap: &AccessCap, inventory_id: u64) {
    assert!(
        cap.entity() == entity.id() && entity.access_cap_id() == option::some(object::id(cap)),
        ENotOwner,
    );
    assert!(cap.is_transferable(), ECapNotTransferable);
    assert!(entity.has_component_with_type<Inventory>(inventory_id), ENoInventory);
    // The policy is what keeps every other cargo path owner-only.
    let policy = entity.policy();
    assert!(
        policy.is_owned() && !policy.open() && policy.manifest().is_none()
            && policy.rules().is_empty(),
        EPolicyNotClean,
    );
    assert!(entity.owner_action_names().is_empty(), EOwnerActionsExist);
}

/// Base units of `key` in the vault's enabled Inventories together.
public(package) fun stock_of(config: &VaultConfig, entity: &Entity, key: VariantKey): u128 {
    let mut held = 0u128;
    enabled_inventories(config, entity).do!(
        |id| held = held + (inventory::balance_of(entity, id, key) as u128),
    );
    held
}

/// Set the vault's actions and access rules on a sealable `entity`, over every
/// Inventory installed on it.
public(package) fun seal(
    config: &VaultConfig,
    entity: &mut Entity,
    cap: &AccessCap,
    ctx: &mut TxContext,
) {
    installed_inventories(entity).do!(|id| {
        enable_deposits(config, entity, cap, id, ctx);
        enable_redeem(config, entity, cap, id, ctx);
    });
    set_cargo_rules(entity, cap, ctx);
    // Anyone may refuel, so receipt holders can keep a neglected vault alive.
    let req = access::set_rule<Refuel>(entity, option::none(), vector[], ctx);
    finish_as_owner(entity, req, cap);
    open_docking(entity, cap, ctx);
}

/// Cargo moves through this module only, whatever the action.
public(package) fun set_cargo_rules(entity: &mut Entity, cap: &AccessCap, ctx: &mut TxContext) {
    let req = access::set_rule<CargoIn>(entity, option::none(), vector[mint_requirement()], ctx);
    finish_as_owner(entity, req, cap);
    let req = access::set_rule<CargoOut>(entity, option::none(), vector[redeem_requirement()], ctx);
    finish_as_owner(entity, req, cap);
}

/// Items only move between docked entities, so depositors and redeemers must be
/// able to dock, and nobody can do it as the owner of a vault.
public(package) fun open_docking(entity: &mut Entity, cap: &AccessCap, ctx: &mut TxContext) {
    let req = access::set_rule<Dock>(entity, option::none(), vector[], ctx);
    finish_as_owner(entity, req, cap);
}

public(package) fun enable_deposits(
    config: &VaultConfig,
    entity: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
) {
    let any = option::none();
    let requirements = vector[
        mint_requirement(),
        inventory::deposit_requirement(inventory_id, any, any, any, any),
    ];
    enable(entity, cap, deposit_action_for(config, inventory_id), requirements, ctx);
}

public(package) fun enable_redeem(
    config: &VaultConfig,
    entity: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
) {
    let any = option::none();
    let requirements = vector[
        redeem_requirement(),
        inventory::withdraw_requirement(inventory_id, any, any, any, any),
    ];
    enable(entity, cap, redeem_action_for(config, inventory_id), requirements, ctx);
    emit_inventory_enabled(config, entity, inventory_id);
}

public(package) fun emit_inventory_enabled(
    config: &VaultConfig,
    entity: &Entity,
    inventory_id: u64,
) {
    event::emit(InventoryEnabledEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        inventory_id,
    });
}

/// How to spread `item` over the vault's Inventories: base units by Inventory,
/// filling them in order. The caller moves each part with `lock_item`, then
/// calls `mint_receipt` for the total.
public(package) fun plan_deposit(
    config: &VaultConfig,
    entity: &Entity,
    item: &Item,
    clock: &Clock,
): VecMap<u64, u64> {
    let ids = deposit_inventories(config, entity, clock);
    let rooms = ids.map_ref!(
        |id| room_for(entity, *id, item.key(), item.unit_volume(), item.decimals()),
    );
    let min = vault::smallest_move(item.decimals());
    let parts = allocation::place(&rooms, item.quantity(), min);
    assert!(parts.is_some(), ENoRoom);
    let mut plan = vec_map::empty();
    ids.zip_do!(parts.destroy_some(), |id, part| if (part > 0) plan.insert(id, part));
    plan
}

/// Mint the receipt for `quantity` base units the caller just locked in the vault.
///
/// Aborts unless the vault covered the receipts already out for the item before
/// this deposit. A short vault, one the owner reclaimed and emptied or the game
/// admin drained, would otherwise pay those holders with the new items. Burning
/// receipts until the stock covers them opens it to that item again.
public(package) fun mint_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &Entity,
    key: VariantKey,
    quantity: u64,
    decimals: u8,
    ctx: &mut TxContext,
): Balance {
    let unit = vault::unit_for_decimals(decimals) as u128;
    let outstanding = vault::total_supply(collection, vault::asset_id(&key)) as u128;
    assert!(
        stock_of(config, entity, key) >= outstanding * unit + (quantity as u128),
        EShortOfItem,
    );
    let receipt = vault::mint(config, collection, key, quantity, decimals, ctx);
    event::emit(ReceiptMintedEvent {
        entity_id: entity.id(),
        collection_id: config.collection_id(),
        balance_id: object::id(&receipt),
        asset_id: vault::asset_id(&key),
        key,
        quantity,
        amount: receipt.value(),
        receipt_decimals: vault::receipt_decimals_for(decimals),
        depositor: ctx.sender(),
    });
    receipt
}

/// `redeem_receipt` from as many of the vault's Inventories as it takes.
public(package) fun redeem_receipt_as_items(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    receipt: Balance,
    variant: &Variant,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Item> {
    let (key, quantity) = burn_receipt(config, collection, entity, receipt, variant, ctx);
    let ids = redeem_inventories(config, entity, clock);
    let min = vault::smallest_move(variant.decimals());
    assert_payable(entity, &ids, key, quantity, min);
    let stocks = ids.map_ref!(|id| inventory::balance_of(entity, *id, key));
    let (parts, unpaid) = allocation::draw(&stocks, quantity, min);
    let mut items = vector[];
    ids.zip_do_ref!(&parts, |id, part| if (*part > 0) {
        items.push_back(free_item(config, entity, *id, key, *part, clock, ctx));
    });
    if (unpaid > 0) {
        let id = combine_stacks(config, entity, &ids, variant, clock, ctx);
        items.push_back(free_item(config, entity, id, key, unpaid, clock, ctx));
    };
    items
}

/// Deposit `item` as a receipt mint does. The caller mints for it, or got it
/// from `free_item` in the same call.
public(package) fun lock_item(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let name = deposit_action_for(config, inventory_id);
    assert!(entity.has_owner_action(name), EDepositsNotEnabled);
    let mut req = entity.interact(name, ctx);
    pop_mint(&mut req);
    inventory::deposit(entity, &mut req, item);
    grid_load::assert_online(entity, &mut req, clock);
    // `CargoIn` resolves to the vault's rule, `[Mint]`.
    access::resolve(entity, &mut req);
    pop_mint(&mut req);
    entity.complete_request(req);
}

/// Withdraw as a redemption does. The caller has burned receipts for it, or
/// puts it back with `lock_item` in the same call.
public(package) fun free_item(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    key: VariantKey,
    quantity: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Item {
    let name = redeem_action_for(config, inventory_id);
    assert!(entity.has_owner_action(name), ERedeemNotEnabled);
    let mut req = entity.interact(name, ctx);
    pop_redeem(&mut req);
    let item = inventory::withdraw(entity, &mut req, key, quantity, ctx);
    grid_load::assert_online(entity, &mut req, clock);
    // `CargoOut` resolves to the vault's rule, `[Redeem]`.
    access::resolve(entity, &mut req);
    pop_redeem(&mut req);
    entity.complete_request(req);
    item
}

/// Meet the owner requirement of `req` with `cap` and complete it.
public(package) fun finish_as_owner(entity: &mut Entity, mut req: Request, cap: &AccessCap) {
    entity.verify_owner(&mut req, cap);
    entity.complete_request(req);
}

// === Private Functions ===

fun configure(
    registry: &mut VaultRegistry,
    entity: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): (PendingVault, OperatorCap) {
    assert_sealable(entity, cap, inventory_id);
    // Anything already in an Inventory would be stranded: no receipt redeems it.
    installed_inventories(entity).do!(
        |id| assert!(
            inventory::inventory(entity, id).items().balance_count() == 0,
            EInventoryNotEmpty,
        ),
    );
    let entity_id = entity.id();
    let (config, collection, operator) = vault::create(
        registry,
        entity_id,
        entity.key().tenant(),
        inventory_id,
        object::id(cap),
        ctx,
    );
    seal(&config, entity, cap, ctx);

    event::emit(VaultInitializedEvent {
        entity_id,
        inventory_id,
        collection_id: config.collection_id(),
        vault_config_id: object::id(&config),
        operator_cap_id: object::id(&operator),
    });
    (PendingVault { config, collection }, operator)
}

/// Burn `receipt` for the items the caller frees next. Returns their key and base units.
fun burn_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &Entity,
    receipt: Balance,
    variant: &Variant,
    ctx: &TxContext,
): (VariantKey, u64) {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let balance_id = object::id(&receipt);
    let (key, quantity, amount) = vault::burn(config, collection, receipt, variant, ctx);
    event::emit(ReceiptRedeemedEvent {
        entity_id: entity.id(),
        collection_id: config.collection_id(),
        balance_id,
        asset_id: vault::asset_id(&key),
        key,
        quantity,
        amount,
        receipt_decimals: vault::receipt_decimals_for(variant.decimals()),
        redeemer: ctx.sender(),
    });
    (key, quantity)
}

/// The Inventories to deposit into, in the order to fill them.
fun deposit_inventories(config: &VaultConfig, entity: &Entity, clock: &Clock): vector<u64> {
    let ids = enabled_inventories(config, entity).filter!(
        |id| entity.has_owner_action(deposit_action_for(config, *id)),
    );
    assert!(!ids.is_empty(), EDepositsNotEnabled);
    usable_in_order(config, entity, ids, clock)
}

/// The Inventories to redeem from, in the order to draw on them.
fun redeem_inventories(config: &VaultConfig, entity: &Entity, clock: &Clock): vector<u64> {
    let ids = enabled_inventories(config, entity);
    assert!(!ids.is_empty(), ERedeemNotEnabled);
    usable_in_order(config, entity, ids, clock)
}

/// Those of `ids` that are online, the primary Inventory first: version 1 of this
/// package uses no other. If none is online, all of them, so that the world's
/// refusal says what is wrong with the power.
fun usable_in_order(
    config: &VaultConfig,
    entity: &Entity,
    mut ids: vector<u64>,
    clock: &Clock,
): vector<u64> {
    // Nothing to choose, so skip the cost of working out who has power.
    if (ids.length() == 1) return ids;
    let (has_primary, index) = ids.index_of(&config.inventory_id());
    if (has_primary) {
        let primary = ids.remove(index);
        ids.insert(primary, 0);
    };
    let grid = power_grid::projected_snapshot(entity, clock);
    let modules = grid.snapshot_modules();
    let online = ids.filter!(|id| modules.contains(id) && {
        let state = modules[id].module_view_state();
        // An elastic module reads as online on part of its draw; the world wants all of it.
        modules[id].module_view_status() == power_grid::online_status()
            && state.active_draw_at_last_settled() >= state.power_req()
    });
    if (online.is_empty()) ids else online
}

/// Base units of `key` that still fit in Inventory `inventory_id`, in whole
/// receipt units. The world rounds the volume of a stack up, not of a deposit.
fun room_for(
    entity: &Entity,
    inventory_id: u64,
    key: VariantKey,
    unit_volume: u64,
    decimals: u8,
): u64 {
    let inventory = inventory::inventory(entity, inventory_id);
    let held = inventory.items().balance(key);
    let others = inventory.used() - inventory.items().volume_of(key);
    if (others > inventory.capacity()) return 0;
    let mut room = std::u64::max_value!() - held;
    if (unit_volume > 0) {
        let volume = (inventory.capacity() - others) as u128;
        let stack = volume * std::u128::pow(10, decimals) / (unit_volume as u128);
        if (stack <= (held as u128)) return 0;
        room = (stack - (held as u128)).min(room as u128) as u64;
    };
    room - room % vault::unit_for_decimals(decimals)
}

/// Abort unless the world lets `quantity` leave the stacks of `key` in `ids`,
/// taken together.
fun assert_payable(
    entity: &Entity,
    ids: &vector<u64>,
    key: VariantKey,
    quantity: u64,
    min: u64,
) {
    let mut held = 0u128;
    ids.do_ref!(|id| held = held + (inventory::balance_of(entity, *id, key) as u128));
    let quantity = quantity as u128;
    assert!(held >= quantity, ENotEnoughStock);
    assert!(
        quantity >= (min as u128) && (held == quantity || held - quantity >= (min as u128)),
        EMinimumAmount,
    );
}

/// Move what `ids` hold of `variant` into one of them, and return which. Only
/// for the few smallest amounts `allocation::draw` can leave unpaid.
fun combine_stacks(
    config: &VaultConfig,
    entity: &mut Entity,
    ids: &vector<u64>,
    variant: &Variant,
    clock: &Clock,
    ctx: &mut TxContext,
): u64 {
    let key = variant.key();
    let mut total = 0;
    ids.do_ref!(|id| total = total + inventory::balance_of(entity, *id, key));
    let mut targets = (*ids).filter!(|id| {
        entity.has_owner_action(deposit_action_for(config, *id))
            && room_for(entity, *id, key, variant.unit_volume(), variant.decimals())
                >= total - inventory::balance_of(entity, *id, key)
    });
    assert!(!targets.is_empty(), ECannotCombine);
    let target = targets.swap_remove(0);
    ids.do_ref!(|id| {
        let quantity = inventory::balance_of(entity, *id, key);
        if (*id != target && quantity > 0) {
            let item = free_item(config, entity, *id, key, quantity, clock, ctx);
            lock_item(config, entity, target, item, clock, ctx);
        }
    });
    target
}

fun enable(
    entity: &mut Entity,
    cap: &AccessCap,
    name: String,
    requirements: vector<Requirement>,
    ctx: &mut TxContext,
) {
    // `interact` would pick the admin's action over the vault's.
    assert!(!entity.has_admin_action(name), EActionNameTaken);
    let req = entity.enable_action(name, action::new(requirements), ctx);
    finish_as_owner(entity, req, cap);
}

fun action_for(mut name: String, primary_id: u64, inventory_id: u64): String {
    if (inventory_id != primary_id) {
        name.append(b"_".to_string());
        name.append(inventory_id.to_string());
    };
    name
}

fun installed_inventories(entity: &Entity): vector<u64> {
    entity.component_ids().filter!(|id| entity.has_component_with_type<Inventory>(*id))
}

fun pop_mint(req: &mut Request) {
    let (_requirement, frame) = req.take_next(internal::permit<Mint>());
    frame.destroy_empty_frame();
}

fun pop_redeem(req: &mut Request) {
    let (_requirement, frame) = req.take_next(internal::permit<Redeem>());
    frame.destroy_empty_frame();
}

// === Test Functions ===

/// `(entity_id, vault_config_id, inventory_id)`.
#[test_only]
public fun enabled_fields(e: &InventoryEnabledEvent): (ID, ID, u64) {
    (e.entity_id, e.vault_config_id, e.inventory_id)
}

/// `(balance_id, asset_id, key, quantity, amount, receipt_decimals, depositor)`.
#[test_only]
public fun minted_fields(e: &ReceiptMintedEvent): (ID, u64, VariantKey, u64, u64, u8, address) {
    (e.balance_id, e.asset_id, e.key, e.quantity, e.amount, e.receipt_decimals, e.depositor)
}

/// `(balance_id, asset_id, key, quantity, amount, receipt_decimals, redeemer)`.
#[test_only]
public fun redeemed_fields(
    e: &ReceiptRedeemedEvent,
): (ID, u64, VariantKey, u64, u64, u8, address) {
    (e.balance_id, e.asset_id, e.key, e.quantity, e.amount, e.receipt_decimals, e.redeemer)
}
