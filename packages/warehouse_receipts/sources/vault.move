/// Warehouse receipt vaults on world-contracts v1 with ADR 0007 access control.
///
/// One `VaultConfig` per world `Entity` (TRIEX-160): its UID is derived from the
/// shared `VaultRegistry` under the entity id, so a second vault for the same
/// entity aborts and anyone can derive the config's address without an index.
///
/// The config custodies two things: the MultiCoin `CollectionCap`, and the
/// entity's owner `AccessCap`, which sits on the config as a child object. Only
/// this package can lend it out (`access_cap::receive` needs the config's
/// `&mut UID`), and every loan is returned before the call ends.
///
/// A receipt's `asset_id` is `(variant_id << 32) | type_id`, the same composed
/// key the game client and the app already use, so no reverse table is needed.
///
/// Receipts are exact, 1:1 bearer claims. One receipt unit is the smallest
/// amount the world moves: 0.0001 kg for a mass item (10^5 base units at 9
/// decimals), one item for a unit item. Every Item the world creates is a whole
/// number of those, so a deposit converts exactly and any receipt amount is a
/// quantity the world accepts. The world's 0.01 kg minimum still applies to
/// every redemption and to what it leaves in the vault (ADR 0006), so holders of
/// the last few receipts of an item may need to join them to redeem.
///
/// `warehouse_receipts::custody` can hand the owner cap back at any time, unless
/// the operator has renounced that for good (`reclaim_renounced`). The config is
/// then *reclaimed*: it is
/// shared for good, so it stays, but its `entity_id` is 0x0, which no entity
/// has. Every mint, redemption and upkeep call checks `entity_id` first, in
/// every published version of this package, so none of them works until
/// `custody::resume_vault` binds the config to its entity again.
///
/// The config stores nothing per asset. A deposit reads the item's decimals
/// from the `Item`; a redemption reads them from the item's world `Variant`,
/// which is frozen, so they cannot drift between the two.
module warehouse_receipts::vault;

use core::access_cap::{Self, AccessCap, ReturnReceipt};
use multicoin::multicoin::{Self, Balance, Collection, CollectionCap};
use std::string::String;
use sui::{derived_object, dynamic_field as df, transfer::Receiving};
use variant::variant::{Self, Variant, VariantKey};

// === Errors ===

#[error(code = 0)]
const EWrongCollection: vector<u8> = b"Receipt is not from this vault's collection";
#[error(code = 1)]
const EVaultExists: vector<u8> = b"This entity already has a warehouse receipt vault";
#[error(code = 2)]
const EIdTooLarge: vector<u8> = b"type_id and variant_id must each fit in 32 bits";
#[error(code = 3)]
const EWrongCap: vector<u8> = b"AccessCap is not the one this vault custodies";
#[error(code = 4)]
const EWrongOperator: vector<u8> = b"OperatorCap belongs to a different vault";
#[error(code = 5)]
const EWrongTenant: vector<u8> = b"Item is from a different tenant than the vault";
#[error(code = 6)]
const ENotWholeUnit: vector<u8> = b"Item quantity is not a whole number of receipt units";
#[error(code = 7)]
const EWrongVariant: vector<u8> = b"Variant is not the item variant of this receipt";
#[error(code = 8)]
const ENotReclaimed: vector<u8> = b"Vault still holds its entity's owner cap";
#[error(code = 9)]
const EUnitNotRecorded: vector<u8> = b"Record this item's unit first (custody::record_unit)";

// === Constants ===

const MAX_U32: u64 = 0xFFFF_FFFF;
/// Decimals the game keeps (world `inventory::item`): finer base units move only
/// in whole steps of 10^(decimals - 4).
const GAME_DECIMALS: u8 = 4;
/// Decimals of the smallest amount the world moves (`inventory::item`).
const MIN_SPLIT_DECIMALS: u8 = 2;

// === Structs ===

/// Shared registry the vault configs derive from. Created once at publish.
public struct VaultRegistry has key {
    id: UID,
}

/// Derivation key: the world entity a vault is bound to.
public struct VaultKey(ID) has copy, drop, store;

/// Dynamic-field key on a reclaimed `VaultConfig`, holding a `Reclaimed`.
public struct ReclaimedKey() has copy, drop, store;

public struct Reclaimed has drop, store {
    /// The entity the config was bound to.
    entity_id: ID,
    /// Assets with receipts outstanding when the cap left. Nothing mints while
    /// reclaimed, so their supply can only fall.
    owed: vector<u64>,
}

/// Dynamic-field key on a `VaultConfig` whose operator gave up reclaiming it.
/// Nothing removes it.
public struct ReclaimRenouncedKey() has copy, drop, store;

/// Dynamic-field key on a `VaultConfig`: base units per receipt unit of an asset.
public struct UnitKey(u64) has copy, drop, store;

/// The vault bound to one world entity. Shared. No `store`.
public struct VaultConfig has key {
    id: UID,
    /// World entity the receipts are backed by; 0x0 while reclaimed.
    entity_id: ID,
    /// The primary Inventory: deposits fill it first and redemptions try it
    /// first. Every other enabled Inventory backs the receipts equally.
    inventory_id: u64,
    /// The entity's tenant; every receipt asset is a variant in it.
    tenant: String,
    /// The entity's owner cap, parked on this object.
    access_cap_id: ID,
    collection_cap: CollectionCap,
}

/// Held by whoever runs the hub. Replaces "holds the storage unit's OwnerCap"
/// for hub-operator registration, operator-only upkeep and `custody::reclaim`.
/// At most one exists per vault: `reclaim` deletes it, `resume_vault` issues a new one.
public struct OperatorCap has key, store {
    id: UID,
    vault_id: ID,
}

// === Init ===

fun init(ctx: &mut TxContext) {
    transfer::share_object(VaultRegistry { id: object::new(ctx) });
}

// === Package Functions ===

public(package) fun create(
    registry: &mut VaultRegistry,
    entity_id: ID,
    tenant: String,
    inventory_id: u64,
    access_cap_id: ID,
    ctx: &mut TxContext,
): (VaultConfig, Collection, OperatorCap) {
    assert!(!derived_object::exists(&registry.id, VaultKey(entity_id)), EVaultExists);
    let id = derived_object::claim(&mut registry.id, VaultKey(entity_id));
    let (collection, collection_cap) = multicoin::new_collection(ctx);
    let operator = OperatorCap { id: object::new(ctx), vault_id: id.to_inner() };
    let config = VaultConfig { id, entity_id, inventory_id, tenant, access_cap_id, collection_cap };
    (config, collection, operator)
}

public(package) fun share(config: VaultConfig) {
    transfer::share_object(config);
}

/// Lend the custodied owner cap. The receipt is return-only: the caller must
/// hand both back to `take_back_cap` before the transaction ends.
public(package) fun lend_cap(
    config: &mut VaultConfig,
    ticket: Receiving<AccessCap>,
): (AccessCap, ReturnReceipt) {
    let (cap, receipt) = access_cap::receive(&mut config.id, ticket);
    assert!(object::id(&cap) == config.access_cap_id, EWrongCap);
    (cap, receipt)
}

public(package) fun take_back_cap(
    config: &mut VaultConfig,
    cap: AccessCap,
    receipt: ReturnReceipt,
) {
    access_cap::return_to(&mut config.id, cap, receipt);
}

/// Give the custodied owner cap to `new_owner` and unbind the config from its
/// entity, leaving receipts of the `owed` assets outstanding.
public(package) fun release_cap(
    config: &mut VaultConfig,
    cap: AccessCap,
    receipt: ReturnReceipt,
    owed: vector<u64>,
    new_owner: address,
) {
    access_cap::transfer_from(&mut config.id, cap, receipt, new_owner);
    df::add(&mut config.id, ReclaimedKey(), Reclaimed { entity_id: config.entity_id, owed });
    config.entity_id = @0x0.to_id();
}

/// Bind a reclaimed config to its entity again, over primary Inventory
/// `inventory_id` and owner cap `access_cap_id`. Returns the new `OperatorCap`
/// and the assets the caller must check are covered.
public(package) fun rebind(
    config: &mut VaultConfig,
    inventory_id: u64,
    access_cap_id: ID,
    ctx: &mut TxContext,
): (OperatorCap, vector<u64>) {
    assert!(config.is_reclaimed(), ENotReclaimed);
    let Reclaimed { entity_id, owed } = df::remove(&mut config.id, ReclaimedKey());
    config.entity_id = entity_id;
    config.inventory_id = inventory_id;
    config.access_cap_id = access_cap_id;
    // `reclaim` deleted the last one.
    (OperatorCap { id: object::new(ctx), vault_id: object::id(config) }, owed)
}

public(package) fun destroy_operator(cap: OperatorCap) {
    let OperatorCap { id, vault_id: _ } = cap;
    id.delete();
}

public(package) fun renounce_reclaim(config: &mut VaultConfig) {
    df::add(&mut config.id, ReclaimRenouncedKey(), true);
}

/// Keep `variant`'s receipt unit on the config. A `Variant` is frozen, so it
/// never goes stale. Returns whether it was new.
public(package) fun record_unit(config: &mut VaultConfig, variant: &Variant): bool {
    let key = variant.key();
    assert!(key.tenant() == config.tenant, EWrongTenant);
    let unit_key = UnitKey(asset_id(&key));
    let is_new = !df::exists(&config.id, unit_key);
    if (is_new) df::add(&mut config.id, unit_key, receipt_unit(variant));
    is_new
}

public(package) fun recorded_unit(config: &VaultConfig, asset_id: u64): u64 {
    assert!(df::exists(&config.id, UnitKey(asset_id)), EUnitNotRecorded);
    *df::borrow(&config.id, UnitKey(asset_id))
}

/// Mint receipts for `quantity` base units of `key`, an item with `decimals`.
/// Returns the receipt, worth exactly `quantity / unit_for_decimals(decimals)` units.
public(package) fun mint(
    config: &VaultConfig,
    collection: &mut Collection,
    key: VariantKey,
    quantity: u64,
    decimals: u8,
    ctx: &mut TxContext,
): Balance {
    assert!(key.tenant() == config.tenant, EWrongTenant);
    let asset_id = asset_id(&key);
    let unit = unit_for_decimals(decimals);
    // The world only creates whole steps, so this never rounds.
    assert!(quantity % unit == 0, ENotWholeUnit);
    multicoin::mint_balance(&config.collection_cap, collection, asset_id, quantity / unit, ctx)
}

/// Burn a receipt from this vault's collection. `variant` must be the world
/// record of the receipt's item variant. Returns `(key, quantity, amount)`: the
/// item variant, the base units it frees, and the receipt units burned.
public(package) fun burn(
    config: &VaultConfig,
    collection: &mut Collection,
    receipt: Balance,
    variant: &Variant,
    ctx: &TxContext,
): (VariantKey, u64, u64) {
    assert!(receipt.collection_id() == collection_id(config), EWrongCollection);
    let key = asset_key(config, receipt.asset_id());
    assert!(variant.key() == key, EWrongVariant);
    let unit = receipt_unit(variant);
    let amount = multicoin::burn(collection, receipt, ctx);
    // Overflows only for a claim larger than any u64 stack, whose withdraw would abort anyway.
    (key, amount * unit, amount)
}

// === View Functions ===

/// The entity backing the receipts; 0x0 while the vault is reclaimed.
public fun entity_id(config: &VaultConfig): ID { config.entity_id }

/// The owner took the entity's cap back: the vault does nothing until resumed.
public fun is_reclaimed(config: &VaultConfig): bool {
    df::exists(&config.id, ReclaimedKey())
}

/// The entity's owner cap can never leave this vault: only a redemption frees
/// the items behind its receipts (see `receipt` for what no vault can stop).
public fun reclaim_renounced(config: &VaultConfig): bool {
    df::exists(&config.id, ReclaimRenouncedKey())
}

/// The entity this vault belongs to, reclaimed or not.
public fun home_entity_id(config: &VaultConfig): ID {
    if (config.is_reclaimed()) config.reclaimed().entity_id else config.entity_id
}

/// Assets whose receipts `custody::resume_vault` must find covered. Empty
/// unless the vault is reclaimed.
public fun owed_assets(config: &VaultConfig): vector<u64> {
    if (config.is_reclaimed()) config.reclaimed().owed else vector[]
}

public fun inventory_id(config: &VaultConfig): u64 { config.inventory_id }

public fun tenant(config: &VaultConfig): String { config.tenant }

public fun access_cap_id(config: &VaultConfig): ID { config.access_cap_id }

/// Address the custodied owner cap is parked on.
public fun custody_address(config: &VaultConfig): address { config.id.to_address() }

public fun collection_id(config: &VaultConfig): ID {
    multicoin::cap_collection_id(&config.collection_cap)
}

public fun total_supply(collection: &Collection, asset_id: u64): u64 {
    multicoin::total_supply(collection, asset_id)
}

/// Base units of an item with `decimals` per receipt unit: 10^(decimals - 4)
/// for mass items (10^5, 0.0001 kg), 1 for unit items.
public fun unit_for_decimals(decimals: u8): u64 {
    if (decimals > GAME_DECIMALS) std::u64::pow(10, decimals - GAME_DECIMALS) else 1
}

/// The least the world moves of an item with `decimals`, and the smallest stack
/// it leaves, in base units: 0.01 kg for mass items, 1 for unit items.
public(package) fun smallest_move(decimals: u8): u64 {
    if (decimals > MIN_SPLIT_DECIMALS) std::u64::pow(10, decimals - MIN_SPLIT_DECIMALS) else 1
}

/// Display decimals of a receipt for an item with `decimals`: 4 for mass items
/// (12_345 units is 1.2345 kg), 0 for unit items.
public fun receipt_decimals_for(decimals: u8): u8 {
    if (decimals > GAME_DECIMALS) GAME_DECIMALS else decimals
}

/// Base units per receipt unit of the item variant `variant` records.
public fun receipt_unit(variant: &Variant): u64 { unit_for_decimals(variant.decimals()) }

public fun operator_vault_id(cap: &OperatorCap): ID { cap.vault_id }

public fun assert_operator(config: &VaultConfig, cap: &OperatorCap) {
    assert!(cap.vault_id == object::id(config), EWrongOperator);
}

/// Receipt asset id for item variant `key`: `(variant_id << 32) | type_id`.
public fun asset_id(key: &VariantKey): u64 {
    let type_id = key.type_id();
    let variant_id = key.variant_id();
    assert!(type_id <= MAX_U32 && variant_id <= MAX_U32, EIdTooLarge);
    (variant_id << 32) | type_id
}

/// The item variant behind receipt `asset_id` in this vault's tenant.
public fun asset_key(config: &VaultConfig, asset_id: u64): VariantKey {
    variant::new_key(config.tenant, asset_id & MAX_U32, asset_id >> 32)
}

public fun has_vault(registry: &VaultRegistry, entity_id: ID): bool {
    derived_object::exists(&registry.id, VaultKey(entity_id))
}

/// The address `entity_id`'s `VaultConfig` has (or will have).
public fun vault_address(registry: &VaultRegistry, entity_id: ID): address {
    derived_object::derive_address(object::id(registry), VaultKey(entity_id))
}

// === Private Functions ===

fun reclaimed(config: &VaultConfig): &Reclaimed {
    df::borrow(&config.id, ReclaimedKey())
}

// === Test Functions ===

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}
