// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BpegCollection} from "./BpegCollection.sol";

interface IERC20Gate {
    function balanceOf(address) external view returns (uint256);
}

/// @title BpegFactory
/// @notice Deploy and manage basePeg collections.
///         Minting requires holding the collection gate token and paying the protocol fee.
contract BpegFactory {
    address public owner;
    address public pendingOwner;
    address public treasury;

    uint256 public mintFee;
    uint256 public unlockFee;
    uint256 public discountFee;
    uint256 public superDiscountFee;

    address public clkcat;
    address public clkcatNft;
    uint256 public clkcatThreshold;

    address public router;

    mapping(address => mapping(address => address)) public collectionOf;
    address[] public collections;

    mapping(address => mapping(address => bool)) public isMinter;
    mapping(address => bool) public isUnlocked;
    mapping(address => address[]) public minterList;

    event CollectionDeployed(
        address indexed collection,
        address indexed token,
        address indexed creator,
        uint256 maxSupply,
        address renderer,
        bool requireGateOnMint
    );
    event Minted(address indexed collection, address indexed to, uint256 tokenId);
    event MinterSet(address indexed collection, address indexed minter, bool enabled);
    event Unlocked(address indexed collection, address indexed payer);
    event FeesUpdated(uint256 mintFee, uint256 discountFee, uint256 superDiscountFee, uint256 unlockFee);
    event DiscountConfigUpdated(address clkcat, address clkcatNft, uint256 clkcatThreshold);
    event RouterSet(address router);
    event RouterAuthorized(address indexed collection, address indexed router);

    error AlreadyExists();
    error AlreadyUnlocked();
    error NotOwner();
    error NotPendingOwner();
    error NotMinter();
    error NotBpeg();
    error ZeroAddress();
    error ZeroSupply();
    error InvalidRenderer();
    error InsufficientFee();
    error InsufficientTokenBalance();
    error InvalidBirthType();
    error UnexpectedETH();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address _treasury,
        uint256 _mintFee,
        uint256 _discountFee,
        uint256 _superDiscountFee,
        uint256 _unlockFee,
        address _clkcat,
        address _clkcatNft,
        uint256 _clkcatThreshold
    ) {
        owner = msg.sender;
        treasury = _treasury;
        mintFee = _mintFee;
        discountFee = _discountFee;
        superDiscountFee = _superDiscountFee;
        unlockFee = _unlockFee;
        clkcat = _clkcat;
        clkcatNft = _clkcatNft;
        clkcatThreshold = _clkcatThreshold;
    }

    function feeFor(address minter) public view returns (uint256) {
        bool hasToken;
        if (clkcat != address(0) && clkcat.code.length > 0) {
            (bool ok, bytes memory data) = clkcat.staticcall(
                abi.encodeWithSignature("balanceOf(address)", minter)
            );
            if (ok && data.length >= 32) {
                hasToken = abi.decode(data, (uint256)) >= clkcatThreshold;
            }
        }

        bool hasNft;
        if (clkcatNft != address(0) && clkcatNft.code.length > 0) {
            (bool ok, bytes memory data) = clkcatNft.staticcall(
                abi.encodeWithSignature("balanceOf(address)", minter)
            );
            if (ok && data.length >= 32) {
                hasNft = abi.decode(data, (uint256)) > 0;
            }
        }

        if (hasToken && hasNft) return superDiscountFee;
        if (hasToken || hasNft) return discountFee;
        return mintFee;
    }

    function deploy(
        address token,
        address renderer,
        uint256 maxSupply,
        uint256 tokenThreshold,
        uint16 royaltyBps,
        bool requireGateOnMint,
        bool mintGenesis,
        string calldata name,
        string calldata symbol
    ) external payable returns (address collection) {
        if (token == address(0)) revert ZeroAddress();
        if (renderer == address(0)) revert InvalidRenderer();
        if (maxSupply == 0) revert ZeroSupply();
        if (collectionOf[token][msg.sender] != address(0)) revert AlreadyExists();
        if (!mintGenesis && msg.value > 0) revert UnexpectedETH();

        collection = address(new BpegCollection(
            address(this),
            token,
            renderer,
            msg.sender,
            maxSupply,
            tokenThreshold,
            royaltyBps,
            requireGateOnMint,
            name,
            symbol
        ));

        collectionOf[token][msg.sender] = collection;
        collections.push(collection);
        if (router != address(0)) {
            _setMinter(collection, router, true);
        }

        emit CollectionDeployed(collection, token, msg.sender, maxSupply, renderer, requireGateOnMint);

        if (mintGenesis) {
            uint256 fee = feeFor(msg.sender);
            if (msg.value < fee) revert InsufficientFee();

            uint256 balance = IERC20Gate(token).balanceOf(msg.sender);
            if (tokenThreshold > 0 && balance < tokenThreshold) revert InsufficientTokenBalance();

            uint256 tokenId = BpegCollection(collection).mint(
                msg.sender,
                BpegCollection.BirthType.HeldToken,
                balance
            );

            if (fee > 0) _send(treasury, fee);

            uint256 excess = msg.value - fee;
            if (excess > 0) _send(msg.sender, excess);

            emit Minted(collection, msg.sender, tokenId);
        }
    }

    function mint(
        address collection,
        address to,
        BpegCollection.BirthType birth
    ) external payable returns (uint256 tokenId) {
        if (!isMinter[collection][msg.sender]) revert NotMinter();
        if (birth != BpegCollection.BirthType.HeldToken) revert InvalidBirthType();

        uint256 fee = feeFor(to);
        if (msg.value < fee) revert InsufficientFee();

        BpegCollection c = BpegCollection(collection);
        uint256 gateBalance = IERC20Gate(c.token()).balanceOf(to);
        uint256 threshold = c.tokenThreshold();
        if (threshold > 0 && gateBalance < threshold) revert InsufficientTokenBalance();

        tokenId = c.mint(to, BpegCollection.BirthType.HeldToken, gateBalance);

        if (fee > 0) _send(treasury, fee);

        uint256 excess = msg.value - fee;
        if (excess > 0) _send(msg.sender, excess);

        emit Minted(collection, to, tokenId);
    }

    function unlock(address collection) external payable {
        _requireBpeg(collection);

        if (isUnlocked[collection]) revert AlreadyUnlocked();
        if (msg.value < unlockFee) revert InsufficientFee();

        isUnlocked[collection] = true;

        if (unlockFee > 0) _send(treasury, unlockFee);

        uint256 excess = msg.value - unlockFee;
        if (excess > 0) _send(msg.sender, excess);

        emit Unlocked(collection, msg.sender);
    }

    function setMinter(address collection, address minter, bool enabled) external {
        BpegCollection c = BpegCollection(collection);
        _requireBpeg(collection);
        if (msg.sender != c.creator() && msg.sender != owner) revert NotOwner();
        _setMinter(collection, minter, enabled);
    }

    function _setMinter(address collection, address minter, bool enabled) internal {
        if (minter == address(0)) revert ZeroAddress();

        isMinter[collection][minter] = enabled;

        address[] storage list = minterList[collection];
        if (enabled) {
            bool found = false;
            for (uint256 i = 0; i < list.length; i++) {
                if (list[i] == minter) {
                    found = true;
                    break;
                }
            }
            if (!found) list.push(minter);
        } else {
            for (uint256 i = 0; i < list.length; i++) {
                if (list[i] == minter) {
                    list[i] = list[list.length - 1];
                    list.pop();
                    break;
                }
            }
        }

        emit MinterSet(collection, minter, enabled);
    }

    function totalCollections() external view returns (uint256) {
        return collections.length;
    }

    function minterCount(address collection) external view returns (uint256) {
        return minterList[collection].length;
    }

    function setFees(
        uint256 _mintFee,
        uint256 _discountFee,
        uint256 _superDiscountFee,
        uint256 _unlockFee
    ) external onlyOwner {
        mintFee = _mintFee;
        discountFee = _discountFee;
        superDiscountFee = _superDiscountFee;
        unlockFee = _unlockFee;
        emit FeesUpdated(_mintFee, _discountFee, _superDiscountFee, _unlockFee);
    }

    function setRouter(address _router) external onlyOwner {
        router = _router;
        emit RouterSet(_router);
    }

    function authorizeRouter(address collection) external {
        address currentRouter = router;
        if (currentRouter == address(0)) revert ZeroAddress();

        BpegCollection c = BpegCollection(collection);
        _requireBpeg(collection);
        if (msg.sender != c.creator() && msg.sender != owner) revert NotOwner();

        _setMinter(collection, currentRouter, true);
        emit RouterAuthorized(collection, currentRouter);
    }

    function authorizeRouterRange(uint256 start, uint256 count) external onlyOwner returns (uint256 end) {
        address currentRouter = router;
        if (currentRouter == address(0)) revert ZeroAddress();

        uint256 length = collections.length;
        end = start + count;
        if (end > length) end = length;

        for (uint256 i = start; i < end; i++) {
            address collection = collections[i];
            _setMinter(collection, currentRouter, true);
            emit RouterAuthorized(collection, currentRouter);
        }
    }

    function setDiscountConfig(
        address _clkcat,
        address _clkcatNft,
        uint256 _clkcatThreshold
    ) external onlyOwner {
        clkcat = _clkcat;
        clkcatNft = _clkcatNft;
        clkcatThreshold = _clkcatThreshold;
        emit DiscountConfigUpdated(_clkcat, _clkcatNft, _clkcatThreshold);
    }

    function setTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert ZeroAddress();
        treasury = _treasury;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function _requireBpeg(address collection) internal view {
        BpegCollection c = BpegCollection(collection);
        if (collectionOf[c.token()][c.creator()] != collection) revert NotBpeg();
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}