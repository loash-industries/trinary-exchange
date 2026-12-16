# Releasing a Package

multicoin, triex and warehouse_receipts are upgraded only through `.github/workflows/release.yml`. The flow is armature's, ported as-is: see armature's [docs/releases.md](https://github.com/loash-industries/armature/blob/main/docs/releases.md) for how a release happens, the gate, dependency ordering and the toolchain. This page covers only what differs here.

## The Release Team

The UpgradeCaps belong in the vault of the devops OU `0x23e4ec6251f699b5ab6158eeb5f67f7b9975336eb9dd13074e15b03b9b634a83` (vault `0xcbf6a1f2445c304c40cf82ef80b75d87d83f25ba59aa0eaca4df48b1576055ac`), a Board OU on the live armature framework (`0x32b1…9a32`). `ProposeUpgrade` and `AdoptUpgradeCap` are enabled on it. signer-api picks this team, rather than armature's, from the repository in the release token, so the routes and request bodies are the same as armature's.

Only `live` (c8-live) is released from this repository. Its records are in `deployments/live.json`.

## Packages

| Package | Released here | Why |
|---|---|---|
| multicoin | yes | |
| triex | yes | |
| warehouse_receipts | yes | |
| triex_hub_operator_adapter | never | `fee_policy::pin_operator_adapter` consumed its UpgradeCap, so the package is immutable. Changing the adapter means a fresh triex publish. Its record keeps `autoPropose: false`, and release.yml doesn't offer it. |

## Differences From Armature

- **Execute is dispatched by hand.** armature-app-api's releases page dispatches only armature's release.yml. After the vote passes, dispatch release.yml with action `execute` and the proposal ID.
- **`create-package-info` is for TENT only so far.** multicoin, triex and warehouse_receipts got their PackageInfos from the publisher before their caps moved. TENT's cap was adopted into the devops vault first, so it gets one through armature_mvr's `CreatePackageInfo` (armature_mvr v1 on live, armature#228; signer-api#49). Run once: `governance-propose` with `enable-create-package-info`, the human member votes, `governance-execute`. Then `governance-propose` with `create-package-info` and package `tent`, vote, `governance-execute`; the PackageInfo goes to signer-api's MVR writer and `@triex/token` is registered against it.
- **`tent` is offered for governance only.** It has no record in `deployments/live.json` yet, so `dry-run`, `propose` and `git-versioning-backfill` refuse it until one is added.
- **Tests run with `--package-size 16` and the default gas limit.** triex's test build exceeds sui 1.86's default loaded-package bound, and its workload tests exceed armature's `-i 1000000000`.
- **No formatting or version-floor gates.** armature's `check_version_gates.py` and `check_request_gates.py` are specific to the armature framework, and this repository isn't formatted with prettier-move.

## Setup Still Needed

Before the first release can run:

1. **Caps adopted.** The three UpgradeCaps are with `0xf30f…d36a`, the OU's only member. For each cap, that member proposes, votes and executes `AdoptUpgradeCap` (`board_voting::ticket_from_vote<AdoptUpgradeCap>` then `upgrade_ops::execute_adopt_upgrade_cap`, passing the cap by value). Then set `custody`/`capHolder` in `deployments/live.json` and drop `autoPropose: false` for the three packages.
2. **signer-api seat on the team.** An `AddMember` vote adds signer-api's release seat key to the devops OU, so it can propose and vote.
3. **signer-api configured for this repository**, with its numeric repository ID, workflow ref, packages and release team.
4. **GitHub.**
   - Create the environments `release-live` (main only; variable `SIGNER_API_URL`, optional `RELEASES_URL`; `RELEASE_APP_ID` and secret `RELEASE_APP_PRIVATE_KEY`) and `release-approval` (required reviewer).
   - Install the release GitHub App on this repository, with a bypass for pull requests on main (triex-root-infra `github_environments.tf`, `github_rulesets.tf`).
5. **Git versioning.** After 1–3, dispatch `git-versioning-backfill` for each package to record `48fbbe4` as version 1's commit on its PackageInfo. The adapter's PackageInfo needs the same entry written by the MVR writer directly, since no release target will ever name it.
