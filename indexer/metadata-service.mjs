#!/usr/bin/env node
/**
 * AetherForge — dynamic ERC-721 metadata indexer & AI lore layer
 * ---------------------------------------------------------------------------
 * A zero-dependency Node ES module (node:http only) that serves ERC-721
 * `tokenURI`-shaped JSON for AetherRelic721, optionally enriched with Gemini
 * generated artifact descriptions.
 *
 * SECURITY BOUNDARY
 *   GEMINI_API_KEY is a secret and is read from the *server* environment only.
 *   It is never sent to the browser, never written into index.html, and .env is
 *   gitignored. The 3D client only ever learns this service's public URL.
 *
 * RESILIENCE
 *   Every layer degrades instead of failing:
 *     · no RPC_URL        -> metadata is synthesised from query parameters
 *     · no GEMINI_API_KEY -> deterministic template lore (identical every call)
 *     · Gemini rate-limit -> cached entry, else deterministic template
 *   The on-chain Base64 `tokenURI` remains fully valid when this service is
 *   offline, so the service is an enhancement and never a dependency.
 *
 * RUN
 *   set -a && source .env && set +a
 *   node indexer/metadata-service.mjs
 *
 * ROUTES
 *   GET /health
 *   GET /metadata/:tokenId        ERC-721 metadata JSON
 *   GET /lore?tier=&seed=&sockets=0,1,2,3
 *   GET /stats                    cache + upstream counters
 */

import http from 'node:http';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';

/* ------------------------------------------------------------------ config */
const PORT = Number(process.env.PORT || 8787);
const RPC_URL = process.env.RPC_URL || '';
const RELIC_ADDRESS = process.env.RELIC_ADDRESS || '';
const ALLOWED_ORIGIN = process.env.ALLOWED_ORIGIN || '*';
const GEMINI_API_KEY = process.env.GEMINI_API_KEY || '';
const GEMINI_MODEL = process.env.GEMINI_MODEL || 'gemini-2.0-flash';
const EXTERNAL_BASE = process.env.EXTERNAL_BASE || '';

const TIERS = ['', 'Common', 'Uncommon', 'Rare', 'Epic', 'Mythic'];
const TIER_SCALAR = [0n, 100n, 165n, 275n, 450n, 760n];
const GEMS = ['Empty', 'Ember', 'Tide', 'Gale', 'Umbra', 'Astral'];
const GEM_BONUS = [0n, 40n, 55n, 70n, 95n, 140n];
const TIER_HEX = ['', '9aa7b4', '4fd18b', '4aa8ff', 'b06bff', 'ffb347'];

/**
 * Function selectors for AetherRelic721, pinned as constants so this file stays
 * dependency-free. Reproduce with Foundry:
 *   cast sig "relicOf(uint256)"   -> 0xe37443df
 *   cast sig "totalMinted()"      -> 0xa2309ff8
 *   cast sig "ownerOf(uint256)"   -> 0x6352211e
 */
const SELECTOR = {
  relicOf: '0xe37443df',
  totalMinted: '0xa2309ff8',
  ownerOf: '0x6352211e'
};

/* ------------------------------------------------------------------ counters */
const stats = {
  started: new Date().toISOString(),
  requests: 0, cacheHits: 0, cacheMisses: 0,
  geminiCalls: 0, geminiErrors: 0, rpcCalls: 0, rpcErrors: 0
};

/* ------------------------------------------------------------- bounded cache
 * Keyed by tokenId + tier + socket configuration, exactly as the spec requires,
 * so repeated page views never re-spend GEMINI_API_KEY quota.                 */
const CACHE_MAX = 500;
const CACHE_TTL_MS = 1000 * 60 * 60 * 6;
const cache = new Map();

function cacheKey(parts) { return parts.join('|'); }

function cacheGet(key) {
  const hit = cache.get(key);
  if (!hit) { stats.cacheMisses++; return null; }
  if (Date.now() - hit.at > CACHE_TTL_MS) { cache.delete(key); stats.cacheMisses++; return null; }
  cache.delete(key); cache.set(key, hit);          // refresh LRU position
  stats.cacheHits++;
  return hit.value;
}

function cacheSet(key, value) {
  cache.set(key, { at: Date.now(), value });
  while (cache.size > CACHE_MAX) cache.delete(cache.keys().next().value);
}

/* ------------------------------------------------------------- stat mirrors */
const padWord = (hex) => hex.replace(/^0x/, '').padStart(64, '0');

function keccakFreeHash(seed, tier) {
  // The *chain* uses keccak256; off-chain we only need a stable fallback when
  // no RPC is configured, so a sha256-derived roll is used and clearly labelled.
  const h = createHash('sha256').update(`${seed}:${tier}`).digest();
  return BigInt('0x' + h.toString('hex'));
}

function socketBonus(sockets) {
  return sockets.reduce((acc, g) => acc + (GEM_BONUS[g] ?? 0n), 0n);
}

function derivedPower(seed, tier, sockets) {
  const entropy = keccakFreeHash(seed, tier);
  const base = 100n + (entropy % 400n);
  const scaled = (base * TIER_SCALAR[tier]) / 100n;
  return scaled + socketBonus(sockets);
}

/* ----------------------------------------------------------------- JSON-RPC */
async function ethCall(to, data) {
  stats.rpcCalls++;
  const res = await fetch(RPC_URL, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: Date.now(), method: 'eth_call', params: [{ to, data }, 'latest'] })
  });
  if (!res.ok) { stats.rpcErrors++; throw new Error(`RPC HTTP ${res.status}`); }
  const json = await res.json();
  if (json.error) { stats.rpcErrors++; throw new Error(`RPC ${json.error.message}`); }
  return json.result;
}

function decodeWords(hex) {
  const body = hex.replace(/^0x/, '');
  const out = [];
  for (let i = 0; i + 64 <= body.length; i += 64) out.push(BigInt('0x' + body.slice(i, i + 64)));
  return out;
}

/** relicOf(uint256) -> (uint64 seed, uint8 tier, uint8 forgeCount, uint8[4] sockets, uint256 power) */
async function readRelic(tokenId) {
  const data = SELECTOR.relicOf + padWord(BigInt(tokenId).toString(16));
  const words = decodeWords(await ethCall(RELIC_ADDRESS, data));
  if (words.length < 8) throw new Error('unexpected relicOf returndata');
  return {
    seed: words[0].toString(),
    tier: Number(words[1]),
    forgeCount: Number(words[2]),
    sockets: [Number(words[3]), Number(words[4]), Number(words[5]), Number(words[6])],
    power: words[7].toString(),
    source: 'chain'
  };
}

/* --------------------------------------------------------- deterministic lore */
const LORE_A = ['Ashfall', 'Riven', 'Umbral', 'Solstice', 'Gravebloom', 'Tidebound', 'Emberlit', 'Starved'];
const LORE_B = ['Edge', 'Verdict', 'Covenant', 'Requiem', 'Mantle', 'Sigil', 'Lament', 'Aegis'];
const LORE_C = [
  'quenched in the cold water beneath the forge',
  'hammered flat under a collapsing star',
  'folded through four hundred heats',
  'tempered against a cooling aether vein',
  'drawn out of a shard that refused to melt',
  'annealed in the breath of the last smith'
];

function deterministicLore(seed, tier, sockets) {
  const h = createHash('sha256').update(`${seed}:${tier}:LORE`).digest();
  const name = `${LORE_A[h[0] % LORE_A.length]} ${LORE_B[h[1] % LORE_B.length]}`;
  const how = LORE_C[h[2] % LORE_C.length];
  const seated = sockets.filter(Boolean).map(g => GEMS[g]);
  const seatedText = seated.length
    ? ` It carries ${seated.join(', ')} in its sockets, worth ${socketBonus(sockets)} points of resonance.`
    : ' Its sockets are still empty.';
  const article = 'aeiou'.includes(TIERS[tier][0].toLowerCase()) ? 'an' : 'a';
  return { name, lore: `“${name}” — ${article} ${TIERS[tier].toLowerCase()}-grade relic, ${how}.${seatedText}`, source: 'deterministic' };
}

/* --------------------------------------------------------------- Gemini layer
 * Loaded lazily through @google/genai when the package and the key are both
 * present. Any failure silently falls back to the deterministic template.     */
let genaiClient = null;
let genaiUnavailable = false;

async function getGenai() {
  if (genaiUnavailable || !GEMINI_API_KEY) return null;
  if (genaiClient) return genaiClient;
  try {
    const { GoogleGenAI } = await import('@google/genai');
    genaiClient = new GoogleGenAI({ apiKey: GEMINI_API_KEY });
    return genaiClient;
  } catch (err) {
    genaiUnavailable = true;
    console.warn('[indexer] @google/genai unavailable (%s) — deterministic lore only', err.message);
    return null;
  }
}

async function generateLore(seed, tier, sockets) {
  const key = cacheKey(['lore', seed, tier, sockets.join('')]);
  const cached = cacheGet(key);
  if (cached) return { ...cached, source: cached.source + '+cache' };

  const fallback = deterministicLore(seed, tier, sockets);
  const ai = await getGenai();
  if (!ai) { cacheSet(key, fallback); return fallback; }

  const seated = sockets.map((g, i) => `slot ${i + 1}: ${GEMS[g]}`).join(', ');
  const prompt =
    `Write two sentences of in-world lore for a forged fantasy weapon relic. ` +
    `Tier: ${TIERS[tier]} (${tier} of 5). Procedural seed: ${seed}. Sockets: ${seated}. ` +
    `Give it a two-word name in quotes, then describe how it was forged and what the sockets do. ` +
    `Be concrete and restrained. No markdown, no preamble, under 55 words.`;

  try {
    stats.geminiCalls++;
    const result = await ai.models.generateContent({ model: GEMINI_MODEL, contents: prompt });
    const text = (result?.text ?? '').trim();
    if (!text) throw new Error('empty completion');
    const value = { name: (text.match(/“([^”]+)”|"([^"]+)"/) || [])[1] || fallback.name, lore: text, source: 'gemini' };
    cacheSet(key, value);
    return value;
  } catch (err) {
    stats.geminiErrors++;
    console.warn('[indexer] Gemini call failed (%s) — serving deterministic lore', err.message);
    cacheSet(key, fallback);
    return fallback;
  }
}

/* -------------------------------------------------------------- metadata doc */
function svgFor(tokenId, relic) {
  const color = TIER_HEX[relic.tier];
  const gems = relic.sockets.map((g, i) =>
    `<circle cx="${110 + i * 60}" cy="430" r="14" fill="#${g === 0 ? '1b2430' : color}" stroke="#${color}" stroke-width="2"/>`
  ).join('');
  return `<svg xmlns="http://www.w3.org/2000/svg" width="500" height="500" viewBox="0 0 500 500">` +
    `<rect width="500" height="500" fill="#05070c"/>` +
    `<path d="M250 90 L318 200 L250 372 L182 200 Z" fill="none" stroke="#${color}" stroke-width="3"/>` +
    `<path d="M250 120 L296 202 L250 330 L204 202 Z" fill="#${color}" fill-opacity="0.18"/>${gems}` +
    `<text x="36" y="56" fill="#${color}" font-family="monospace" font-size="22">AETHERFORGE #${tokenId}</text>` +
    `<text x="36" y="84" fill="#8aa0b8" font-family="monospace" font-size="16">${TIERS[relic.tier]}  |  PWR ${relic.power}</text>` +
    `</svg>`;
}

async function buildMetadata(tokenId, relic) {
  const { name, lore, source } = await generateLore(relic.seed, relic.tier, relic.sockets);
  const doc = {
    name: `AetherForge Relic #${tokenId} — ${name}`,
    description: lore,
    image: 'data:image/svg+xml;base64,' + Buffer.from(svgFor(tokenId, relic)).toString('base64'),
    attributes: [
      { trait_type: 'Tier', value: TIERS[relic.tier] },
      { trait_type: 'Tier Index', display_type: 'number', value: relic.tier },
      { trait_type: 'Power', display_type: 'number', value: Number(relic.power) },
      { trait_type: 'Seed', value: relic.seed },
      { trait_type: 'Forge Count', display_type: 'number', value: relic.forgeCount },
      ...relic.sockets.map((g, i) => ({ trait_type: `Socket ${i + 1}`, value: GEMS[g] }))
    ],
    aetherforge: { stateSource: relic.source, loreSource: source }
  };
  if (EXTERNAL_BASE) doc.external_url = `${EXTERNAL_BASE.replace(/\/$/, '')}/?token=${tokenId}`;
  return doc;
}

/* ------------------------------------------------------------------- server */
function send(res, status, body, contentType) {
  const payload = typeof body === 'string' ? body : JSON.stringify(body, null, 2);
  res.writeHead(status, {
    'content-type': contentType || 'application/json; charset=utf-8',
    'access-control-allow-origin': ALLOWED_ORIGIN,
    'access-control-allow-methods': 'GET,OPTIONS',
    'access-control-allow-headers': 'content-type,accept',
    'cache-control': status === 200 ? 'public, max-age=60' : 'no-store'
  });
  res.end(payload);
}

function clampTier(value) {
  const t = Number.parseInt(value, 10);
  return Number.isFinite(t) && t >= 1 && t <= 5 ? t : 1;
}

function parseSockets(value) {
  const parts = String(value || '0,0,0,0').split(',');
  const out = [0, 0, 0, 0];
  for (let i = 0; i < 4; i++) {
    const g = Number.parseInt(parts[i], 10);
    out[i] = Number.isFinite(g) && g >= 0 && g <= 5 ? g : 0;
  }
  return out;
}

const server = http.createServer(async (req, res) => {
  stats.requests++;
  if (req.method === 'OPTIONS') return send(res, 204, '');
  if (req.method !== 'GET') return send(res, 405, { error: 'method not allowed' });

  let url;
  try { url = new URL(req.url, `http://${req.headers.host || 'localhost'}`); }
  catch { return send(res, 400, { error: 'bad request' }); }

  try {
    if (url.pathname === '/health') {
      return send(res, 200, {
        ok: true,
        chainConfigured: Boolean(RPC_URL && RELIC_ADDRESS),
        geminiConfigured: Boolean(GEMINI_API_KEY),
        cacheSize: cache.size,
        uptimeSeconds: Math.round(process.uptime())
      });
    }

    if (url.pathname === '/stats') return send(res, 200, { ...stats, cacheSize: cache.size });

    if (url.pathname === '/lore') {
      const tier = clampTier(url.searchParams.get('tier'));
      const sockets = parseSockets(url.searchParams.get('sockets'));
      const seed = String(url.searchParams.get('seed') || '0').replace(/[^0-9]/g, '').slice(0, 24) || '0';
      return send(res, 200, await generateLore(seed, tier, sockets));
    }

    const match = url.pathname.match(/^\/metadata\/(\d+)$/);
    if (match) {
      const tokenId = match[1];
      let relic;
      if (RPC_URL && RELIC_ADDRESS) {
        try {
          relic = await readRelic(tokenId);
        } catch (err) {
          console.warn('[indexer] chain read failed for #%s (%s)', tokenId, err.message);
        }
      }
      if (!relic) {
        // No chain configured or the read failed: synthesise from query params so
        // the endpoint still returns a valid, well-formed ERC-721 document.
        const tier = clampTier(url.searchParams.get('tier'));
        const sockets = parseSockets(url.searchParams.get('sockets'));
        const seed = String(url.searchParams.get('seed') || tokenId);
        relic = { seed, tier, sockets, forgeCount: tier - 1, power: derivedPower(seed, tier, sockets).toString(), source: 'synthetic' };
      }
      return send(res, 200, await buildMetadata(tokenId, relic));
    }

    if (url.pathname === '/') {
      return send(res, 200, {
        service: 'aetherforge-metadata-indexer',
        routes: ['/health', '/stats', '/lore?tier=&seed=&sockets=', '/metadata/:tokenId']
      });
    }

    return send(res, 404, { error: 'not found' });
  } catch (err) {
    console.error('[indexer] unhandled error', err);
    return send(res, 500, { error: 'internal error' });
  }
});

// Only bind a port when run directly, so the module can also be imported by tests.
const runDirectly = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;
if (runDirectly) {
  server.listen(PORT, () => {
    console.log(`[indexer] AetherForge metadata service on http://localhost:${PORT}`);
    console.log(`[indexer] chain  : ${RPC_URL && RELIC_ADDRESS ? RELIC_ADDRESS : 'not configured (synthetic metadata)'}`);
    console.log(`[indexer] gemini : ${GEMINI_API_KEY ? GEMINI_MODEL : 'not configured (deterministic lore)'}`);
    console.log(`[indexer] cors   : ${ALLOWED_ORIGIN}`);
  });

  for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => { console.log(`\n[indexer] ${signal} — shutting down`); server.close(() => process.exit(0)); });
  }
}

export { server, buildMetadata, deterministicLore, derivedPower, parseSockets, clampTier };
