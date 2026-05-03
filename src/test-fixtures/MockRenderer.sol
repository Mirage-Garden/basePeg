// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IBpegRenderer} from "../IBpegRenderer.sol";

contract MockRenderer is IBpegRenderer {
    function tokenURI(uint256 id, uint256 seed) external pure returns (string memory) {
        return string(abi.encodePacked(
            "data:application/json;base64,",
            "id=", _toString(id),
            ",seed=", _toString(seed)
        ));
    }

    function _toString(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 digits;
        uint256 tmp = v;
        while (tmp != 0) { digits++; tmp /= 10; }
        bytes memory buf = new bytes(digits);
        while (v != 0) { buf[--digits] = bytes1(uint8(48 + v % 10)); v /= 10; }
        return string(buf);
    }
}
