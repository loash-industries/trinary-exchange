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
/// A receipt names an item, not an Inventory: it redeems from any enabled
/// Inventory of the entity that holds enough. One larger than any single stack
/// is split first and redeemed from several.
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
use power::{grid_fuel::Refuel, grid_load};
use std::{internal, string::{Self, String}};
use sui::{clock::Clock, event};
use variant::variant::{Variant, VariantKey};
use warehouse_receipts::vault::{Self, OperatorCap, VaultConfig, VaultRegistry};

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

/// Lock `item` in the vault's primary Inventory and mint a receipt for exactly
/// its variant and quantity, in receipt units. `item` must come from an entity
/// docked with the vault.
public fun deposit_for_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
): Balance {
    let inventory_id = config.inventory_id();
    deposit_for_receipt_into(config, collection, entity, inventory_id, item, clock, ctx)
}

/// `deposit_for_receipt` into any enabled Inventory of the vault.
public fun deposit_for_receipt_into(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    inventory_id: u64,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
): Balance {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let key = item.key();
    let quantity = item.quantity();
    let decimals = item.decimals();
    lock_item(config, entity, inventory_id, item, clock, ctx);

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

/// Burn `receipt` and free exactly the items it stands for, from the vault's
/// primary Inventory, as an `Item`.
/// `variant` is the world's frozen record of the receipt's item variant (its
/// address is `variant::derive_id(registry, key)`); it gives the item decimals
/// that convert receipt units back to base units. The caller must deposit the
/// `Item` into an entity docked with the vault in the same transaction.
///
/// For a mass item the world refuses (`item::EBelowMinimum`) a receipt under
/// 0.01 kg (100 units), and (`item::ERemainderBelowMinimum`) one that would
/// leave between 0 and 0.01 kg in the Inventory: join receipts first.
public fun redeem_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    receipt: Balance,
    variant: &Variant,
    clock: &Clock,
    ctx: &mut TxContext,
): Item {
    let inventory_id = config.inventory_id();
    redeem_receipt_from(config, collection, entity, inventory_id, receipt, variant, clock, ctx)
}

/// `redeem_receipt` from any enabled Inventory of the vault. The Inventory must
/// hold the whole claim: split a larger receipt and redeem it from several.
public fun redeem_receipt_from(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    inventory_id: u64,
    receipt: Balance,
    variant: &Variant,
    clock: &Clock,
    ctx: &mut TxContext,
): Item {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let balance_id = object::id(&receipt);
    let (key, quantity, amount) = vault::burn(config, collection, receipt, variant, ctx);
    let item = free_item(config, entity, inventory_id, key, quantity, clock, ctx);

    event::emit(ReceiptRedeemedEvent {
        entity_id: entity.id(),
        collection_id: config.collection_id(),
        balance_id,
        asset_id: vault::asset_id(&key),
        key,
        quantity,
        amount,
        receipt_decimals: vault::receipt_decimals_for(item.decimals()),
        redeemer: ctx.sender(),
    });
    item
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
