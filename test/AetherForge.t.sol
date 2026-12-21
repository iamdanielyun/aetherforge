// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {ForgeMaterials1155} from "../contracts/ForgeMaterials1155.sol";
import {AetherRelic721} from "../contracts/AetherRelic721.sol";

/// @title AetherForgeTest
/// @notice Unit and progression coverage for the AetherForge crafting economy.
contract AetherForgeTest is Test {
    ForgeMaterials1155 internal materials;
    AetherRelic721 internal relics;

    address internal owner = address(0xA1);
    address internal player = address(0xB0B);
    address internal attacker = address(0xBAD);

    uint64 internal constant SEED = 0xC0FFEE1234;

    function setUp() public {
        vm.startPrank(owner);
        materials = new ForgeMaterials1155(owner, "https://aetherforge.test/materials/{id}.json");
        relics = new AetherRelic721(owner, address(materials));
        materials.setBurnAuthority(address(relics), true);

        materials.mint(player, materials.OBSIDIAN_SHARD(), 512);
        materials.mint(player, materials.AETHER_CORE(), 192);
        materials.mint(player, materials.ASTRAL_CATALYST(), 64);
        vm.stopPrank();
    }

    function _mintTo(address to, uint8 tier) internal returns (uint256 tokenId) {
        vm.prank(owner);
        tokenId = relics.mintRelic(to, SEED, tier);
    }

    // =====================================================================
    // 1. Upgrade burns the right reagents and deterministically mutates power
    // =====================================================================

    function testUpgradeBurnsMaterialsAndMutatesPower() public {
        uint256 tokenId = _mintTo(player, relics.TIER_COMMON());

        uint256 powerBefore = relics.powerOf(tokenId);
        (uint64 seedBefore,,,,) = relics.relicOf(tokenId);

        {
            (uint256 costShards, uint256 costCores, uint256 costCatalysts) =
                relics.upgradeCost(relics.TIER_COMMON());
            assertEq(costShards, 4, "T1->T2 shard cost");
            assertEq(costCores, 0, "T1->T2 core cost");
            assertEq(costCatalysts, 0, "T1->T2 catalyst cost");
        }

        (uint256 shardsBefore, uint256 coresBefore, uint256 catalystsBefore) =
            materials.inventoryOf(player);

        vm.prank(player);
        (uint8 newTier, uint256 newPower) = relics.upgradeRelic(tokenId);

        {
            (uint256 shardsAfter, uint256 coresAfter, uint256 catalystsAfter) =
                materials.inventoryOf(player);
            assertEq(shardsAfter, shardsBefore - 4, "4 Obsidian Shards burned");
            assertEq(coresAfter, coresBefore, "Aether Cores untouched at T1->T2");
            assertEq(catalystsAfter, catalystsBefore, "Astral Catalysts untouched at T1->T2");
        }

        {
            (uint64 seedAfter, uint8 tierAfter, uint8 forgeCount,,) = relics.relicOf(tokenId);
            assertEq(tierAfter, relics.TIER_UNCOMMON(), "stored tier advanced");
            assertEq(forgeCount, 1, "forge count incremented");
            assertTrue(seedAfter != seedBefore, "seed mutated");
        }

        assertEq(newTier, relics.TIER_UNCOMMON(), "advanced one tier");
        assertTrue(newPower != powerBefore, "power mutated");
        // Power is a pure function of (seed, tier, sockets): recomputing yields the same value.
        assertEq(relics.powerOf(tokenId), newPower, "power is deterministic");
    }

    // =====================================================================
    // 2. Unauthorized accounts cannot burn another player's reagents
    // =====================================================================

    function testRevertsUnauthorizedBurn() public {
        uint256 id = materials.OBSIDIAN_SHARD();
        uint256 balanceBefore = materials.balanceOf(player, id);

        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(ForgeMaterials1155.UnauthorizedBurn.selector, attacker, player)
        );
        materials.burnFrom(player, id, 1);

        // An ERC-1155 operator approval must NOT imply permission to destroy inventory.
        vm.prank(player);
        materials.setApprovalForAll(attacker, true);

        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(ForgeMaterials1155.UnauthorizedBurn.selector, attacker, player)
        );
        materials.burnFrom(player, id, 1);

        assertEq(materials.balanceOf(player, id), balanceBefore, "balance untouched");

        // The holder may always burn their own reagents.
        vm.prank(player);
        materials.burnFrom(player, id, 1);
        assertEq(materials.balanceOf(player, id), balanceBefore - 1, "self-burn allowed");
    }

    // =====================================================================
    // 3. Non-owners cannot upgrade someone else's relic
    // =====================================================================

    function testRevertsNonOwnerUpgrade() public {
        uint256 tokenId = _mintTo(player, relics.TIER_COMMON());

        uint256 shardId = materials.OBSIDIAN_SHARD();
        vm.prank(owner);
        materials.mint(attacker, shardId, 100);

        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(AetherRelic721.NotRelicOwner.selector, tokenId, attacker)
        );
        relics.upgradeRelic(tokenId);

        // Even the contract owner cannot mutate a player's relic.
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(AetherRelic721.NotRelicOwner.selector, tokenId, owner)
        );
        relics.upgradeRelic(tokenId);

        // Sockets are owner-gated too.
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(AetherRelic721.NotRelicOwner.selector, tokenId, attacker)
        );
        relics.setSocket(tokenId, 0, 1);

        (, uint8 tier,,,) = relics.relicOf(tokenId);
        assertEq(tier, relics.TIER_COMMON(), "relic unchanged");
    }

    // =====================================================================
    // 4. Full Common -> Mythic progression with bounds checks
    // =====================================================================

    function testFullProgressionToMythic() public {
        uint256 tokenId = _mintTo(player, relics.TIER_COMMON());

        uint256 totalShards;
        uint256 totalCores;
        uint256 totalCatalysts;
        uint256 lastPower = relics.powerOf(tokenId);

        for (uint8 tier = relics.TIER_COMMON(); tier < relics.MAX_TIER(); ++tier) {
            (uint256 s, uint256 c, uint256 k) = relics.upgradeCost(tier);
            totalShards += s;
            totalCores += c;
            totalCatalysts += k;

            vm.prank(player);
            (uint8 newTier, uint256 newPower) = relics.upgradeRelic(tokenId);

            assertEq(newTier, tier + 1, "tier advances exactly one step");
            assertEq(relics.unlockedSockets(newTier), newTier >= 4 ? 4 : newTier, "socket unlock curve");
            assertTrue(newPower != lastPower, "power mutates on every upgrade");
            lastPower = newPower;
        }

        (, uint8 finalTier, uint8 forgeCount,,) = relics.relicOf(tokenId);
        assertEq(finalTier, relics.TIER_MYTHIC(), "reached Mythic");
        assertEq(forgeCount, 4, "four successful forges");
        assertEq(totalShards, 60, "total shard spend 4+8+16+32");
        assertEq(totalCores, 19, "total core spend 0+2+5+12");
        assertEq(totalCatalysts, 5, "total catalyst spend 0+0+1+4");

        assertEq(materials.balanceOf(player, materials.OBSIDIAN_SHARD()), 512 - totalShards);
        assertEq(materials.balanceOf(player, materials.AETHER_CORE()), 192 - totalCores);
        assertEq(materials.balanceOf(player, materials.ASTRAL_CATALYST()), 64 - totalCatalysts);

        // Mythic is the ceiling: a further upgrade reverts cleanly.
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(AetherRelic721.MaxTierReached.selector, tokenId));
        relics.upgradeRelic(tokenId);
    }

    // =====================================================================
    // Edge cases: bounds, sockets, zero-address and metadata integrity
    // =====================================================================

    function testRevertsUpgradeCostPastMythic() public {
        uint8 mythic = relics.TIER_MYTHIC();
        bytes memory expected = abi.encodeWithSelector(AetherRelic721.InvalidTier.selector, mythic);

        vm.expectRevert(expected);
        relics.upgradeCost(mythic);

        vm.expectRevert(
            abi.encodeWithSelector(AetherRelic721.InvalidTier.selector, uint8(mythic + 1))
        );
        relics.unlockedSockets(mythic + 1);
    }

    function testRevertsInvalidSocketAndGem() public {
        uint256 tokenId = _mintTo(player, relics.TIER_MYTHIC());

        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(AetherRelic721.InvalidSocket.selector, uint8(4)));
        relics.setSocket(tokenId, 4, 1);

        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(AetherRelic721.InvalidGem.selector, uint8(6)));
        relics.setSocket(tokenId, 0, 6);
    }

    function testRevertsSocketLockedBelowTier() public {
        uint256 tokenId = _mintTo(player, relics.TIER_COMMON());

        // Tier 1 unlocks a single socket.
        bytes memory expected =
            abi.encodeWithSelector(AetherRelic721.SocketLocked.selector, uint8(1), relics.TIER_COMMON());
        vm.prank(player);
        vm.expectRevert(expected);
        relics.setSocket(tokenId, 1, 1);

        vm.prank(player);
        relics.setSocket(tokenId, 0, 5);
        (,,, uint8[4] memory sockets, uint256 power) = relics.relicOf(tokenId);
        assertEq(sockets[0], 5, "astral gem seated");
        assertEq(power, relics.powerOf(tokenId), "power view agrees");
    }

    function testSocketBonusIsAdditiveAndDeterministic() public {
        uint256 tokenId = _mintTo(player, relics.TIER_EPIC());
        uint256 basePower = relics.powerOf(tokenId);

        vm.prank(player);
        relics.setSocket(tokenId, 0, 1); // Ember +40
        assertEq(relics.powerOf(tokenId), basePower + 40, "ember bonus");

        vm.prank(player);
        relics.setSocket(tokenId, 1, 5); // Astral +140
        assertEq(relics.powerOf(tokenId), basePower + 180, "ember + astral bonus");

        vm.prank(player);
        relics.setSocket(tokenId, 0, 0); // unseat Ember
        assertEq(relics.powerOf(tokenId), basePower + 140, "bonus removed on unseat");
    }

    function testRevertsZeroAddressWiring() public {
        // Ownable guards the owner slot on both contracts.
        vm.expectRevert(abi.encodeWithSignature("OwnableInvalidOwner(address)", address(0)));
        new ForgeMaterials1155(address(0), "");

        vm.expectRevert(abi.encodeWithSignature("OwnableInvalidOwner(address)", address(0)));
        new AetherRelic721(address(0), address(materials));

        // The relic contract refuses to bind to a zero materials address.
        vm.expectRevert(AetherRelic721.ZeroAddress.selector);
        new AetherRelic721(owner, address(0));

        // Burn authority can never be granted to the zero address.
        vm.prank(owner);
        vm.expectRevert(ForgeMaterials1155.ZeroAddress.selector);
        materials.setBurnAuthority(address(0), true);

        vm.prank(owner);
        vm.expectRevert(AetherRelic721.ZeroAddress.selector);
        relics.mintRelic(address(0), SEED, 1);
    }

    function testRevertsUpgradeWithoutBurnAuthority() public {
        address relicsAddr = address(relics);
        vm.prank(owner);
        materials.setBurnAuthority(relicsAddr, false);

        uint256 tokenId = _mintTo(player, relics.TIER_COMMON());

        vm.prank(player);
        vm.expectRevert(
            abi.encodeWithSelector(
                ForgeMaterials1155.UnauthorizedBurn.selector, address(relics), player
            )
        );
        relics.upgradeRelic(tokenId);
    }

    function testTokenURIRendersValidAttributesOffline() public {
        uint256 tokenId = _mintTo(player, relics.TIER_MYTHIC());
        vm.prank(player);
        relics.setSocket(tokenId, 3, 5);

        string memory uri = relics.tokenURI(tokenId);
        assertEq(_slice(uri, 0, 29), "data:application/json;base64,", "base64 json data URI");

        string memory json = string(_decodeBase64(_substringFrom(uri, 29)));
        assertTrue(_contains(json, '"trait_type":"Tier","value":"Mythic"'), "tier attribute");
        assertTrue(_contains(json, '"trait_type":"Power"'), "power attribute");
        assertTrue(_contains(json, '"trait_type":"Seed"'), "seed attribute");
        assertTrue(_contains(json, '"trait_type":"Socket 4","value":"Astral"'), "socket attribute");
        assertTrue(_contains(json, "data:image/svg+xml;base64,"), "embedded on-chain svg");
    }

    function testStarterPouchAndRelicAreOneShot() public {
        address visitor = makeAddr("visitor");

        vm.prank(visitor);
        materials.claimStarterPouch();
        (uint256 s, uint256 c, uint256 k) = materials.inventoryOf(visitor);
        assertEq(s, materials.POUCH_SHARDS());
        assertEq(c, materials.POUCH_CORES());
        assertEq(k, materials.POUCH_CATALYSTS());

        vm.prank(visitor);
        vm.expectRevert(
            abi.encodeWithSelector(ForgeMaterials1155.PouchAlreadyClaimed.selector, visitor)
        );
        materials.claimStarterPouch();

        vm.prank(visitor);
        uint256 tokenId = relics.claimStarterRelic();
        assertEq(relics.ownerOf(tokenId), visitor);

        vm.prank(visitor);
        vm.expectRevert(
            abi.encodeWithSelector(AetherRelic721.StarterRelicAlreadyClaimed.selector, visitor)
        );
        relics.claimStarterRelic();
    }

    // ---------------------------------------------------------------------
    // Minimal string / base64 helpers (test-only)
    // ---------------------------------------------------------------------

    function _slice(string memory s, uint256 start, uint256 len)
        private
        pure
        returns (string memory)
    {
        bytes memory b = bytes(s);
        bytes memory out = new bytes(len);
        for (uint256 i = 0; i < len; ++i) {
            out[i] = b[start + i];
        }
        return string(out);
    }

    function _substringFrom(string memory s, uint256 start) private pure returns (string memory) {
        bytes memory b = bytes(s);
        return _slice(s, start, b.length - start);
    }

    function _contains(string memory haystack, string memory needle) private pure returns (bool) {
        bytes memory h = bytes(haystack);
        bytes memory n = bytes(needle);
        if (n.length == 0 || n.length > h.length) return false;
        for (uint256 i = 0; i <= h.length - n.length; ++i) {
            bool ok = true;
            for (uint256 j = 0; j < n.length; ++j) {
                if (h[i + j] != n[j]) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }

    function _decodeBase64(string memory data) private pure returns (bytes memory) {
        bytes memory input = bytes(data);
        if (input.length == 0) return "";

        uint256 padding;
        if (input[input.length - 1] == "=") padding++;
        if (input.length > 1 && input[input.length - 2] == "=") padding++;

        // forge-lint: disable-next-line(divide-before-multiply)
        bytes memory output = new bytes((input.length / 4) * 3 - padding);
        uint256 o;
        for (uint256 i = 0; i < input.length; i += 4) {
            uint256 chunk = (_b64Index(input[i]) << 18) | (_b64Index(input[i + 1]) << 12)
                | (_b64Index(input[i + 2]) << 6) | _b64Index(input[i + 3]);
            // Each masked byte is < 256 by construction, so the uint8 casts cannot truncate.
            // forge-lint: disable-next-line(unsafe-typecast)
            if (o < output.length) output[o++] = bytes1(uint8((chunk >> 16) & 0xFF));
            // forge-lint: disable-next-line(unsafe-typecast)
            if (o < output.length) output[o++] = bytes1(uint8((chunk >> 8) & 0xFF));
            // forge-lint: disable-next-line(unsafe-typecast)
            if (o < output.length) output[o++] = bytes1(uint8(chunk & 0xFF));
        }
        return output;
    }

    function _b64Index(bytes1 c) private pure returns (uint256) {
        uint8 v = uint8(c);
        if (v >= 65 && v <= 90) return v - 65; // A-Z
        if (v >= 97 && v <= 122) return v - 97 + 26; // a-z
        if (v >= 48 && v <= 57) return v - 48 + 52; // 0-9
        if (v == 43) return 62; // +
        if (v == 47) return 63; // /
        return 0; // '=' padding
    }
}
