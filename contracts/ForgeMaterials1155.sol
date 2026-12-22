// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title ForgeMaterials1155
/// @author Daniel Yun
/// @notice ERC-1155 crafting reagents consumed by the AetherForge relic economy.
/// @dev Three fungible material IDs back every relic upgrade. Burning is gated behind an
///      explicit authority list so that only the relic contract (or an operator the owner
///      has deliberately whitelisted) may destroy a player's reagents. Holders may always
///      burn their own balance.
contract ForgeMaterials1155 is ERC1155, Ownable {
    // ---------------------------------------------------------------------
    // Material IDs
    // ---------------------------------------------------------------------

    /// @notice Base forging material consumed during every relic upgrade.
    uint256 public constant OBSIDIAN_SHARD = 1;
    /// @notice Mid-tier energy reagent used to push relics into higher tiers.
    uint256 public constant AETHER_CORE = 2;
    /// @notice Rare catalyst reserved for top-tier / Mythic progression.
    uint256 public constant ASTRAL_CATALYST = 3;

    /// @notice Highest valid material ID. IDs are contiguous from 1.
    uint256 public constant MAX_MATERIAL_ID = 3;

    // ---------------------------------------------------------------------
    // Starter pouch (zero-friction demo onboarding)
    // ---------------------------------------------------------------------

    uint256 public constant POUCH_SHARDS = 64;
    uint256 public constant POUCH_CORES = 24;
    uint256 public constant POUCH_CATALYSTS = 8;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    // ERC-20/721-style lowercase accessors are the ecosystem convention for 1155 too.
    // forge-lint: disable-next-line(screaming-snake-case-const)
    string public constant name = "AetherForge Materials";
    // forge-lint: disable-next-line(screaming-snake-case-const)
    string public constant symbol = "AFM";

    /// @notice Addresses permitted to burn reagents out of an arbitrary holder's balance.
    mapping(address account => bool authorized) public burnAuthority;

    /// @notice Tracks one-time starter pouch claims so demo wallets cannot farm reagents.
    mapping(address account => bool claimed) public pouchClaimed;

    // ---------------------------------------------------------------------
    // Events & errors
    // ---------------------------------------------------------------------

    event BurnAuthorityUpdated(address indexed account, bool authorized);
    event StarterPouchClaimed(address indexed account);

    error UnauthorizedBurn(address caller, address from);
    error InvalidMaterial(uint256 id);
    error ZeroAddress();
    error PouchAlreadyClaimed(address account);
    error LengthMismatch();

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    /// @param initialOwner Address that receives contract ownership (forge operator).
    /// @param uri_ ERC-1155 metadata URI template, e.g. `https://host/materials/{id}.json`.
    /// @dev A zero `initialOwner` is rejected by `Ownable` with `OwnableInvalidOwner`, so no
    ///      redundant check is added here.
    constructor(address initialOwner, string memory uri_) ERC1155(uri_) Ownable(initialOwner) {}

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    /// @notice Grant or revoke the ability to burn reagents from any holder.
    /// @dev Intended for the `AetherRelic721` contract, which consumes materials on upgrade.
    function setBurnAuthority(address account, bool authorized) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        burnAuthority[account] = authorized;
        emit BurnAuthorityUpdated(account, authorized);
    }

    /// @notice Update the ERC-1155 metadata URI template.
    function setURI(string calldata newUri) external onlyOwner {
        _setURI(newUri);
    }

    // ---------------------------------------------------------------------
    // Minting
    // ---------------------------------------------------------------------

    function mint(address to, uint256 id, uint256 amount) external onlyOwner {
        _requireValidMaterial(id);
        _mint(to, id, amount, "");
    }

    function mintBatch(address to, uint256[] calldata ids, uint256[] calldata amounts)
        external
        onlyOwner
    {
        if (ids.length != amounts.length) revert LengthMismatch();
        for (uint256 i = 0; i < ids.length; ++i) {
            _requireValidMaterial(ids[i]);
        }
        _mintBatch(to, ids, amounts, "");
    }

    /// @notice One-time starter pouch so a visitor can forge immediately without a faucet loop.
    function claimStarterPouch() external {
        if (pouchClaimed[msg.sender]) revert PouchAlreadyClaimed(msg.sender);
        pouchClaimed[msg.sender] = true;

        uint256[] memory ids = new uint256[](3);
        uint256[] memory amounts = new uint256[](3);
        ids[0] = OBSIDIAN_SHARD;
        ids[1] = AETHER_CORE;
        ids[2] = ASTRAL_CATALYST;
        amounts[0] = POUCH_SHARDS;
        amounts[1] = POUCH_CORES;
        amounts[2] = POUCH_CATALYSTS;

        // Emit before `_mintBatch`, which calls `onERC1155BatchReceived` on contract
        // recipients; a reentrant receiver must not be able to reorder this log.
        emit StarterPouchClaimed(msg.sender);
        _mintBatch(msg.sender, ids, amounts, "");
    }

    // ---------------------------------------------------------------------
    // Burning
    // ---------------------------------------------------------------------

    /// @notice Burn reagents from `from`.
    /// @dev Permitted only when the caller is `from` itself or an authorized burner.
    ///      Deliberately does NOT honour ERC-1155 operator approvals: a marketplace
    ///      approval should never imply permission to destroy a player's inventory.
    function burnFrom(address from, uint256 id, uint256 amount) public {
        _requireBurnAuthority(from);
        _requireValidMaterial(id);
        _burn(from, id, amount);
    }

    function burnBatchFrom(address from, uint256[] memory ids, uint256[] memory amounts) public {
        _requireBurnAuthority(from);
        if (ids.length != amounts.length) revert LengthMismatch();
        for (uint256 i = 0; i < ids.length; ++i) {
            _requireValidMaterial(ids[i]);
        }
        _burnBatch(from, ids, amounts);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function materialName(uint256 id) public pure returns (string memory) {
        if (id == OBSIDIAN_SHARD) return "Obsidian Shard";
        if (id == AETHER_CORE) return "Aether Core";
        if (id == ASTRAL_CATALYST) return "Astral Catalyst";
        revert InvalidMaterial(id);
    }

    /// @notice Convenience view returning a holder's full reagent inventory in one call.
    function inventoryOf(address account)
        external
        view
        returns (uint256 shards, uint256 cores, uint256 catalysts)
    {
        return (
            balanceOf(account, OBSIDIAN_SHARD),
            balanceOf(account, AETHER_CORE),
            balanceOf(account, ASTRAL_CATALYST)
        );
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _requireBurnAuthority(address from) private view {
        if (msg.sender != from && !burnAuthority[msg.sender]) {
            revert UnauthorizedBurn(msg.sender, from);
        }
    }

    function _requireValidMaterial(uint256 id) private pure {
        // Batch callers validate every id before any state changes, so rejecting the
        // first invalid entry is the intended behaviour; array length is caller-chosen
        // and bounded by the block gas limit.
        // forge-lint: disable-next-line(require-revert-in-loop)
        if (id == 0 || id > MAX_MATERIAL_ID) revert InvalidMaterial(id);
    }
}
