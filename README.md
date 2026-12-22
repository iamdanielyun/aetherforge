# AetherForge

**A zero-dependency WebGL/GLSL 3D equipment forge wired to a Solidity crafting economy — burn ERC-1155 reagents, mutate an ERC-721 relic's tier, sockets, stats and artwork on-chain, and watch the 3D model change in real time.**

🔗 **Live demo:** https://iamdanielyun.github.io/aetherforge/
📄 **Engineering pitch:** [`PORTFOLIO_PITCH.md`](./PORTFOLIO_PITCH.md)

No Three.js. No bundler. No npm runtime in the browser. `index.html` is a single self-contained file that compiles its own GLSL, synthesises its own PBR textures, generates its own geometry, and implements its own Keccak-256 so that its stat math is **bit-identical to the smart contract**.

---

## 30-second tour

| | |
|---|---|
| ![Common tier](artifacts/screenshots/desktop-common.jpg) | ![Mythic tier](artifacts/screenshots/desktop-mythic.jpg) |
| **Tier 1 — Common.** Dull iron, heavy oxidation, one socket, sparse embers. | **Tier 5 — Mythic.** Polished aetheric alloy, emissive runes, four sockets, dense particle VFX. |
| ![Rare tier](artifacts/screenshots/desktop-rare.jpg) | ![Holographic AR shader](artifacts/screenshots/desktop-holographic.jpg) |
| **Tier 3 — Rare.** Progression is visible in roughness, metallic contrast and bloom. | **Holographic AR preview shader.** Additive fresnel shell, slice glitch, rolling scanlines. |

The demo opens in **Demo Mode**: a local forge you can drive immediately — spin the relic, step through Tiers 1→5, seat socket gems, burn simulated reagents and toggle the AR shader — **with no wallet, no popup and no transaction**. Wallet Mode is an opt-in toggle, never a gate.

---

## Architecture

| Layer | Key file(s) | Responsibility | Runtime / host |
|---|---|---|---|
| **3D forge client** | `index.html` | Raw WebGL2 + custom GLSL, procedural PBR synthesis, particle VFX, holographic AR preview, customization UI | Browser (GitHub Pages or `npx serve .`) |
| **Material economy** | `contracts/ForgeMaterials1155.sol` | ERC-1155 reagents (Obsidian Shard, Aether Core, Astral Catalyst) with authorized-burn isolation | EVM (local Anvil or public testnet) |
| **Dynamic relic NFT** | `contracts/AetherRelic721.sol` | ERC-721 equipment across Tiers 1–5, sockets, deterministic power, fully on-chain Base64 `tokenURI` | EVM (local Anvil or public testnet) |
| **Deploy & tests** | `script/Deploy.s.sol`, `test/AetherForge.t.sol` | `DeployAetherForge` wiring + starter seeding; 12 unit/progression tests | Foundry |
| **Metadata indexer & AI** | `indexer/metadata-service.mjs` | Zero-dependency Node service serving dynamic ERC-721 JSON + optional `@google/genai` lore | Local Node or Render / Railway / Fly.io |
| **CI/CD** | `.github/workflows/deploy-pages.yml`, `contracts.yml` | Pages deploy on push; warning-free build + test + gas report | GitHub Actions |
| **Portfolio docs** | `README.md`, `PORTFOLIO_PITCH.md` | Overview, quickstart, engineering decisions | Repository root |

---

## What is actually hand-written here

**Graphics (`index.html`, ~2,400 lines, zero dependencies)**

- **Procedural PBR texture synthesis.** A multiple-render-target GLSL pass bakes albedo + roughness into one attachment and tangent-space normal + metallic + rune mask into a second, at 512². The height field layers directional forging grain (fBm), hammered facets (Voronoi F2−F1) and engraved rune glyphs; normals come from central differences of that field. Re-synthesised whenever the seed or tier changes.
- **Cook-Torrance PBR.** GGX distribution, height-correlated Smith visibility, Schlick Fresnel, tangent-space normal mapping, a three-point analytic light rig, and an analytic environment approximation (sky / forge-floor / tier-tinted horizon with a roughness-blurred hotspot) standing in for an IBL probe.
- **Procedural geometry.** The relic is lofted from scratch each reseed — bevelled-lens blade cross-section with ricasso, parallel mid-section and clip point, a recessed fuller, a swept crossguard lofted along X, a tapered grip and a faceted pommel. Every dimension is a ratio of blade length, so seed variance changes the *silhouette* without changing the framing. Area-weighted normals and UV-derived tangents are computed on the fly.
- **Particle VFX.** A 2,400-particle CPU-simulated pool with buoyancy, swirl and swap-remove recycling, drawn as additive point sprites with perspective size attenuation. Emission density scales with tier; forging fires a 340-particle burst.
- **Holographic AR preview shader.** Vertex-stage slice glitch, additive fresnel shell with depth writes disabled so interior structure reads through, animated scanlines, and a full-frame rolling bar in the composite pass.
- **Post pipeline.** Bright-pass → two separable 9-tap gaussian blurs at quarter resolution → composite with ACES filmic tonemapping, radial chromatic aberration that spikes during a forge, vignette and film grain.
- **Keccak-256 + ABI codec, from scratch.** ~90 lines of BigInt Keccak-f[1600], verified byte-for-byte against `cast keccak`. This gives the client (a) an exact mirror of `powerOf()` so Demo Mode agrees with the chain to the digit, and (b) 4-byte function selectors for Wallet Mode without ethers.js or web3.js.
- **Polish.** Damped orbit with idle turntable, pinch zoom, keyboard shortcuts (`1`–`5`, `F`, `H`, `R`, `Space`), DPR capped at 2, responsive down to 390 px, `prefers-reduced-motion` respected, and a plain-English WebGL fallback notice if hardware acceleration is off.

**Contracts (Solidity 0.8.24, OpenZeppelin v5)**

- `ForgeMaterials1155` — three reagent IDs, one-shot starter pouches, and a `burnAuthority` allowlist. **ERC-1155 operator approval deliberately does not imply burn permission**: a marketplace approval should never let a third party destroy a player's inventory. Covered by `testRevertsUnauthorizedBurn`.
- `AetherRelic721` — five tiers, four socket slots on a tier-gated unlock curve, deterministic power from `keccak256(abi.encodePacked(seed, tier))`, seed re-derivation on every upgrade, and a complete on-chain Base64 JSON + SVG `tokenURI` that stays valid when the off-chain indexer is down.

---

## Verified results

`forge test -vv` — **12 passed, 0 failed, 0 skipped**, and `forge build --deny warnings` is clean: zero `Warning (3420)`, and zero findings from Foundry's Solidity linter (`weak-prng`, `reentrancy-events`, `uninitialized-local`, `require-revert-in-loop` all addressed — see [`PORTFOLIO_PITCH.md`](./PORTFOLIO_PITCH.md#6-ci-caught-four-lint-classes-i-fixed-three-of-them-properly)).

```
[PASS] testUpgradeBurnsMaterialsAndMutatesPower()   [PASS] testRevertsUpgradeCostPastMythic()
[PASS] testRevertsUnauthorizedBurn()                [PASS] testRevertsUpgradeWithoutBurnAuthority()
[PASS] testRevertsNonOwnerUpgrade()                 [PASS] testRevertsZeroAddressWiring()
[PASS] testFullProgressionToMythic()                [PASS] testSocketBonusIsAdditiveAndDeterministic()
[PASS] testRevertsInvalidSocketAndGem()             [PASS] testStarterPouchAndRelicAreOneShot()
[PASS] testRevertsSocketLockedBelowTier()           [PASS] testTokenURIRendersValidAttributesOffline()
```

### Gas (`forge test --gas-report`, Foundry v1.11.0, optimizer on, 200 runs)

| Contract / function | Min | Avg | Max |
|---|---:|---:|---:|
| `AetherRelic721` deployment | — | 3,282,924 | — |
| `ForgeMaterials1155` deployment | — | 1,806,138 | — |
| `upgradeRelic` | 23,811 | 48,365 | 74,035 |
| `setSocket` | 24,273 | 37,852 | 55,117 |
| `mintRelic` | 24,279 | 94,699 | 103,502 |
| `claimStarterRelic` | 23,582 | 72,132 | 120,682 |
| `claimStarterPouch` | 23,559 | 71,261 | 118,963 |
| `burnFrom` | 24,319 | 26,445 | 30,699 |
| `powerOf` (view) | 10,177 | 10,291 | 10,449 |
| `relicOf` (view) | 12,955 | 13,016 | 13,101 |
| `tokenURI` (view, full on-chain SVG) | — | 373,667 | — |

CI pins Foundry to `v1.11.0` rather than tracking `stable`, so a new lint rule in a
future release can't turn the build red without a deliberate bump.

### Client ↔ chain parity

The browser's Keccak-256 mirror was checked against a live Anvil deployment for seed `828927513140`:

| Tier | `cast call powerOf` | `window.AetherForge.powerOf` |
|---|---|---|
| 1 Common | 231 | 231 |
| 2 Uncommon | 608 | 608 |
| 3 Rare | 583 | 583 |
| 4 Epic | 2061 | 2061 |
| 5 Mythic | 1938 | 1938 |

(Power is a hash roll scaled by tier, so it is *mostly* monotonic but not guaranteed to be — that is the point of a deterministic roll rather than a lookup table.)

---

## Quickstart (macOS)

```bash
git clone --recurse-submodules https://github.com/iamdanielyun/aetherforge.git
cd aetherforge
```

**1 — Prerequisites**

```bash
git --version
node -v                      # v20+ ; this project is tested on v22
forge --version              # or: curl -L https://foundry.paradigm.xyz | bash && foundryup
```

**2 — Contracts**

```bash
forge install                # only if lib/ is empty (submodules not cloned)
forge clean && forge build && forge test -vv
forge test --gas-report
```

**3 — The 3D client** (serve over HTTP; do **not** open `index.html` via `file://`)

```bash
npx serve .                  # then open the printed URL, e.g. http://localhost:3000
```

**4 — Optional: the metadata indexer**

```bash
cp .env.example .env         # then put your real GEMINI_API_KEY in .env
set -a && source .env && set +a
node indexer/metadata-service.mjs
curl localhost:8787/health
```

The indexer runs happily with **no** key — it falls back to deterministic template lore and clearly labels the source in its response.

**5 — Optional: browser smoke test**

```bash
npm install && npx playwright install chromium
npm run test:smoke           # screenshots land in artifacts/screenshots/
```

---

## Deploying the contracts

### Local Anvil (fast demos)

```bash
anvil
```

```bash
forge script script/Deploy.s.sol:DeployAetherForge \
  --rpc-url http://127.0.0.1:8545 \
  --private-key <anvil-test-private-key> \
  --broadcast
```

`DeployAetherForge` deploys both contracts, grants the relic contract burn authority, seeds the deployer with 512/192/64 reagents, and mints one relic per tier so the gallery is never empty.

### Public testnet (Sepolia / Base Sepolia)

Use a **fresh burner wallet funded only from a faucet**. Put `RPC_URL`, `PRIVATE_KEY` and `ETHERSCAN_API_KEY` in `.env` (already gitignored), then simulate before broadcasting:

```bash
set -a && source .env && set +a
```

```bash
forge script script/Deploy.s.sol:DeployAetherForge --rpc-url "$RPC_URL"
```

```bash
forge script script/Deploy.s.sol:DeployAetherForge \
  --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast --verify
```

Then wire the addresses into the client by adding this **above** the main `<script>` in `index.html`:

```html
<script>
  window.AETHERFORGE_CONFIG = {
    chainId: '0xaa36a7',
    chainName: 'Sepolia',
    materials: '0x…',
    relics: '0x…',
    indexer: 'https://your-indexer.onrender.com',
    explorer: 'https://sepolia.etherscan.io'
  };
</script>
```

| Deployment | Address |
|---|---|
| `ForgeMaterials1155` | _not yet deployed to a public testnet_ |
| `AetherRelic721` | _not yet deployed to a public testnet_ |

---

## Hosting model & security boundary

| Component | Where it runs | Secrets allowed? |
|---|---|---|
| `index.html` | **GitHub Pages** (static HTTPS) | **No** — everything shipped here is public |
| `ForgeMaterials1155`, `AetherRelic721` | Local Anvil (dev) or Sepolia / Base Sepolia | Deployed with a local `.env` burner key; contract code itself is public |
| `indexer/metadata-service.mjs` | Render / Railway / Fly.io, or local Node | **Yes** — `GEMINI_API_KEY`, `RPC_URL` as host environment variables |

`.env` is gitignored, `.env.example` is committed, and the Pages workflow **fails the build** if anything resembling an API key or private key reaches the published `index.html`.

---

## Repository layout

```
aetherforge/
├── index.html                        # self-contained WebGL/GLSL 3D forge client
├── foundry.toml                      # Solc 0.8.24, remappings, optimizer
├── package.json                      # optional local Node tooling
├── .env.example                      # template; real .env is gitignored
├── contracts/
│   ├── ForgeMaterials1155.sol        # ERC-1155 reagents (IDs 1, 2, 3)
│   └── AetherRelic721.sol            # ERC-721 dynamic relic (Tiers 1–5)
├── script/Deploy.s.sol               # DeployAetherForge + starter seeding
├── test/AetherForge.t.sol            # 12 Foundry unit & progression tests
├── indexer/metadata-service.mjs      # dynamic ERC-721 JSON + Gemini AI layer
├── tests/smoke.spec.mjs              # Playwright console/network/screenshot check
├── lib/                              # forge-std, openzeppelin-contracts (submodules)
└── .github/workflows/
    ├── deploy-pages.yml              # GitHub Actions → GitHub Pages
    └── contracts.yml                 # forge build --deny-warnings + test + gas
```

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `Warning (3420)` + `No tests found` | Placeholder `.sol` files are still 0 B | Paste the code in, save, then `forge clean && forge build && forge test -vv` |
| TOML duplicate-key parse error | Both `profile = { … }` and `[profile.default]` exist | Keep only the `[profile.default]` table |
| `Source not found` on `@openzeppelin/...` | Submodule missing or remapping mismatch | `ls lib/`, re-run `forge install OpenZeppelin/openzeppelin-contracts`, check `forge remappings` |
| Blank canvas + "WebGL unavailable" | Hardware acceleration disabled | Chrome → `chrome://settings/system` → enable graphics acceleration, reload |
| Client loads but no relic | Opened via `file://` | Serve over HTTP: `npx serve .` |
| ESM or `fetch` errors in the indexer | Shell defaulted to an old Node | Switch to Node 20+ (`nvm use 22`) and re-check `node -v` |

---

## License

MIT © Daniel Yun
