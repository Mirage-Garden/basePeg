// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Any on-chain art renderer for a bpeg collection must implement this.
interface IBpegRenderer {
    /// @param id    Token ID
    /// @param seed  Unique seed generated at mint time
    /// @return      data:application/json;base64,... URI
    function tokenURI(uint256 id, uint256 seed) external view returns (string memory);
}
