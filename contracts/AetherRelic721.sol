// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";

import {ForgeMaterials1155} from "./ForgeMaterials1155.sol";

/// @title AetherRelic721
/// @author Daniel Yun
/// @notice Dynamic ERC-721 equipment relics whose tier, sockets, stats and artwork mutate
///         on-chain as the holder burns ERC-1155 reagents in the forge.
/// @dev Every visual and numeric property is derived deterministically from `(seed, tier,
///      sockets)` so the WebGL client, the off-chain indexer and `tokenURI()` always agree
///      without any shared off-chain state.
contract AetherRelic721 is ERC721, Ownable {
    using Strings for uint256;

    // ---------------------------------------------------------------------
    // Progression constants
    // ---------------------------------------------------------------------

    uint8 public constant TIER_COMMON = 1;
    uint8 public constant TIER_UNCOMMON = 2;
    uint8 public constant TIER_RARE = 3;
    uint8 public constant TIER_EPIC = 4;
    uint8 public constant TIER_MYTHIC = 5;
    uint8 public constant MAX_TIER = 5;

    /// @notice Number of socket slots carved into every relic.
    uint8 public constant SOCKET_COUNT = 4;
    /// @notice Highest valid gem index (0 = empty).
    uint8 public constant MAX_GEM = 5;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    struct Relic {
        uint64 seed; // procedural seed driving geometry, PBR texture synthesis and stats
        uint8 tier; // 1..5, Common -> Mythic
        uint8 forgeCount; // number of successful upgrades (== tier - 1 for a minted T1)
        uint8[SOCKET_COUNT] sockets; // gem index per slot, 0 = empty
    }

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    ForgeMaterials1155 public immutable materials;

    uint256 private _nextTokenId = 1;
    mapping(uint256 tokenId => Relic relic) private _relics;
    mapping(address account => bool claimed) public starterRelicClaimed;

    /// @notice Optional external viewer base URL surfaced in metadata (e.g. the Pages demo).
    string public externalBaseURI;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event RelicMinted(uint256 indexed tokenId, address indexed to, uint64 seed, uint8 tier);
    event RelicUpgraded(
        uint256 indexed tokenId, uint8 fromTier, uint8 toTier, uint64 newSeed, uint256 newPower
    );
    event SocketUpdated(uint256 indexed tokenId, uint8 indexed slot, uint8 gem, uint256 newPower);
    event ExternalBaseURIUpdated(string uri);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error NotRelicOwner(uint256 tokenId, address caller);
    error MaxTierReached(uint256 tokenId);
    error InvalidTier(uint8 tier);
    error InvalidSocket(uint8 slot);
    error InvalidGem(uint8 gem);
    error SocketLocked(uint8 slot, uint8 tier);
    error UnknownRelic(uint256 tokenId);
    error StarterRelicAlreadyClaimed(address account);

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    constructor(address initialOwner, address materialsAddress)
        ERC721("AetherForge Relic", "RELIC")
        Ownable(initialOwner)
    {
        // A zero `initialOwner` is already rejected by `Ownable` with `OwnableInvalidOwner`.
        if (materialsAddress == address(0)) revert ZeroAddress();
        materials = ForgeMaterials1155(materialsAddress);
    }

    // ---------------------------------------------------------------------
    // Minting
    // ---------------------------------------------------------------------

    /// @notice Mint a new dynamic relic with an initial procedural seed and tier.
    function mintRelic(address to, uint64 seed, uint8 tier) external onlyOwner returns (uint256) {
        if (to == address(0)) revert ZeroAddress();
        if (tier == 0 || tier > MAX_TIER) revert InvalidTier(tier);
        return _forge(to, seed, tier);
    }

    /// @notice One-time Tier-1 relic so a visitor can drive the forge without an operator.
    /// @dev The seed is derived only from the claimer and the token counter — deliberately
    ///      *not* from `block.prevrandao` or any other block value. A block value here would
    ///      look random without being unpredictable, and nothing of value rides on this roll:
    ///      the claim is one-per-address, so there is no grinding advantage to deny.
    function claimStarterRelic() external returns (uint256) {
        if (starterRelicClaimed[msg.sender]) revert StarterRelicAlreadyClaimed(msg.sender);
        starterRelicClaimed[msg.sender] = true;
        uint64 seed = uint64(uint256(keccak256(abi.encodePacked(msg.sender, _nextTokenId))));
        return _forge(msg.sender, seed, TIER_COMMON);
    }

    // ---------------------------------------------------------------------
    // Mutation
    // ---------------------------------------------------------------------

    /// @notice Set a socket's gem, changing the relic's calculated power and artwork.
    function setSocket(uint256 tokenId, uint8 slot, uint8 gem) external {
        _requireRelicOwner(tokenId);
        if (slot >= SOCKET_COUNT) revert InvalidSocket(slot);
        if (gem > MAX_GEM) revert InvalidGem(gem);

        Relic storage relic = _relics[tokenId];
        if (slot >= unlockedSockets(relic.tier)) revert SocketLocked(slot, relic.tier);

        relic.sockets[slot] = gem;
        emit SocketUpdated(tokenId, slot, gem, powerOf(tokenId));
    }

    /// @notice Burn the required reagents and advance a relic one tier, mutating its stats.
    /// @dev Materials are burned through `ForgeMaterials1155.burnFrom`, which requires this
    ///      contract to hold burn authority. The seed is re-derived so power, artwork and
    ///      procedural textures all visibly change on every upgrade.
    function upgradeRelic(uint256 tokenId) external returns (uint8 newTier, uint256 newPower) {
        // --- checks ---
        _requireRelicOwner(tokenId);

        Relic storage relic = _relics[tokenId];
        uint8 fromTier = relic.tier;
        if (fromTier >= MAX_TIER) revert MaxTierReached(tokenId);

        (uint256 shards, uint256 cores, uint256 catalysts) = upgradeCost(fromTier);

        // --- effects ---
        newTier = fromTier + 1;
        uint64 newSeed =
            uint64(uint256(keccak256(abi.encodePacked(relic.seed, tokenId, newTier, "AETHERFORGE"))));

        relic.tier = newTier;
        relic.seed = newSeed;
        unchecked {
            relic.forgeCount += 1;
        }

        newPower = powerOf(tokenId);
        emit RelicUpgraded(tokenId, fromTier, newTier, newSeed, newPower);

        // --- interactions ---
        // Burns run last (checks-effects-interactions). ERC-1155 burns can reach the
        // holder, so emitting first keeps the log order honest; an insufficient balance
        // still reverts the whole upgrade, including the state written above.
        if (shards > 0) materials.burnFrom(msg.sender, materials.OBSIDIAN_SHARD(), shards);
        if (cores > 0) materials.burnFrom(msg.sender, materials.AETHER_CORE(), cores);
        if (catalysts > 0) materials.burnFrom(msg.sender, materials.ASTRAL_CATALYST(), catalysts);
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setExternalBaseURI(string calldata uri) external onlyOwner {
        externalBaseURI = uri;
        emit ExternalBaseURIUpdated(uri);
    }

    // ---------------------------------------------------------------------
    // Deterministic stat math
    // ---------------------------------------------------------------------

    /// @notice Reagent cost to advance from `fromTier` to `fromTier + 1`.
    function upgradeCost(uint8 fromTier)
        public
        pure
        returns (uint256 shards, uint256 cores, uint256 catalysts)
    {
        if (fromTier == TIER_COMMON) return (4, 0, 0);
        if (fromTier == TIER_UNCOMMON) return (8, 2, 0);
        if (fromTier == TIER_RARE) return (16, 5, 1);
        if (fromTier == TIER_EPIC) return (32, 12, 4);
        revert InvalidTier(fromTier);
    }

    /// @notice Sockets unlocked at a given tier: T1->1, T2->2, T3->3, T4/T5->4.
    function unlockedSockets(uint8 tier) public pure returns (uint8) {
        if (tier == 0 || tier > MAX_TIER) revert InvalidTier(tier);
        return tier >= SOCKET_COUNT ? SOCKET_COUNT : tier;
    }

    function tierScalar(uint8 tier) public pure returns (uint256) {
        if (tier == TIER_COMMON) return 100;
        if (tier == TIER_UNCOMMON) return 165;
        if (tier == TIER_RARE) return 275;
        if (tier == TIER_EPIC) return 450;
        if (tier == TIER_MYTHIC) return 760;
        revert InvalidTier(tier);
    }

    function gemBonus(uint8 gem) public pure returns (uint256) {
        if (gem == 0) return 0;
        if (gem == 1) return 40; // Ember
        if (gem == 2) return 55; // Tide
        if (gem == 3) return 70; // Gale
        if (gem == 4) return 95; // Umbra
        if (gem == 5) return 140; // Astral
        // Callers loop over SOCKET_COUNT (4) fixed slots, and `setSocket` already rejects
        // gem > MAX_GEM, so this revert is unreachable from stored state and cannot be
        // used to grief a long loop.
        // forge-lint: disable-next-line(require-revert-in-loop)
        revert InvalidGem(gem);
    }

    function gemName(uint8 gem) public pure returns (string memory) {
        if (gem == 0) return "Empty";
        if (gem == 1) return "Ember";
        if (gem == 2) return "Tide";
        if (gem == 3) return "Gale";
        if (gem == 4) return "Umbra";
        if (gem == 5) return "Astral";
        // forge-lint: disable-next-line(require-revert-in-loop)
        revert InvalidGem(gem);
    }

    function tierName(uint8 tier) public pure returns (string memory) {
        if (tier == TIER_COMMON) return "Common";
        if (tier == TIER_UNCOMMON) return "Uncommon";
        if (tier == TIER_RARE) return "Rare";
        if (tier == TIER_EPIC) return "Epic";
        if (tier == TIER_MYTHIC) return "Mythic";
        revert InvalidTier(tier);
    }

    /// @notice Deterministic power: hash(seed, tier) -> base roll, scaled by tier, plus sockets.
    function powerOf(uint256 tokenId) public view returns (uint256) {
        Relic memory relic = _requireRelic(tokenId);
        uint256 entropy = uint256(keccak256(abi.encodePacked(relic.seed, relic.tier)));
        uint256 base = 100 + (entropy % 400); // 100..499
        uint256 scaled = (base * tierScalar(relic.tier)) / 100;

        uint256 socketBonus = 0;
        for (uint8 i = 0; i < SOCKET_COUNT; ++i) {
            socketBonus += gemBonus(relic.sockets[i]);
        }
        return scaled + socketBonus;
    }

    /// @notice Full on-chain relic record, used by the 3D client and the indexer.
    function relicOf(uint256 tokenId)
        public
        view
        returns (uint64 seed, uint8 tier, uint8 forgeCount, uint8[SOCKET_COUNT] memory sockets, uint256 power)
    {
        Relic memory relic = _requireRelic(tokenId);
        return (relic.seed, relic.tier, relic.forgeCount, relic.sockets, powerOf(tokenId));
    }

    function totalMinted() external view returns (uint256) {
        return _nextTokenId - 1;
    }

    // ---------------------------------------------------------------------
    // Metadata
    // ---------------------------------------------------------------------

    /// @notice Fully on-chain ERC-721 metadata: Base64 JSON wrapping a Base64 SVG.
    /// @dev Renders valid attributes (Tier, Power, Seed, Socket x4) even when the optional
    ///      off-chain Node indexer is offline.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        Relic memory relic = _requireRelic(tokenId);
        uint256 power = powerOf(tokenId);

        string memory json = string.concat(
            '{"name":"AetherForge Relic #',
            tokenId.toString(),
            '","description":"A dynamic on-chain relic forged in AetherForge. Tier, sockets, stats and artwork mutate as ERC-1155 reagents are burned.","image":"data:image/svg+xml;base64,',
            Base64.encode(bytes(_renderSvg(tokenId, relic, power))),
            '"',
            _externalUrlFragment(tokenId),
            ',"attributes":',
            _attributes(relic, power),
            "}"
        );

        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    function _attributes(Relic memory relic, uint256 power) private pure returns (string memory) {
        string memory sockets;
        for (uint8 i = 0; i < SOCKET_COUNT; ++i) {
            sockets = string.concat(
                sockets,
                ',{"trait_type":"Socket ',
                uint256(i + 1).toString(),
                '","value":"',
                gemName(relic.sockets[i]),
                '"}'
            );
        }

        return string.concat(
            '[{"trait_type":"Tier","value":"',
            tierName(relic.tier),
            '"},{"trait_type":"Tier Index","display_type":"number","value":',
            uint256(relic.tier).toString(),
            '},{"trait_type":"Power","display_type":"number","value":',
            power.toString(),
            '},{"trait_type":"Seed","value":"',
            uint256(relic.seed).toString(),
            '"},{"trait_type":"Forge Count","display_type":"number","value":',
            uint256(relic.forgeCount).toString(),
            "}",
            sockets,
            "]"
        );
    }

    function _externalUrlFragment(uint256 tokenId) private view returns (string memory) {
        if (bytes(externalBaseURI).length == 0) return "";
        return string.concat(',"external_url":"', externalBaseURI, tokenId.toString(), '"');
    }

    function _tierColor(uint8 tier) private pure returns (string memory) {
        if (tier == TIER_COMMON) return "9aa7b4";
        if (tier == TIER_UNCOMMON) return "4fd18b";
        if (tier == TIER_RARE) return "4aa8ff";
        if (tier == TIER_EPIC) return "b06bff";
        return "ffb347";
    }

    /// @dev Compact procedural SVG mirroring the WebGL client's tier palette.
    ///      Split into small helpers so the renderer compiles without `via-ir`.
    function _renderSvg(uint256 tokenId, Relic memory relic, uint256 power)
        private
        pure
        returns (string memory)
    {
        string memory color = _tierColor(relic.tier);
        return string.concat(
            _svgHeader(color, uint256(relic.tier) * 2 + 2),
            _svgBlade(color),
            _svgGems(relic.sockets, color),
            _svgLabels(tokenId, relic, power, color),
            "</svg>"
        );
    }

    function _svgHeader(string memory color, uint256 glow) private pure returns (string memory) {
        return string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" width="500" height="500" viewBox="0 0 500 500">',
            '<defs><radialGradient id="g" cx="50%" cy="38%" r="62%">',
            '<stop offset="0%" stop-color="#',
            color,
            '" stop-opacity="0.42"/><stop offset="100%" stop-color="#05070c" stop-opacity="1"/>',
            "</radialGradient>",
            '<filter id="b"><feGaussianBlur stdDeviation="',
            glow.toString(),
            '"/></filter></defs>',
            '<rect width="500" height="500" fill="#05070c"/>',
            '<rect width="500" height="500" fill="url(#g)"/>'
        );
    }

    function _svgBlade(string memory color) private pure returns (string memory) {
        return string.concat(
            '<g filter="url(#b)" opacity="0.75"><path d="M250 90 L318 200 L250 372 L182 200 Z" fill="#',
            color,
            '"/></g>',
            '<path d="M250 90 L318 200 L250 372 L182 200 Z" fill="none" stroke="#',
            color,
            '" stroke-width="3"/>',
            '<path d="M250 120 L296 202 L250 330 L204 202 Z" fill="#',
            color,
            '" fill-opacity="0.18"/>'
        );
    }

    function _svgGems(uint8[SOCKET_COUNT] memory sockets, string memory color)
        private
        pure
        returns (string memory gems)
    {
        for (uint8 i = 0; i < SOCKET_COUNT; ++i) {
            gems = string.concat(
                gems,
                '<circle cx="',
                uint256(110 + uint256(i) * 60).toString(),
                '" cy="430" r="14" fill="#',
                sockets[i] == 0 ? "1b2430" : color,
                '" stroke="#',
                color,
                '" stroke-width="2" opacity="0.95"/>'
            );
        }
    }

    function _svgLabels(uint256 tokenId, Relic memory relic, uint256 power, string memory color)
        private
        pure
        returns (string memory)
    {
        return string.concat(
            '<text x="36" y="56" fill="#',
            color,
            '" font-family="monospace" font-size="22">AETHERFORGE #',
            tokenId.toString(),
            "</text>",
            '<text x="36" y="84" fill="#8aa0b8" font-family="monospace" font-size="16">',
            tierName(relic.tier),
            "  |  PWR ",
            power.toString(),
            "</text>",
            '<text x="36" y="474" fill="#48586b" font-family="monospace" font-size="13">SEED ',
            uint256(relic.seed).toString(),
            "</text>"
        );
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _forge(address to, uint64 seed, uint8 tier) private returns (uint256 tokenId) {
        tokenId = _nextTokenId++;
        Relic storage relic = _relics[tokenId];
        relic.seed = seed;
        relic.tier = tier;
        // Emit before `_safeMint`: the mint calls `onERC721Received` on contract
        // recipients, and a reentrant receiver must not be able to reorder this log.
        emit RelicMinted(tokenId, to, seed, tier);
        _safeMint(to, tokenId);
    }

    function _requireRelicOwner(uint256 tokenId) private view {
        if (_ownerOf(tokenId) != msg.sender) revert NotRelicOwner(tokenId, msg.sender);
    }

    function _requireRelic(uint256 tokenId) private view returns (Relic memory) {
        if (_ownerOf(tokenId) == address(0)) revert UnknownRelic(tokenId);
        return _relics[tokenId];
    }
}
