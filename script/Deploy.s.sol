// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {ForgeMaterials1155} from "../contracts/ForgeMaterials1155.sol";
import {AetherRelic721} from "../contracts/AetherRelic721.sol";

/// @title DeployAetherForge
/// @notice Deploys the forge economy, wires burn permissions, and seeds starter pouches
///         plus demo relics so a reviewer sees a populated forge on first load.
/// @dev Local:   forge script script/Deploy.s.sol:DeployAetherForge \
///                 --rpc-url http://127.0.0.1:8545 --private-key <anvil-key> --broadcast
///      Testnet: forge script script/Deploy.s.sol:DeployAetherForge \
///                 --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast --verify
contract DeployAetherForge is Script {
    string constant MATERIALS_URI = "https://aetherforge.local/materials/{id}.json";

    ForgeMaterials1155 public materials;
    AetherRelic721 public relics;

    function run() external returns (ForgeMaterials1155, AetherRelic721) {
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        address deployer = pk == 0 ? msg.sender : vm.addr(pk);

        if (pk == 0) {
            vm.startBroadcast();
        } else {
            vm.startBroadcast(pk);
        }

        materials = new ForgeMaterials1155(deployer, MATERIALS_URI);
        relics = new AetherRelic721(deployer, address(materials));

        // The relic contract must be allowed to consume reagents on upgrade.
        materials.setBurnAuthority(address(relics), true);

        // Seed the deployer with a working inventory for demos and gas benchmarking.
        materials.mint(deployer, materials.OBSIDIAN_SHARD(), 512);
        materials.mint(deployer, materials.AETHER_CORE(), 192);
        materials.mint(deployer, materials.ASTRAL_CATALYST(), 64);

        // Seed one relic per tier so the gallery is never empty on a fresh chain.
        for (uint8 tier = 1; tier <= relics.MAX_TIER(); ++tier) {
            relics.mintRelic(deployer, uint64(uint256(keccak256(abi.encodePacked("aetherforge", tier)))), tier);
        }

        vm.stopBroadcast();

        console2.log("ForgeMaterials1155:", address(materials));
        console2.log("AetherRelic721:    ", address(relics));
        console2.log("Deployer:          ", deployer);
        console2.log("Relics minted:     ", relics.totalMinted());

        return (materials, relics);
    }
}
