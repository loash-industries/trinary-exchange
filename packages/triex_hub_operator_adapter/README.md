# triex_hub_operator_adapter

The adapter `triex::fee_policy` pins with `pin_operator_adapter`. It lets the
operator of a warehouse-receipt hub choose and change the address that receives
the hub operator share of fees on every multicoin pool trading that hub's
collection.

Triex stores one payout address per `collection_id`, in the shared
`fee_policy::OperatorPayouts` object. Only this package can write it, and it
writes only for the holder of the vault's warehouse_receipts `OperatorCap`
(the cap `receipt::create_vault`, or later `custody::resume_vault` or
`custody::cancel_reclaim`, returned for that `VaultConfig`).

Cycle 8: `create_vault` parks the world entity's owner `AccessCap` on the
`VaultConfig`, so nobody holds a structure cap for a working vault hub. The
`OperatorCap` stands in for it: at most one per vault, `key, store`,
transferable. The adapter reads no world object.

An operator can take the structure cap back: `custody::reclaim` at once when no
receipt is outstanding for anything the vault holds, or
`custody::announce_reclaim` with 7 days' notice otherwise. Both delete the
`OperatorCap`. The payout address stays as it is, and claims keep paying it,
until the vault is resumed (or the notice cancelled) and the holder of the new
`OperatorCap` calls `update_operator`. An operator giving up the structure
should first claim every pool and re-point the address.

## Entry points

| Function | When |
|---|---|
| `register_operator_for_new_vault(payouts, &PendingVault, &OperatorCap, beneficiary)` | First-time hub setup, inside the same PTB as `receipt::create_vault` … `receipt::share_vault` |
| `register_operator(payouts, &VaultConfig, &OperatorCap, beneficiary)` | A vault created earlier, or re-registering after an admin destroy |
| `update_operator(payouts, &VaultConfig, &OperatorCap, beneficiary)` | Re-point an existing payout address (new operator, new partner, OU treasury) |

`beneficiary` is any address: the operator, a partner, or an armature
`TreasuryVault` (its permissionless `treasury_vault::claim_coin` sweeps coins
sent to its address).

Claiming is unchanged and permissionless:
`triex::multicoin_pool::claim_operator_share` pays the registered address and the
treasury, per pool.

### First-time setup PTB (`/permissions`)

With the hub's owner cap parked on the owner's Character (how the game ships
structure caps):

```
(cap, borrowed)     = core::entity::borrow_access(...)      // the hub's AccessCap, from the Character
(pending, operator) = warehouse_receipts::receipt::create_vault(vaultRegistry, hub, cap, borrowed, inventoryId)
                      hub_adapter::register_operator_for_new_vault(operatorPayouts, pending, operator, sender)
                      warehouse_receipts::receipt::share_vault(pending)
                      transfer::public_transfer(operator, sender)
```

`create_vault` keeps the hub's `AccessCap` (it goes to the vault, not back to the
Character). With the cap held directly in the wallet, use
`create_vault_with_held_cap(vaultRegistry, hub, cap, inventoryId)` instead.

For a hub whose vault already exists, run
`register_operator(operatorPayouts, vaultConfig, operatorCap, sender)` alone, and
skip it when `fee_policy::operator_beneficiary(collection_id)` is already set
(it aborts with `EAlreadyRegistered`).

### Selling a hub

Selling the hub is selling its `OperatorCap`, which includes the right to
take the structure back. The payout address does not
follow the cap, so the seller hands over in one PTB:
`update_operator(…, buyerAddress)` → transfer the `OperatorCap`. Any backlog
still unclaimed at that point pays the buyer, so the seller claims every pool
first. If the buyer is already the payee, `update_operator` is a no-op (no
write, no events) rather than an abort, so the PTB needs no pre-check. Each
world entity has at most one vault, so one collection to rotate.

## Events

Per `collection_id`, the full lifecycle is on the event stream:

| Event | Package | Emitted by |
|---|---|---|
| `OperatorAdapterAuthorized { adapter }` | triex | admin pin / clear |
| `OperatorBeneficiaryRegistered { collection_id, beneficiary }` | triex | registration |
| `HubOperatorRegistered { collection_id, entity_id, vault_config_id, operator_cap_id, beneficiary, registered_by }` | adapter | registration |
| `OperatorBeneficiaryChanged { collection_id, previous, beneficiary }` | triex | rotation |
| `HubOperatorChanged { collection_id, entity_id, vault_config_id, operator_cap_id, previous, beneficiary, changed_by }` | adapter | rotation |
| `OperatorBeneficiaryDestroyed { collection_id }` | triex | admin destroy |
| `OperatorShareClaimed { pool_id, collection_id, beneficiary, amount, timestamp }` | triex | each payout |

In the first-time setup PTB, `warehouse_receipts::receipt::VaultInitializedEvent`
(emitted by `create_vault`, and carrying `operator_cap_id`) precedes the
registration events.

Cycle 7 → 8: the adapter events keep their layout (four `ID`s, then
addresses), but fields 2 and 4 changed meaning and name: `storage_unit_id` →
`entity_id` (the world `Entity` the vault is bound to) and `owner_cap_id` →
`operator_cap_id`. Positional BCS decoders keep working; anything that reads
them by name must be updated.

## Abort codes

| Code | Name | Meaning |
|---|---|---|
| 0 | `ENotVaultOperator` | The `OperatorCap` is not the one issued for this `VaultConfig` |
| 1 | `EAlreadyRegistered` | The collection already has a payout address; use `update_operator` |

(Cycle 7's code 2, `EStorageUnitMismatch`, is gone: there is no storage unit
argument to mismatch.)

From `triex::fee_policy`:

| Code | Name | Meaning |
|---|---|---|
| 9 | `ENoAuthorizedAdapter` | The admin has not pinned the adapter, or has cleared it |
| 16 | `ENoPinnedAdapter` | `set_operator_adapter` or multicoin pricing before any adapter is pinned |
| 17 | `EAdapterUpgradeCapMismatch` | The `UpgradeCap` given to `pin_operator_adapter` is not this package's, or this package has been upgraded |
| 12 | `EOperatorBeneficiaryNotRegistered` | `update_operator` with nothing to rotate; use `register_operator` |

## Deploy

Per `OperatorPayouts` (the pin is permanent on it):

1. Publish `triex` and `warehouse_receipts` for the cycle first. The adapter
   depends on both (and on `multicoin`) by local path, so it links against
   whatever those packages' `Published.toml` record for the build env. The
   world-contracts pins in `Move.toml` must equal `warehouse_receipts`'.
2. `sui client publish --build-env <env>` (`ptu` or `live`). Keep the
   `UpgradeCap` it creates; the pin needs it. Do not upgrade the package first:
   `HubAdapterWitness` is defined in its first version, and the pin refuses a
   cap upgraded past the version that defines the witness.
3. Check the published adapter's linkage before pinning. `ptu` and `live`
   share a chain id until mainnet, so the toolchain cannot tell their records
   apart, and the pin does not check linkage: an adapter linked against the
   other env's triex or warehouse_receipts would pin, then abort on every
   registration, for the life of this `OperatorPayouts`. Read the package
   object (`sui client object <adapter package id> --json`) and confirm its
   `linkage_table` maps triex and warehouse_receipts (by original id) to the
   `published-at` ids this env's `OperatorPayouts` and `VaultRegistry` come
   from.
4. Check `fee_policy::pinned_operator_adapter` is `none`, then the admin calls
   `fee_policy::pin_operator_adapter<<ADAPTER>::hub_adapter::HubAdapterWitness>(operatorPayouts, adminCap, adapterUpgradeCap)`.
   One transaction pins the type, opens registration, and makes this package
   immutable by deleting its `UpgradeCap`; the same address must hold the
   admin cap and the adapter's `UpgradeCap`. Check that the
   `OperatorAdapterAuthorized` event names `HubAdapterWitness`.
5. Only now run `fee_policy::bootstrap_quote` for each quote: it aborts with
   `ENoPinnedAdapter` until step 4 has happened, so no multicoin pool can exist
   before the pin.

When a cycle fresh-publishes triex (new `OperatorPayouts`), republish this package
against it and repeat. Within a cycle triex is upgraded in place, and this
package stays as published. The pin only accepts the warehouse_receipts types
this package was linked against, so fresh-publishing warehouse_receipts
without a fresh triex leaves new vaults unable to register.

## Trust and limits

Only the holder of a vault's `OperatorCap` can register or re-point its
collection, *as a user*. Also able to re-point a hub, and trusted accordingly:

- this package's `UpgradeCap` — no longer: the pin deletes it;
- the warehouse_receipts `UpgradeCap` — it guards "one `OperatorCap` per vault"
  and `OperatorCap.vault_id`.

Cycle 7's world-side trust (AdminACL sponsors acting as any character through
`character::update_address`, the world `UpgradeCap` guarding
`StorageUnit.owner_cap_id`) no longer applies: the adapter reads no world
object. If an operator parks the `OperatorCap` on a Character or in another
object, whoever can take it out of there can write.

The one dead end is a lost `OperatorCap` (sent to an address nobody controls,
or wrapped for good): that collection's payout address is frozen at its last
value, and an admin destroy after that cannot be undone by re-registration.
What happens to the world entity itself no longer matters.

Every adapter write takes `&mut OperatorPayouts`, which no order reads: heavy
registration or rotation traffic contends only with other registrations and
with claims, never with trading. (Before Cycle 8 the mapping lived on
`FeePolicy`, so any sender could contend with every trade through this path;
see TRIEX-149.)

## Tests

`sui move test --package-size 16` (sui ≥ 1.81) runs unit tests
(`hub_adapter_tests`) and end-to-end tests (`hub_operator_e2e_tests`: a powered
cycle-8 hub, a ship docked at it checking items in for warehouse receipts, the
receipts traded on a real multicoin pool, fees accrued and claimed through
setup, after-the-fact registration, rotation, sale and admin destroy).
`sui move test --coverage --package-size 16` reports 100% for `hub_adapter`.

`--package-size 16` is required here for the same reason as in `triex`: a test
build compiles the local `triex` dependency together with its test modules,
and that is larger than the Move VM's default 10 MB per-package arena. Without
the flag every test fails with `PACKAGE_ARENA_LIMIT_REACHED`.
