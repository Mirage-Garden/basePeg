// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BpegFactory}    from "./BpegFactory.sol";
import {BpegCollection} from "./BpegCollection.sol";

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

interface IWETH {
    function deposit() external payable;
    function approve(address, uint256) external returns (bool);
}

/// @title  BpegRouter
/// @notice Entry point for minting bpeg tokens.
///         Handles direct mints (already hold the gate token) and
///         swap-then-mint flows (any ERC-20 or ETH → gate token → mint).
///
///         Fee tiers (enforced by BpegFactory.feeFor):
///           Standard                              0.001 ETH
///           Hold CLKCAT ≥ threshold OR CLKCAT NFT 0.0005 ETH
///           Hold CLKCAT ≥ threshold AND CLKCAT NFT 0.0001 ETH
contract BpegRouter {

    BpegFactory public immutable factory;
    address     public immutable weth;
    address     public owner;
    address     public pendingOwner;

    event SwappedAndMinted(
        address indexed collection,
        address indexed buyer,
        uint256 indexed tokenId,
        address tokenIn,
        uint256 amountIn
    );

    error SwapFailed();
    error InsufficientOut();
    error NotRegistered();
    error ZeroAmount();
    error NoSwapBudget();
    error InsufficientFee();
    error BelowThreshold();
    error NotOwner();
    error ZeroAddress();

    constructor(address _factory, address _weth) {
        factory = BpegFactory(_factory);
        weth    = _weth;
        owner   = msg.sender;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ── direct mint (already hold the gate token) ──────────────────────────────

    /// @notice Mint one bpeg. Caller must already hold ≥ tokenThreshold of the
    ///         collection's gate token. Fee = factory.feeFor(msg.sender).
    function mint(address collection) external payable returns (uint256 tokenId) {
        BpegCollection col = BpegCollection(collection);

        address linkedToken = col.token();
        if (factory.collectionOf(linkedToken, col.creator()) != collection) revert NotRegistered();

        uint256 threshold = col.tokenThreshold();
        uint256 balance   = IERC20(linkedToken).balanceOf(msg.sender);
        if (threshold > 0 && balance < threshold) revert BelowThreshold();

        uint256 fee = factory.feeFor(msg.sender);
        if (msg.value < fee) revert InsufficientFee();

        tokenId = factory.mint{value: fee}(collection, msg.sender, BpegCollection.BirthType.HeldToken);

        uint256 excess = msg.value - fee;
        if (excess > 0) {
            (bool ok,) = payable(msg.sender).call{value: excess}("");
            if (!ok) revert SwapFailed();
        }

        emit SwappedAndMinted(collection, msg.sender, tokenId, linkedToken, 0);
    }

    // ── ERC20 in → swap → mint ─────────────────────────────────────────────────

    /// @notice Swap `tokenIn` for the collection's gate token, then mint.
    ///         Swap is executed via pre-encoded calldata — no hard DEX dependency.
    /// @param tokenIn    Token the caller pays with
    /// @param amountIn   Amount of tokenIn to spend
    /// @param swapRouter Any DEX router (Uniswap V3/V4, etc.)
    /// @param swapData   ABI-encoded swap call — build this off-chain
    /// @param collection Target bpeg collection
    /// @param minOut     Minimum gate-token received (slippage guard)
    function swapAndMint(
        address tokenIn,
        uint256 amountIn,
        address swapRouter,
        bytes calldata swapData,
        address collection,
        uint256 minOut
    ) external payable returns (uint256 tokenId) {
        if (amountIn == 0) revert ZeroAmount();

        BpegCollection col = BpegCollection(collection);
        address linkedToken = col.token();
        if (factory.collectionOf(linkedToken, col.creator()) != collection) revert NotRegistered();

        uint256 fee = factory.feeFor(msg.sender);
        if (msg.value < fee) revert InsufficientFee();

        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenIn).approve(swapRouter, amountIn);

        uint256 before = IERC20(linkedToken).balanceOf(address(this));
        (bool ok,) = swapRouter.call(swapData);
        if (!ok) revert SwapFailed();
        IERC20(tokenIn).approve(swapRouter, 0); // reset approval

        uint256 received = IERC20(linkedToken).balanceOf(address(this)) - before;
        if (received < minOut) revert InsufficientOut();

        IERC20(linkedToken).transfer(msg.sender, received);

        // Enforce gate-token threshold now that msg.sender holds the swapped tokens
        uint256 threshold = col.tokenThreshold();
        uint256 balance   = IERC20(linkedToken).balanceOf(msg.sender);
        if (threshold > 0 && balance < threshold) revert BelowThreshold();

        tokenId = factory.mint{value: fee}(collection, msg.sender, BpegCollection.BirthType.HeldToken);

        uint256 leftover = IERC20(tokenIn).balanceOf(address(this));
        if (leftover > 0) IERC20(tokenIn).transfer(msg.sender, leftover);

        uint256 ethLeftover = msg.value - fee;
        if (ethLeftover > 0) {
            (bool refundOk,) = payable(msg.sender).call{value: ethLeftover}("");
            if (!refundOk) revert SwapFailed();
        }

        emit SwappedAndMinted(collection, msg.sender, tokenId, tokenIn, amountIn);
    }

    // ── ETH in → wrap → swap → mint ───────────────────────────────────────────

    /// @notice Same as swapAndMint but the caller pays entirely in ETH.
    ///         The swap portion is wrapped to WETH; the fee is kept as ETH.
    function ethSwapAndMint(
        address swapRouter,
        bytes calldata swapData,
        address collection,
        uint256 minOut
    ) external payable returns (uint256 tokenId) {
        BpegCollection col = BpegCollection(collection);
        address linkedToken = col.token();
        if (factory.collectionOf(linkedToken, col.creator()) != collection) revert NotRegistered();

        uint256 fee = factory.feeFor(msg.sender);
        if (msg.value <= fee) revert NoSwapBudget();

        uint256 swapEth = msg.value - fee;
        IWETH(weth).deposit{value: swapEth}();
        IWETH(weth).approve(swapRouter, swapEth);

        uint256 before = IERC20(linkedToken).balanceOf(address(this));
        (bool ok,) = swapRouter.call(swapData);
        if (!ok) revert SwapFailed();
        IWETH(weth).approve(swapRouter, 0); // reset approval

        uint256 received = IERC20(linkedToken).balanceOf(address(this)) - before;
        if (received < minOut) revert InsufficientOut();

        IERC20(linkedToken).transfer(msg.sender, received);

        // Refund any WETH the DEX did not consume — otherwise it's stuck forever.
        uint256 wethLeftover = IERC20(weth).balanceOf(address(this));
        if (wethLeftover > 0) IERC20(weth).transfer(msg.sender, wethLeftover);

        // Enforce gate-token threshold now that msg.sender holds the swapped tokens
        uint256 threshold = col.tokenThreshold();
        uint256 balance   = IERC20(linkedToken).balanceOf(msg.sender);
        if (threshold > 0 && balance < threshold) revert BelowThreshold();

        tokenId = factory.mint{value: fee}(collection, msg.sender, BpegCollection.BirthType.HeldToken);

        emit SwappedAndMinted(collection, msg.sender, tokenId, weth, swapEth);
    }

    // ── admin ──────────────────────────────────────────────────────────────────

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        owner        = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Rescue ETH accidentally sent to the Router (or left over from a swap path).
    function rescueETH(address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert SwapFailed();
    }

    /// @notice Rescue ERC20 tokens left in the Router (dust from swaps, mistaken transfers).
    function rescueERC20(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).transfer(to, amount);
    }

    receive() external payable {}
}
