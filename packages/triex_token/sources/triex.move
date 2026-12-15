/// The Trinary Exchange Token (TRIEX), the governance token of Trinary
/// Exchange. It is separate from CRED, the exchange's fee currency, which
/// lives in `loash-industries/cred`.
///
/// Publishing creates the currency in Sui's coin registry and hands the
/// publisher two caps:
///
/// - `TreasuryCap<TRIEX>`: mints and burns, with no supply limit. The
/// supply is never fixed or made burn-only, so whoever holds this cap can
/// keep minting and burning. A governing organization can take it over
/// and then mint and burn by vote.
/// - `MetadataCap<TRIEX>`: changes the name, description and icon URL in
/// the coin registry.
///
/// Publishing also mints the initial supply, 100,000 TRIEX, to the publisher.
/// The coin is not regulated, so no address can be blocked and transfers cannot be paused.
///
/// The registry holds the `Currency<TRIEX>` at 0xc until someone calls
/// `coin_registry::finalize_registration` in a later transaction; anyone
/// may call it.
///
/// The package holds no logic of its own beyond `init`, so it never needs
/// an upgrade: make it immutable after publishing.
module triex_token::triex;

use std::string;
use sui::coin;
use sui::coin_registry;

const DECIMALS: u8 = 9;
const SYMBOL: vector<u8> = b"TRIEX";
const NAME: vector<u8> = b"Trinary Exchange Token";
const DESCRIPTION: vector<u8> =
    b"TRIEX is the governance token of Trinary Exchange, the on-chain order book exchange for EVE Frontier on Sui.";
const ICON_URL: vector<u8> = b"https://trinary.exchange/trilith.svg";
/// 100,000 TRIEX in base units (9 decimals), minted to the publisher at publish.
const INITIAL_SUPPLY: u64 = 100_000_000_000_000;

/// One-time witness, and the coin's type: `triex_token::triex::TRIEX`.
public struct TRIEX has drop {}

fun init(otw: TRIEX, ctx: &mut TxContext) {
    let (currency, mut treasury_cap) = coin_registry::new_currency_with_otw(
        otw,
        DECIMALS,
        string::utf8(SYMBOL),
        string::utf8(NAME),
        string::utf8(DESCRIPTION),
        string::utf8(ICON_URL),
        ctx,
    );
    let metadata_cap = currency.finalize(ctx);

    let publisher = ctx.sender();
    coin::mint_and_transfer(&mut treasury_cap, INITIAL_SUPPLY, publisher, ctx);
    transfer::public_transfer(treasury_cap, publisher);
    transfer::public_transfer(metadata_cap, publisher);
}

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(TRIEX {}, ctx)
}

// === Read-only views of the constants init used ===

/// The coin's name, as registered in its Currency at publish.
public fun name(): vector<u8> { NAME }

/// The coin's symbol, as registered in its Currency at publish.
public fun symbol(): vector<u8> { SYMBOL }

public fun decimals(): u8 { DECIMALS }

/// The supply minted to the publisher at publish. Total supply moves with
/// minting and burning; read it from the TreasuryCap.
public fun initial_supply(): u64 { INITIAL_SUPPLY }

public fun icon_url(): vector<u8> { ICON_URL }
