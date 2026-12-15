#!/usr/bin/env bash
# LIVE (testnet): adopt the multicoin, triex and warehouse_receipts UpgradeCaps
# into the devops OU 0x23e4…4a83's capability vault. Run as 0xf30f…d36a (the
# OU's only board member, and the caps' owner): one submit_vote_execute per
# cap (AdoptUpgradeCap has no execution delay and 0xf30f's vote meets quorum),
# then upgrade_ops::execute_adopt_upgrade_cap with the cap by value. Usage:
#   CLIENT_FLAGS='--client.env live' ./adopt-caps-devops-ou.sh [--dry-run]
set -euo pipefail
S=${SUI:-sui}
FW=0x32b1f98d0083a082e6b75a62471960c07f54efc6f37bf620278d06b2fd8e9a32
PR=0xab440115e2c3653d89260fd80d02591200c8cec5eb835a839cc623e982dc735b
OU=0x23e4ec6251f699b5ab6158eeb5f67f7b9975336eb9dd13074e15b03b9b634a83
VAULT=0xcbf6a1f2445c304c40cf82ef80b75d87d83f25ba59aa0eaca4df48b1576055ac
FREEZE=0x951a8a56be6006b035acdd8100111ffa03f82630cd2a894606883e2670a093f6
args=()
i=0
while read -r pkg cap; do
  args+=(--move-call "$PR::adopt_upgrade_cap::new" "@$cap" "@$pkg" --assign p$i
         --move-call "$FW::board_voting::submit_vote_execute<$PR::adopt_upgrade_cap::AdoptUpgradeCap>" "@$OU" none p$i "@$FREEZE" @0x6 --assign t$i
         --move-call "$PR::upgrade_ops::execute_adopt_upgrade_cap" "@$VAULT" "@$cap" t$i)
  i=$((i+1))
done <<'CAPS'
0x40a757c36e3c5d1376423c519c7de7d7c48ce9bbd7c8410902c34e8b500d4d73 0x94dbc415aa8940787d742f70c486e4dd3cd3734493cce8d64366764fff34545e
0x16c12cd518966ef62c0d2aa92d9a0d9322ce2f0dac900c035f7b398580b0a5ac 0x440765ca645f01e2723285dd0d02ebb4c61d7d176eafb4b1e8e010e189ea4694
0x32580de1f0773735e5a687b81abb0b830f08769dd4e9c23d4b2b92227d158d6e 0x3048161be05988f7a6bd372e35d411969fc094bc95c7f27c480ce59f4309ee22
CAPS
# Then add signer-api's release seat (0x1c4b…0d6c, the seat on armature's live
# release team 0xf8e7…64fc) to the board, so it can propose and vote releases.
# AddMember also has no execution delay on this OU.
SEAT=0x1c4b5649e5fdae9ff43a1122d20c9cee91f286ef42631d7b2e7659e4f7610d6c
args+=(--move-call "$FW::add_member::new" "@$SEAT" --assign am
       --move-call "$FW::board_voting::submit_vote_execute<$FW::add_member::AddMember>" "@$OU" none am "@$FREEZE" @0x6 --assign tam
       --move-call "$FW::member_ops::execute_add_member" "@$OU" tam)
exec $S client ${CLIENT_FLAGS:-} ptb "${args[@]}" "$@"
