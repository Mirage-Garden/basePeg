// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BpegFactory}    from "./BpegFactory.sol";
import {BpegCollection} from "./BpegCollection.sol";

interface IERC721 {
    function transferFrom(address, address, uint256) external;
    function ownerOf(uint256) external view returns (address);
    function getApproved(uint256) external view returns (address);
    function isApprovedForAll(address, address) external view returns (bool);
}

interface IERC2981 {
    function royaltyInfo(uint256 tokenId, uint256 salePrice)
        external view returns (address receiver, uint256 royaltyAmount);
}

/// @title  BpegMarketplace
/// @notice Native marketplace for bpeg collections.
///
///         Fee structure per sale:
///           Protocol cut (goes to treasury):
///             Free collection:     5%
///             Pro unlocked:        3%
///           Creator royalty (goes to collection creator via EIP-2981):
///             Whatever the creator set at deploy time (0–10%)
///           Seller receives the remainder.
///
///         Mirage Garden takes zero royalties — the creator keeps their royalty.
contract BpegMarketplace {

    BpegFactory public immutable factory;
    address public treasury;
    address public owner;
    address public pendingOwner;

    // ── reentrancy guard ───────────────────────────────────────────────────────
    uint256 private _locked = 1;
    modifier nonReentrant() {
        require(_locked == 1, "reentrant");
        _locked = 2;
        _;
        _locked = 1;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    uint256 public freeProtocolBps = 200; // 2% for non-unlocked collections
    uint256 public proProtocolBps  =  85; // 0.85% for unlocked collections
    // Creator royalty is read from EIP-2981 on each collection — not hardcoded here.

    uint256 private _nextListingId;
    uint256 private _nextOfferId;

    struct Listing {
        address collection;
        uint256 tokenId;
        address seller;
        uint256 price;
        bool    active;
    }

    struct Offer {
        address collection;
        uint256 tokenId;
        address buyer;
        uint256 price;
        uint256 expiry;
        bool    active;
    }

    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Offer)   public offers;

    // ── events ─────────────────────────────────────────────────────────────────
    event Listed(uint256 indexed listingId, address indexed collection, uint256 indexed tokenId, address seller, uint256 price);
    event Delisted(uint256 indexed listingId);
    event Sold(uint256 indexed listingId, address indexed buyer, uint256 price);
    event OfferMade(uint256 indexed offerId, address indexed collection, uint256 indexed tokenId, address buyer, uint256 price, uint256 expiry);
    event OfferCancelled(uint256 indexed offerId);
    event OfferAccepted(uint256 indexed offerId, address indexed seller);
    event ProtocolBpsUpdated(uint256 freeBps, uint256 proBps);

    // ── errors ─────────────────────────────────────────────────────────────────
    error NotSeller();
    error NotActive();
    error WrongPrice();
    error NotOwnerOrApproved();
    error NotBuyer();
    error OfferExpired();
    error NotBpeg();
    error TransferFailed();
    error ZeroOffer();
    error ZeroPrice();
    error NotPendingOwner();
    error BpsTooHigh();

    constructor(address _factory, address _treasury) {
        factory  = BpegFactory(_factory);
        treasury = _treasury;
        owner    = msg.sender;
    }

    // ── listings ───────────────────────────────────────────────────────────────

    function list(address collection, uint256 tokenId, uint256 price) external returns (uint256 listingId) {
        if (price == 0) revert ZeroPrice();
        _requireBpeg(collection);
        _requireApproved(collection, tokenId, msg.sender);

        listingId = _nextListingId++;
        listings[listingId] = Listing({
            collection: collection,
            tokenId:    tokenId,
            seller:     msg.sender,
            price:      price,
            active:     true
        });

        emit Listed(listingId, collection, tokenId, msg.sender, price);
    }

    function delist(uint256 listingId) external {
        Listing storage l = listings[listingId];
        if (!l.active)              revert NotActive();
        if (l.seller != msg.sender) revert NotSeller();
        l.active = false;
        emit Delisted(listingId);
    }

    function buy(uint256 listingId) external payable nonReentrant {
        Listing storage l = listings[listingId];
        if (!l.active)            revert NotActive();
        if (msg.value != l.price) revert WrongPrice();

        l.active = false;
        _settle(l.collection, l.tokenId, l.seller, msg.sender, msg.value);
        emit Sold(listingId, msg.sender, msg.value);
    }

    // ── offers ─────────────────────────────────────────────────────────────────

    function makeOffer(address collection, uint256 tokenId, uint256 expiry)
        external payable nonReentrant returns (uint256 offerId)
    {
        if (msg.value == 0)             revert ZeroOffer();
        if (expiry <= block.timestamp)  revert OfferExpired();
        _requireBpeg(collection);

        offerId = _nextOfferId++;
        offers[offerId] = Offer({
            collection: collection,
            tokenId:    tokenId,
            buyer:      msg.sender,
            price:      msg.value,
            expiry:     expiry,
            active:     true
        });

        emit OfferMade(offerId, collection, tokenId, msg.sender, msg.value, expiry);
    }

    function cancelOffer(uint256 offerId) external nonReentrant {
        Offer storage o = offers[offerId];
        if (!o.active)             revert NotActive();
        if (o.buyer != msg.sender) revert NotBuyer();
        o.active = false;
        _send(msg.sender, o.price);
        emit OfferCancelled(offerId);
    }

    function acceptOffer(uint256 offerId) external nonReentrant {
        Offer storage o = offers[offerId];
        if (!o.active)                  revert NotActive();
        if (block.timestamp > o.expiry) revert OfferExpired();

        _requireApproved(o.collection, o.tokenId, msg.sender);

        o.active = false;
        _settle(o.collection, o.tokenId, msg.sender, o.buyer, o.price);
        emit OfferAccepted(offerId, msg.sender);
    }

    // ── view ───────────────────────────────────────────────────────────────────

    /// @notice Returns the fee breakdown for a given collection sale at `price`.
    ///         Royalty amount reflects whatever the creator set via EIP-2981.
    function getFees(address collection, uint256 tokenId, uint256 price) external view returns (
        uint256 protocolCut,
        uint256 royaltyCut,
        uint256 sellerCut
    ) {
        uint256 pBps = factory.isUnlocked(collection) ? proProtocolBps : freeProtocolBps;
        protocolCut  = price * pBps / 10_000;
        (, royaltyCut) = _royaltyInfo(collection, tokenId, price);
        sellerCut    = price - protocolCut - royaltyCut;
    }

    // ── internal ───────────────────────────────────────────────────────────────

    function _settle(
        address collection,
        uint256 tokenId,
        address seller,
        address buyer,
        uint256 price
    ) internal {
        IERC721(collection).transferFrom(seller, buyer, tokenId);

        uint256 pBps        = factory.isUnlocked(collection) ? proProtocolBps : freeProtocolBps;
        uint256 protocolCut = price * pBps / 10_000;

        (address royaltyRecipient, uint256 royaltyCut) = _royaltyInfo(collection, tokenId, price);

        uint256 sellerCut = price - protocolCut - royaltyCut;

        if (protocolCut > 0) _send(treasury, protocolCut);

        // Royalty payment: skip-on-fail so a hostile creator can't brick all sales.
        // The amount is added to seller's payout instead — still better than the tx reverting.
        if (royaltyCut > 0) {
            (bool royaltyOk,) = payable(royaltyRecipient).call{value: royaltyCut, gas: 30_000}("");
            if (!royaltyOk) sellerCut += royaltyCut;
        }

        _send(seller, sellerCut);
    }

    /// @dev Reads EIP-2981 from the collection. Caps at 20% to protect sellers.
    ///      Falls back to zero if the collection doesn't implement EIP-2981.
    function _royaltyInfo(address collection, uint256 tokenId, uint256 price)
        internal view returns (address recipient, uint256 amount)
    {
        try IERC2981(collection).royaltyInfo(tokenId, price) returns (address r, uint256 a) {
            uint256 cap = price * 2000 / 10_000; // 20% hard cap
            return (r, a > cap ? cap : a);
        } catch {
            return (address(0), 0);
        }
    }

    function _requireBpeg(address collection) internal view {
        address token   = BpegCollection(collection).token();
        address creator = BpegCollection(collection).creator();
        if (factory.collectionOf(token, creator) != collection) revert NotBpeg();
    }

    function _requireApproved(address collection, uint256 tokenId, address caller) internal view {
        address tokenOwner = IERC721(collection).ownerOf(tokenId);
        if (caller != tokenOwner &&
            IERC721(collection).getApproved(tokenId) != caller &&
            !IERC721(collection).isApprovedForAll(tokenOwner, caller))
            revert NotOwnerOrApproved();
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    // ── admin ──────────────────────────────────────────────────────────────────

    function setTreasury(address _treasury) external onlyOwner {
        require(_treasury != address(0), "zero address");
        treasury = _treasury;
    }

    /// @notice Update protocol cuts. Capped at 10% each to protect sellers.
    function setProtocolBps(uint256 _freeBps, uint256 _proBps) external onlyOwner {
        if (_freeBps > 1000 || _proBps > 1000) revert BpsTooHigh();
        freeProtocolBps = _freeBps;
        proProtocolBps  = _proBps;
        emit ProtocolBpsUpdated(_freeBps, _proBps);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero address");
        pendingOwner = newOwner;
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        owner        = msg.sender;
        pendingOwner = address(0);
    }
}
