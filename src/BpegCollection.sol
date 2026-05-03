// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IBpegRenderer} from "./IBpegRenderer.sol";

interface IERC721Receiver {
    function onERC721Received(address, address, uint256, bytes calldata) external returns (bytes4);
}

interface IERC20Gate {
    function balanceOf(address) external view returns (uint256);
}

/// @title BpegCollection
/// @notice ERC-721 collection gated by a minimum ERC-20 balance at mint time.
///         Art is fully on-chain via a pluggable renderer.
///         Implements EIP-2981 so external marketplaces can honor creator royalties.
///         Deployed by BpegFactory; do not deploy directly.
contract BpegCollection {
    string public name;
    string public symbol;
    uint256 public totalSupply;

    mapping(uint256 => address) private _owners;
    mapping(address => uint256) private _balances;
    mapping(uint256 => address) private _tokenApprovals;
    mapping(address => mapping(address => bool)) private _operatorApprovals;

    address public immutable factory;
    address public immutable token;
    address public immutable renderer;
    address public immutable creator;
    uint256 public immutable maxSupply;
    uint256 public immutable tokenThreshold;
    uint16 public immutable royaltyBps;
    bool public immutable requireGateOnMint;

    mapping(uint256 => uint256) public seeds;

    enum BirthType { HeldToken }

    mapping(uint256 => address) public originalMinter;
    mapping(uint256 => uint256) public mintedAtBlock;
    mapping(uint256 => BirthType) public birthType;
    mapping(uint256 => uint256) public gateBalanceAtMint;

    struct BirthRecord {
        address originalMinter;
        uint256 mintedAtBlock;
        BirthType birthType;
        uint256 gateBalance;
    }

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);
    event Minted(uint256 indexed tokenId, address indexed to, uint256 seed, BirthType birthType, uint256 gateBalance);

    error NotFactory();
    error MaxSupplyReached();
    error NotOwnerOrApproved();
    error ZeroAddress();
    error NonexistentToken();
    error TransferFromIncorrectOwner();
    error TransferToNonERC721Receiver();
    error RoyaltyTooHigh();
    error InsufficientTokenBalance();
    error InvalidBirthType();

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    constructor(
        address _factory,
        address _token,
        address _renderer,
        address _creator,
        uint256 _maxSupply,
        uint256 _tokenThreshold,
        uint16 _royaltyBps,
        bool _requireGateOnMint,
        string memory _name,
        string memory _symbol
    ) {
        if (_royaltyBps > 1000) revert RoyaltyTooHigh();
        factory = _factory;
        token = _token;
        renderer = _renderer;
        creator = _creator;
        maxSupply = _maxSupply;
        tokenThreshold = _tokenThreshold;
        royaltyBps = _royaltyBps;
        requireGateOnMint = _requireGateOnMint;
        name = _name;
        symbol = _symbol;
    }

    function mint(address to, BirthType birth, uint256 gateBalance) external onlyFactory returns (uint256 tokenId) {
        if (birth != BirthType.HeldToken) revert InvalidBirthType();
        if (totalSupply >= maxSupply) revert MaxSupplyReached();
        if (to == address(0)) revert ZeroAddress();
        if (requireGateOnMint && IERC20Gate(token).balanceOf(to) < tokenThreshold) {
            revert InsufficientTokenBalance();
        }

        tokenId = ++totalSupply;

        seeds[tokenId] = uint256(keccak256(abi.encodePacked(
            block.prevrandao,
            block.timestamp,
            gasleft(),
            to,
            tokenId,
            address(this)
        )));

        originalMinter[tokenId] = to;
        mintedAtBlock[tokenId] = block.number;
        birthType[tokenId] = birth;
        gateBalanceAtMint[tokenId] = gateBalance;

        _owners[tokenId] = to;
        _balances[to] += 1;

        emit Transfer(address(0), to, tokenId);
        emit Minted(tokenId, to, seeds[tokenId], birth, gateBalance);
    }

    function birthRecord(uint256 tokenId) external view returns (BirthRecord memory) {
        if (_owners[tokenId] == address(0)) revert NonexistentToken();
        return BirthRecord(
            originalMinter[tokenId],
            mintedAtBlock[tokenId],
            birthType[tokenId],
            gateBalanceAtMint[tokenId]
        );
    }

    function royaltyInfo(uint256, uint256 salePrice)
        external view returns (address receiver, uint256 royaltyAmount)
    {
        receiver = creator;
        royaltyAmount = salePrice * royaltyBps / 10_000;
    }

    function tokenURI(uint256 tokenId) external view returns (string memory) {
        if (_owners[tokenId] == address(0)) revert NonexistentToken();
        return IBpegRenderer(renderer).tokenURI(tokenId, seeds[tokenId]);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == 0x80ac58cd
            || interfaceId == 0x5b5e139f
            || interfaceId == 0x2a55205a
            || interfaceId == 0x01ffc9a7;
    }

    function ownerOf(uint256 tokenId) public view returns (address) {
        address owner = _owners[tokenId];
        if (owner == address(0)) revert NonexistentToken();
        return owner;
    }

    function balanceOf(address owner) external view returns (uint256) {
        if (owner == address(0)) revert ZeroAddress();
        return _balances[owner];
    }

    function approve(address to, uint256 tokenId) external {
        address owner = ownerOf(tokenId);
        if (msg.sender != owner && !_operatorApprovals[owner][msg.sender]) revert NotOwnerOrApproved();
        _tokenApprovals[tokenId] = to;
        emit Approval(owner, to, tokenId);
    }

    function getApproved(uint256 tokenId) external view returns (address) {
        if (_owners[tokenId] == address(0)) revert NonexistentToken();
        return _tokenApprovals[tokenId];
    }

    function setApprovalForAll(address operator, bool approved) external {
        _operatorApprovals[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    function isApprovedForAll(address owner, address operator) external view returns (bool) {
        return _operatorApprovals[owner][operator];
    }

    function transferFrom(address from, address to, uint256 tokenId) public {
        if (to == address(0)) revert ZeroAddress();
        address owner = ownerOf(tokenId);
        if (from != owner) revert TransferFromIncorrectOwner();
        if (msg.sender != owner &&
            msg.sender != _tokenApprovals[tokenId] &&
            !_operatorApprovals[owner][msg.sender]) {
            revert NotOwnerOrApproved();
        }

        _balances[from] -= 1;
        _balances[to] += 1;
        _owners[tokenId] = to;
        delete _tokenApprovals[tokenId];

        emit Transfer(from, to, tokenId);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        transferFrom(from, to, tokenId);
        _checkOnERC721Received(from, to, tokenId, "");
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes calldata data) external {
        transferFrom(from, to, tokenId);
        _checkOnERC721Received(from, to, tokenId, data);
    }

    function _checkOnERC721Received(address from, address to, uint256 tokenId, bytes memory data) internal {
        if (to.code.length == 0) return;
        try IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data) returns (bytes4 retval) {
            if (retval != IERC721Receiver.onERC721Received.selector) revert TransferToNonERC721Receiver();
        } catch {
            revert TransferToNonERC721Receiver();
        }
    }
}