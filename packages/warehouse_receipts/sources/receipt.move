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
/// A receipt names an item, not an Inventory: any of the vault's enabled
/// Inventories pays it. The caller routes: `deposit_items` and `redeem_items`
/// (and `port::check_in_batch` / `check_out_batch`) name an Inventory for every
/// item, and move each Inventory's items under one world request. The world
/// enforces room, stock, power and its 0.01 kg minimum on each part. The
/// functions version 1 had, `deposit_for_receipt` and `redeem_receipt`, use the
/// primary Inventory only.
///
/// `create_vault` takes the entity's owner cap and, while it still holds it:
/// - enables three owner actions per Inventory installed at that point, all of
///   which must be empty: `[Mint, Deposit(C)]` and `[Redeem, Withdraw(C)]`, named
///   `wr_deposit` / `wr_redeem` for the primary Inventory and
///   `wr_deposit_<id>` / `wr_redeem_<id>` for the others, and a second
///   `[Mint, Deposit(C)]`, `wr_move` / `wr_move_<id>`, that only
///   `custody::move_stock` uses. Closing deposits removes the `wr_deposit`
///   actions, which version 1's code also checks, and leaves `wr_move`, so
///   stock can still be joined while deposits are closed;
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
use inventory::{inventory::{Self, CargoIn, CargoOut, Inventory}, item::{Self, Item}};
use multicoin::multicoin::{Balance, Collection};
use power::{grid_fuel::Refuel, grid_load};
use std::{internal, string::{Self, String}};
use sui::{clock::Clock, event};
use variant::variant::{Variant, VariantKey};
use warehouse_receipts::{batch, vault::{Self, OperatorCap, VaultConfig, VaultRegistry}};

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
const EShortOfItem: vector<u8> =
    b"The vault holds less of this item than its receipts claim, so it takes no deposit of it";
#[error(code = 13)]
const EWrongTotal: vector<u8> =
    b"The rows must take exactly what the receipts claim, for every item and no other";
#[error(code = 14)]
const ENoReceipts: vector<u8> =
    b"No receipt of this item is outstanding, so nothing needs its decimals";
#[error(code = 15)]
const EDepositsClosed: vector<u8> =
    b"The operator has closed this vault to deposits. Receipts still redeem";
#[error(code = 16)]
const EStockElsewhere: vector<u8> =
    b"The primary Inventory holds too little of this item, and version 1's calls use only it: redeem with port::check_out_batch to draw on the vault's other Inventories";
#[error(code = 17)]
const EPrimaryFull: vector<u8> =
    b"The primary Inventory has no room for this, and version 1's calls use only it: deposit with port::check_in_batch to use the vault's other Inventories";
#[error(code = 18)]
const EMoveNotEnabled: vector<u8> =
    b"The vault cannot move stock into this Inventory yet: call custody::add_inventory for it";

// === Constants ===

const DEPOSIT_ACTION: vector<u8> = b"wr_deposit";
const REDEEM_ACTION: vector<u8> = b"wr_redeem";
const MOVE_ACTION: vector<u8> = b"wr_move";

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

/// Items given to the vault for good, with no receipt minted: `quantities[i]`
/// base units of `asset_ids[i]` into Inventory `inventory_ids[i]`.
public struct ItemsDonatedEvent has copy, drop {
    entity_id: ID,
    vault_config_id: ID,
    asset_ids: vector<u64>,
    inventory_ids: vector<u64>,
    quantities: vector<u64>,
    donor: address,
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
/// docked with the vault. `deposit_items` puts items in the other Inventories.
/// Aborts with `EPrimaryFull` if the primary Inventory has no room but the vault
/// has others.
public fun deposit_for_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
): Balance {
    assert_primary_has_room(config, entity, &item);
    let (key, quantity, decimals) = (item.key(), item.quantity(), item.decimals());
    lock_item(config, entity, config.inventory_id(), item, clock, ctx);
    mint_receipt(config, collection, entity, key, quantity, decimals, ctx)
}

/// Burn `receipt` and free exactly the items it stands for as one `Item`, from
/// the vault's primary Inventory. `redeem_items` pays from the others.
/// `variant` is the world's frozen record of the receipt's item variant (its
/// address is `variant::derive_id(registry, key)`); it gives the item decimals
/// that convert receipt units back to base units. The caller must deposit the
/// `Item` into an entity docked with the vault in the same transaction.
///
/// The world moves no less than 0.01 kg (100 units) of a mass item and leaves no
/// smaller stack: a receipt under that, or one that would leave less than that
/// in the Inventory, aborts there. Join receipts first. Aborts with
/// `EStockElsewhere` if the primary Inventory holds less than the receipt claims
/// but the vault's Inventories together hold enough.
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
    assert_primary_holds(config, entity, key, quantity);
    free_item(config, entity, config.inventory_id(), key, quantity, clock, ctx)
}

/// Lock `items[i]` in Inventory `inventory_ids[i]` of the vault, and mint one
/// receipt per item variant for what was locked of it, in the order the
/// variants first appear. Each Inventory's items go in under one world request.
/// Every item must come from an entity docked with the vault; every Inventory
/// must take deposits, be online and have room.
public fun deposit_items(
    registry: &VaultRegistry,
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    items: vector<Item>,
    inventory_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Balance> {
    registry.assert_current();
    batch::assert_rows(vector[items.length(), inventory_ids.length()]);
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let mut keys = vector[];
    let mut totals = vector[];
    let mut decimals = vector[];
    items.do_ref!(|item| {
        let (found, index) = keys.index_of(&item.key());
        if (found) *&mut totals[index] = totals[index] + item.quantity()
        else {
            keys.push_back(item.key());
            totals.push_back(item.quantity());
            decimals.push_back(item.decimals());
        }
    });

    let mut slots = batch::slots(items.length());
    batch::scatter(&mut slots, &vector::tabulate!(items.length(), |row| row), items);
    let (ids, rows) = batch::group(&inventory_ids);
    ids.zip_do!(rows, |id, rows| {
        let items = batch::take(&mut slots, &rows);
        lock_items(config, entity, id, items, clock, ctx);
    });
    batch::destroy_empty(slots);

    let enabled = enabled_inventories(config, entity);
    let mut receipts = vector[];
    keys.length().do!(|i| receipts.push_back(mint_checked(
        config,
        collection,
        entity,
        &enabled,
        keys[i],
        totals[i],
        decimals[i],
        ctx,
    )));
    receipts
}

/// Burn `receipts` and free what they claim as `Item`s, one per row: `quantities[i]`
/// base units of receipt asset `asset_ids[i]` from Inventory `inventory_ids[i]`.
/// The rows must add up to exactly what the receipts claim, per asset. Each
/// Inventory's items come out under one world request; each must be online and
/// hold its rows. Returns the items in row order. The caller must deposit them
/// into entities docked with the vault in the same transaction.
///
/// Needs no `Variant`: the item decimals come from the record made on deposit
/// (`vault::recorded_decimals`). Receipts minted by version 1 may need
/// `record_decimals` first.
public fun redeem_items(
    registry: &VaultRegistry,
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    receipts: vector<Balance>,
    asset_ids: vector<u64>,
    inventory_ids: vector<u64>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Item> {
    registry.assert_current();
    batch::assert_rows(vector[asset_ids.length(), inventory_ids.length(), quantities.length()]);
    assert!(!receipts.is_empty(), EWrongTotal);
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let mut assets = vector[];
    let mut owed = vector[];
    receipts.do!(|receipt| {
        let balance_id = object::id(&receipt);
        let (key, quantity, amount, decimals) = vault::burn_recorded(
            config,
            collection,
            receipt,
            ctx,
        );
        emit_redeemed(config, entity, balance_id, key, quantity, amount, decimals, ctx);
        let asset_id = vault::asset_id(&key);
        let (found, index) = assets.index_of(&asset_id);
        if (found) *&mut owed[index] = owed[index] + quantity
        else {
            assets.push_back(asset_id);
            owed.push_back(quantity);
        }
    });
    asset_ids.zip_do_ref!(&quantities, |asset_id, quantity| {
        let (found, index) = assets.index_of(asset_id);
        assert!(found && owed[index] >= *quantity, EWrongTotal);
        *&mut owed[index] = owed[index] - *quantity;
    });
    owed.do!(|left| assert!(left == 0, EWrongTotal));

    let keys = asset_ids.map_ref!(|asset_id| config.asset_key(*asset_id));
    let mut slots = batch::slots(keys.length());
    let (ids, rows) = batch::group(&inventory_ids);
    ids.zip_do!(rows, |id, rows| {
        let items = free_items(
            config,
            entity,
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

/// Give `items` to the vault for good, with no receipt: `items[i]` goes into
/// Inventory `inventory_ids[i]`, each Inventory's under one world request.
/// The items back the receipts already out, so this is how anyone makes a
/// short vault whole again: once its Inventories hold what the receipts for an
/// item claim, it takes deposits of that item again. Beyond that, donated items
/// are surplus that no receipt claims. Every item must come from an entity
/// docked with the vault; every Inventory must take deposits, be online and
/// have room, so nothing can be donated while deposits are closed.
public fun donate_items(
    registry: &VaultRegistry,
    config: &VaultConfig,
    entity: &mut Entity,
    items: vector<Item>,
    inventory_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    registry.assert_current();
    batch::assert_rows(vector[items.length(), inventory_ids.length()]);
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let asset_ids = items.map_ref!(|item| vault::asset_id(&item.key()));
    let quantities = items.map_ref!(|item| item.quantity());
    let mut slots = batch::slots(items.length());
    batch::scatter(&mut slots, &vector::tabulate!(items.length(), |row| row), items);
    let (ids, rows) = batch::group(&inventory_ids);
    ids.zip_do!(rows, |id, rows| {
        let items = batch::take(&mut slots, &rows);
        lock_items(config, entity, id, items, clock, ctx);
    });
    batch::destroy_empty(slots);
    event::emit(ItemsDonatedEvent {
        entity_id: entity.id(),
        vault_config_id: object::id(config),
        asset_ids,
        inventory_ids,
        quantities,
        donor: ctx.sender(),
    });
}

/// Record the item decimals of `variant`'s receipts, so that `redeem_items` can
/// pay them. Only receipts version 1 minted, with none minted since, lack it.
/// Anyone may call it: the decimals come from the world's frozen record.
public fun record_decimals(
    registry: &VaultRegistry,
    config: &VaultConfig,
    collection: &mut Collection,
    variant: &Variant,
) {
    registry.assert_current();
    assert!(object::id(collection) == config.collection_id(), EWrongCollection);
    let key = variant.key();
    assert!(key.tenant() == config.tenant(), EWrongTenant);
    let asset_id = vault::asset_id(&key);
    assert!(vault::total_supply(collection, asset_id) > 0, ENoReceipts);
    vault::record_decimals(config, collection, asset_id, variant.decimals());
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

public fun move_action(): String { string::utf8(MOVE_ACTION) }

/// Name of the vault's deposit action on Inventory `inventory_id`.
public fun deposit_action_for(config: &VaultConfig, inventory_id: u64): String {
    action_for(deposit_action(), config.inventory_id(), inventory_id)
}

/// Name of the vault's redeem action on Inventory `inventory_id`.
public fun redeem_action_for(config: &VaultConfig, inventory_id: u64): String {
    action_for(redeem_action(), config.inventory_id(), inventory_id)
}

/// Name of the action `custody::move_stock` deposits through on Inventory
/// `inventory_id`. Closing deposits leaves it in place.
public fun move_action_for(config: &VaultConfig, inventory_id: u64): String {
    action_for(move_action(), config.inventory_id(), inventory_id)
}

/// Component ids of the Inventories installed on `entity` that back the vault's
/// receipts. None while the vault is reclaimed: nothing redeems then. Aborts
/// unless `entity` is the vault's own.
public fun enabled_inventories(config: &VaultConfig, entity: &Entity): vector<u64> {
    assert!(config.home_entity_id() == entity.id(), EWrongEntity);
    // The owner of a reclaimed entity can add actions of the vault's names.
    if (config.is_reclaimed()) return vector[];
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
/// `inventory::uninstall` / `migrate`), and while the vault is reclaimed, when
/// no Inventory backs it.
public fun is_solvent(
    config: &VaultConfig,
    collection: &Collection,
    entity: &Entity,
    variant: &Variant,
): bool {
    assert!(config.home_entity_id() == entity.id(), EWrongEntity);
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
        enable_move(config, entity, cap, id, ctx);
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

/// `move_stock`'s way into Inventory `inventory_id`. The same requirements as
/// the deposit action, under a name closing deposits leaves alone. Only this
/// package can meet `Mint`, and only `move_stock` names this action, after
/// freeing the same items from another of the vault's Inventories.
public(package) fun enable_move(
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
    enable(entity, cap, move_action_for(config, inventory_id), requirements, ctx);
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
    let enabled = enabled_inventories(config, entity);
    mint_checked(config, collection, entity, &enabled, key, quantity, decimals, ctx)
}

/// `mint_receipt` over the vault's `enabled` Inventories, already listed.
fun mint_checked(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &Entity,
    enabled: &vector<u64>,
    key: VariantKey,
    quantity: u64,
    decimals: u8,
    ctx: &mut TxContext,
): Balance {
    let asset_id = vault::asset_id(&key);
    let unit = vault::unit_for_decimals(decimals) as u128;
    let outstanding = vault::total_supply(collection, asset_id) as u128;
    let mut held = 0u128;
    enabled.do_ref!(|id| held = held + (inventory::balance_of(entity, *id, key) as u128));
    assert!(held >= outstanding * unit + (quantity as u128), EShortOfItem);
    vault::record_decimals(config, collection, asset_id, decimals);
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
    let mut req = start_deposit(config, entity, inventory_id, ctx);
    inventory::deposit(entity, &mut req, item);
    finish_deposit(entity, req, clock);
}

/// `lock_item` for several items, under one world request.
public(package) fun lock_items(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    items: vector<Item>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start_deposit(config, entity, inventory_id, ctx);
    inventory::deposit_batch(entity, &mut req, items);
    finish_deposit(entity, req, clock);
}

/// Put `items`, just freed from another of the vault's Inventories, into
/// Inventory `inventory_id`, under one world request. Uses the move action, so
/// it works while deposits are closed. Mints nothing: the items back the
/// receipts they backed before.
public(package) fun move_in_items(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    items: vector<Item>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config.assert_not_reclaimed();
    // Another vault's entity has actions of the same names.
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let name = move_action_for(config, inventory_id);
    assert!(entity.has_owner_action(name), EMoveNotEnabled);
    let mut req = entity.interact(name, ctx);
    pop_mint(&mut req);
    inventory::deposit_batch(entity, &mut req, items);
    finish_deposit(entity, req, clock);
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
    let mut req = start_withdrawal(config, entity, inventory_id, ctx);
    let item = inventory::withdraw(entity, &mut req, key, quantity, ctx);
    finish_withdrawal(entity, req, clock);
    item
}

/// `free_item` for several items, under one world request. Returns them in order.
public(package) fun free_items(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    keys: vector<VariantKey>,
    quantities: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): vector<Item> {
    let mut req = start_withdrawal(config, entity, inventory_id, ctx);
    let items = inventory::withdraw_batch(entity, &mut req, keys, quantities, ctx);
    finish_withdrawal(entity, req, clock);
    items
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
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let balance_id = object::id(&receipt);
    let (key, quantity, amount) = vault::burn(config, collection, receipt, variant, ctx);
    emit_redeemed(config, entity, balance_id, key, quantity, amount, variant.decimals(), ctx);
    (key, quantity)
}

fun emit_redeemed(
    config: &VaultConfig,
    entity: &Entity,
    balance_id: ID,
    key: VariantKey,
    quantity: u64,
    amount: u64,
    decimals: u8,
    ctx: &TxContext,
) {
    event::emit(ReceiptRedeemedEvent {
        entity_id: entity.id(),
        collection_id: config.collection_id(),
        balance_id,
        asset_id: vault::asset_id(&key),
        key,
        quantity,
        amount,
        receipt_decimals: vault::receipt_decimals_for(decimals),
        redeemer: ctx.sender(),
    });
}

/// Open a deposit into the vault's Inventory `inventory_id`, past its `Mint` marker.
fun start_deposit(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    ctx: &mut TxContext,
): Request {
    config.assert_not_reclaimed();
    // Another vault's entity has actions of the same names.
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let name = deposit_action_for(config, inventory_id);
    if (!entity.has_owner_action(name)) {
        // The primary action is there exactly while deposits are open.
        assert!(entity.has_owner_action(deposit_action()), EDepositsClosed);
        abort EDepositsNotEnabled
    };
    let mut req = entity.interact(name, ctx);
    pop_mint(&mut req);
    req
}

fun finish_deposit(entity: &mut Entity, mut req: Request, clock: &Clock) {
    grid_load::assert_online(entity, &mut req, clock);
    // `CargoIn` resolves to the vault's rule, `[Mint]`.
    access::resolve(entity, &mut req);
    pop_mint(&mut req);
    entity.complete_request(req);
}

/// Open a withdrawal from the vault's Inventory `inventory_id`, past its `Redeem` marker.
fun start_withdrawal(
    config: &VaultConfig,
    entity: &mut Entity,
    inventory_id: u64,
    ctx: &mut TxContext,
): Request {
    config.assert_not_reclaimed();
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let name = redeem_action_for(config, inventory_id);
    assert!(entity.has_owner_action(name), ERedeemNotEnabled);
    let mut req = entity.interact(name, ctx);
    pop_redeem(&mut req);
    req
}

fun finish_withdrawal(entity: &mut Entity, mut req: Request, clock: &Clock) {
    grid_load::assert_online(entity, &mut req, clock);
    // `CargoOut` resolves to the vault's rule, `[Redeem]`.
    access::resolve(entity, &mut req);
    pop_redeem(&mut req);
    entity.complete_request(req);
}

/// For version 1's single-item deposit: abort with `EPrimaryFull`, rather than
/// the world's `EOverCapacity`, if `item` does not fit in the primary Inventory
/// but the vault has another. Computes the volume as the world does: the
/// item's stack is rounded up as a whole.
fun assert_primary_has_room(config: &VaultConfig, entity: &Entity, item: &Item) {
    let enabled = enabled_inventories(config, entity);
    let primary = config.inventory_id();
    if (enabled.length() < 2 || !enabled.contains(&primary)) return;
    let inv = inventory::inventory(entity, primary);
    let bag = inv.items();
    let key = item.key();
    let after = item::stack_volume(item.unit_volume(), bag.balance(key) + item.quantity(), item.decimals());
    let used = (inv.used() - bag.volume_of(key) as u128) + (after as u128);
    assert!(used <= (inv.capacity() as u128), EPrimaryFull);
}

/// For version 1's single-receipt redemption: abort with `EStockElsewhere`,
/// rather than the world's `EInsufficientQuantity`, if the primary Inventory
/// holds less than `quantity` of `key` but the vault's Inventories together
/// hold enough.
fun assert_primary_holds(config: &VaultConfig, entity: &Entity, key: VariantKey, quantity: u64) {
    let primary = config.inventory_id();
    let mut here = 0;
    let mut held = 0u128;
    enabled_inventories(config, entity).do!(|id| {
        let balance = inventory::balance_of(entity, id, key);
        held = held + (balance as u128);
        if (id == primary) here = balance;
    });
    assert!(here >= quantity || held < (quantity as u128), EStockElsewhere);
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

/// `(entity_id, asset_ids, inventory_ids, quantities, donor)`.
#[test_only]
public fun donated_fields(
    e: &ItemsDonatedEvent,
): (ID, vector<u64>, vector<u64>, vector<u64>, address) {
    (e.entity_id, e.asset_ids, e.inventory_ids, e.quantities, e.donor)
}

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
