# AetherForge — Engineering Pitch

**One line:** A single HTML file that compiles its own GLSL, bakes its own PBR textures, generates its own geometry and implements its own Keccak-256 — so a dynamic on-chain NFT's stats and artwork can be rendered in real time, bit-identically to the contract that owns them.

**Live demo:** https://iamdanielyun.github.io/aetherforge/ · **Source:** https://github.com/iamdanielyun/aetherforge

---

## The problem this project is built around

Dynamic NFTs are usually demonstrated with a static JPEG and a changing JSON file. The interesting version of the problem is harder: **the on-chain state is the source of truth for a real-time 3D render**, and the renderer has to agree with the chain exactly, instantly, and without the visitor connecting a wallet.

Three constraints fall out of that, and they drove every decision below.

1. A reviewer spends **under 60 seconds** on a portfolio link and will **not** connect a crypto wallet. The demo has to be fully interactive before any chain exists.
2. If the client computes a stat differently from the contract — even by one unit of integer division — the whole premise collapses.
3. The chain must stay authoritative even when every off-chain service is down.

---

## Decisions and why

### 1. Raw WebGL2 + hand-written GLSL instead of a Three.js bundle

Three.js plus a loader stack is ~600 KB before any content and would have hidden the part of this project that is actually interesting. Writing it raw meant owning the whole pipeline — program compilation, VAOs, MRT framebuffers, the blend/depth state machine, tangent generation, the post chain — and it kept the deliverable a **single file with zero runtime dependencies** that GitHub Pages serves as-is.

Concretely, the following are implemented rather than imported:

- **Procedural PBR texture synthesis** as a multiple-render-target GLSL pass: albedo + roughness into attachment 0, tangent-space normal + metallic + rune mask into attachment 1. The height field layers fBm forging grain, Voronoi (F2−F1) hammer facets and carved rune glyphs; normals come from central differences of that same field. Re-baked on every reseed, so no texture is ever downloaded.
- **Cook-Torrance shading**: GGX NDF, height-correlated Smith visibility, Schlick Fresnel, three-point analytic rig, plus an analytic environment function (sky / forge-floor / tier-tinted horizon with a roughness-blurred hotspot) standing in for an IBL probe at a fraction of the cost and none of the asset weight.
- **Procedural geometry**: the relic is lofted from a bevelled-lens cross-section with a ricasso, parallel mid-section and clip point, a recessed fuller, a swept crossguard lofted along a different axis, a tapered grip and a faceted pommel. Every dimension is expressed as a *ratio of blade length*, so a long seed produces a longer sword rather than a needle once the mesh is normalised to a fixed stage height. Area-weighted normals and UV-derived tangents are computed in JS.
- **Post pipeline**: bright-pass, two separable 9-tap gaussians at quarter resolution, then ACES filmic tonemapping with radial chromatic aberration that spikes during a forge, vignette and grain.

**Trade-off I'd flag in review:** the analytic environment is not a real IBL, so grazing-angle reflections on a Mythic blade are an approximation rather than ground truth. For a portfolio piece the cost/weight trade is correct; for production I'd prefilter a real cubemap and add a BRDF LUT.

### 2. Deterministic on-chain power, mirrored exactly in the browser

`AetherRelic721.powerOf()` is:

```solidity
uint256 entropy = uint256(keccak256(abi.encodePacked(relic.seed, relic.tier)));
uint256 base    = 100 + (entropy % 400);
uint256 scaled  = (base * tierScalar(relic.tier)) / 100;   // integer division
return scaled + socketBonus;
```

No oracle, no stored stat table, no off-chain signer — the full stat line is reproducible from `(seed, tier, sockets)` by anyone.

To mirror it in the browser I wrote **Keccak-f[1600] in ~90 lines of BigInt JavaScript** and verified it byte-for-byte against `cast keccak` (empty input, short input, >136-byte input crossing the rate boundary, and function selectors). The same primitive then gives Wallet Mode its 4-byte selectors, so the optional chain layer also costs zero dependencies.

Verified against a live Anvil deployment for seed `828927513140` — `cast call powerOf` and `window.AetherForge.powerOf` return `231 / 608 / 583 / 2061 / 1938` across Tiers 1–5. Wallet Mode re-checks this parity on every sync and logs a warning if it ever drifts.

**Why this matters:** Demo Mode is not a mock. It is the contract's arithmetic running locally, which is what lets the zero-friction demo and the on-chain mode be the same product.

### 3. Authorized-burn isolation on the ERC-1155

The obvious implementation lets `isApprovedForAll` operators burn. That is wrong: approving a marketplace to *trade* your reagents should never let it *destroy* them. `ForgeMaterials1155.burnFrom` therefore permits only the holder themselves or an address on an explicit `burnAuthority` allowlist — the relic contract, granted at deploy time.

`testRevertsUnauthorizedBurn` encodes exactly this: an attacker is refused, then granted blanket `setApprovalForAll`, then refused again, and finally the holder's own burn is shown to succeed. `testRevertsUpgradeWithoutBurnAuthority` proves the inverse — revoke the relic contract's authority and upgrades fail cleanly instead of silently half-applying.

### 4. The chain stays authoritative when everything else is down

`tokenURI` returns complete Base64 JSON wrapping a Base64 **SVG generated on-chain** — tier, power, seed, forge count and all four sockets render in any wallet with no server involved (~374k gas as a view call, free to read). The Node indexer and the Gemini lore layer are strictly *additive*: both degrade to deterministic templates, and the client labels the source it used in the UI so nothing is ever silently faked.

The one implementation wrinkle worth naming: the SVG renderer initially blew the EVM stack (`Stack too deep`). Rather than reaching for `via-ir`, I split it into four small pure helpers — which compiles cleanly under plain `solc 0.8.24` *and* reads better.

### 5. Zero-friction demo as a product decision, not a fallback

The page boots into a local forge with reagents already in inventory. You can spin the relic, walk Tiers 1→5, seat gems, watch materials burn and toggle the AR holo shader without a wallet, a network, or a transaction. Wallet Mode is a labelled opt-in that, when it fails for *any* reason — no provider, wrong chain, rejected signature, failed read — logs the reason and drops back to Demo Mode. **The 3D canvas is never blocked behind an error modal.**

### 6. CI caught four lint classes; I fixed three of them properly

My local Foundry was a release behind the one CI installed, and the newer linter failed the build on four rule classes. Three were worth fixing rather than silencing:

- **`weak-prng`** — `claimStarterRelic` seeded from `block.prevrandao`. A block value *looks* random without being unpredictable, and nothing of value rides on this roll (the claim is one per address). I removed the block value entirely and derive the seed from `(msg.sender, tokenCounter)`: honestly deterministic beats dishonestly random.
- **`reentrancy-events` ×3** — events emitted after external calls. `_safeMint` invokes `onERC721Received` and `_mintBatch` invokes `onERC1155BatchReceived`, so a reentrant recipient could interleave logs that off-chain indexers depend on. Events now precede those calls.
- **CEI in `upgradeRelic`** — reagent burns previously ran before the state write. Restructured to checks → effects → interactions, with the burns last. A failed burn still reverts the whole upgrade, so behaviour is unchanged; the ordering is just no longer something a reviewer has to reason about.

The fourth, **`require-revert-in-loop`**, is intentional — validating every element and reverting on the first bad one — so it carries a targeted suppression with the reason written next to it, over loops that are either fixed at four iterations or caller-bounded.

I also pinned CI to `v1.11.0` instead of `stable`. Tracking `stable` means a future lint rule can fail a build nobody touched; a pinned toolchain makes the green badge mean something.

---

## Verification

- `forge build --deny warnings` — clean on Foundry v1.11.0: zero `Warning (3420)` and zero linter findings, Solc 0.8.24, optimizer on.
- `forge test -vv` — **12 passed, 0 failed**, covering material burn accounting, deterministic power mutation, non-owner rejection on both upgrade and socket paths, full Common→Mythic progression with exact reagent totals (60 / 19 / 5), the Mythic ceiling, socket unlock curve and bounds, zero-address wiring, one-shot starter claims, and `tokenURI` attribute integrity decoded in-test from Base64.
- `forge script DeployAetherForge` — completes cleanly on a local Anvil chain; client ↔ chain power parity verified by `cast call`.
- `tests/smoke.spec.mjs` — Playwright asserts zero console errors and zero failed network requests, confirms the frame loop is advancing, re-checks the Keccak parity in-browser, and captures Common / Rare / Mythic / Holographic screenshots at 1440×900 and 390×844.
- `.github/workflows/contracts.yml` runs `forge build --deny-warnings`, the test suite and the gas report on every push and pull request.

---

## Résumé bullets

- Built a **zero-dependency WebGL2/GLSL 3D renderer** in a single HTML file — multiple-render-target procedural PBR texture synthesis, Cook-Torrance shading with analytic IBL approximation, runtime-generated lofted geometry with computed tangents, a 2,400-particle additive VFX system and a bright-pass/gaussian/ACES post chain — shipped on GitHub Pages with no bundler, no engine and no asset downloads.
- Implemented **Keccak-256 (Keccak-f[1600]) and an ABI codec from scratch in JavaScript**, verified byte-for-byte against Foundry's `cast`, so the browser reproduces a Solidity contract's integer stat math exactly and talks to it over EIP-1193 without ethers.js or web3.js.
- Designed and shipped a **Solidity 0.8.24 / OpenZeppelin v5 dynamic-NFT crafting economy** (ERC-1155 reagents → ERC-721 relics across five tiers with tier-gated sockets), including **authorized-burn isolation** that prevents marketplace operator approvals from destroying player inventory, and a fully on-chain Base64 JSON + SVG `tokenURI` that stays valid with every off-chain service offline.
- Delivered the project with **warning-free builds, 12 passing Foundry tests with a documented gas table, an automated Playwright console/network/screenshot smoke test, and GitHub Actions CI/CD** to GitHub Pages — with a zero-friction demo mode that needs no wallet, and a secret boundary that keeps API keys strictly server-side (CI fails the build if a key-shaped string reaches the published client).

---

## What I would build next

1. **Prefiltered IBL** — replace the analytic environment with a real cubemap + split-sum BRDF LUT for physically correct grazing reflections.
2. **GPU particle simulation** — move the 2,400-particle pool into transform feedback and raise the budget by an order of magnitude.
3. **Event-driven state** — subscribe to `RelicMinted` / `RelicUpgraded` / `SocketUpdated` via `eth_subscribe` instead of post-transaction polling, so a second browser watching the same relic animates live.
4. **Invariant and fuzz testing** — `forge test --fuzz-runs` over the socket/tier space plus an invariant suite asserting reagent conservation across arbitrary call sequences.

---

**Daniel Yun** · MIT licensed · [github.com/iamdanielyun/aetherforge](https://github.com/iamdanielyun/aetherforge)
