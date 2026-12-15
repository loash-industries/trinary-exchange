#!/usr/bin/env bash
# Already executed: mainnet tx wAMjiWAtDz9m5EN7GrmxcdZc3Py1FsS99kNBKWoqQKu (2026-12-15). Kept as the record of what it did.
# MAINNET: register the four @triex c8-live names, signed by the triex.sui holder 0xed5e.
set -euo pipefail
S=${SUI:-sui}
CORE=0xbb97fa5af2504cc944a8df78dcb5c8b72c3673ca4ba8e4969a98188bf745ee54
REG=0x0e5d473a055b6b7d014af557a13ad9075157fdc19b6d51562a18511afd397727
NFT=0xc88159ee6a224820f543d726720f66f7f0405df7532b0c06bdad6e9115673e4f
OWNER=0xed5e05aef4976861b2c060b29e27ae4e6aadbbd4e155a6f2f9274beb9e8d5c33
args=()
i=0
while read -r label pinfo pkg; do
  args+=(--move-call "$CORE::move_registry::register" "@$REG" "@$NFT" "\"$label\"" @0x6 --assign cap$i
         --move-call 0x1::option::some "<0x2::object::ID>" "@$pinfo" --assign pi$i
         --move-call 0x1::option::some "<address>" "@$pkg" --assign pk$i
         --move-call 0x1::option::none "<0x2::object::ID>" --assign nn$i
         --move-call "$CORE::app_info::new" pi$i pk$i nn$i --assign ai$i
         --move-call "$CORE::move_registry::set_network" "@$REG" cap$i '"4c78adac"' ai$i)
  i=$((i+1))
done <<'NAMES'
multicoin-c8-live-v0 0xc14bcec94468a93f66a7495d912accdd18313a08c7b559a3cca60c9da5ad6f3b 0x40a757c36e3c5d1376423c519c7de7d7c48ce9bbd7c8410902c34e8b500d4d73
exchange-c8-live-v0 0x22e57e135f2f07884208c6cd6a5268a6e6a765f5caa6c176670886f42bcaa025 0x16c12cd518966ef62c0d2aa92d9a0d9322ce2f0dac900c035f7b398580b0a5ac
warehouse-receipts-c8-live-v0 0x6f9f2f1a409a09c1617192c7955091563339c1306fb82f1db88994edec493ffe 0x32580de1f0773735e5a687b81abb0b830f08769dd4e9c23d4b2b92227d158d6e
hub-adapter-c8-live-v0 0xb2daa4562866cdb675b4659444c922b1c5183d25d79ab7bc18750593bba953ce 0xe0fa970953088a2a5af47684bbc4085f503109311157bee9c1c576b4ecfee1b3
NAMES
exec $S client --client.env mainnet ptb "${args[@]}" --transfer-objects "[cap0, cap1, cap2, cap3]" "@$OWNER" --sender "@$OWNER" "$@"
