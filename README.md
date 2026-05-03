# basePeg

basePeg is the public reference implementation for bPeg-style token-gated ERC-721 collections on Base.

This repo focuses on the direct holder mint path:

- deploy an ERC-721 collection gated by an ERC-20 token balance
- mint only when the wallet holds the required gate token amount
- record immutable provenance at mint time
- store the original minter, mint block, birth type, and raw gate-token balance at mint
- support creator royalties through EIP-2981
- support public minting through a router
- support listings and offers through a native marketplace

The full Mirage Garden product may include app, rendering, indexing, marketplace, and deployment layers that are outside this reference repository.

## Contracts

| Contract | Purpose |
| --- | --- |
| `BpegCollection.sol` | Minimal ERC-721 collection with gate-token provenance and EIP-2981 royalties |
| `BpegFactory.sol` | Deploys collections, enforces paid mints, records gate balance at mint |
| `BpegRouter.sol` | Public mint and swap-then-mint entry point |
| `BpegMarketplace.sol` | Native listing and offer marketplace |
| `IBpegRenderer.sol` | Renderer interface for on-chain token metadata |

## Core Model

A basePeg collection has one gate token and one threshold. A wallet mints by holding at least that threshold at mint time.

The birth record stores facts, not editorial tiers:

```solidity
struct BirthRecord {
    address originalMinter;
    uint256 mintedAtBlock;
    BirthType birthType;
    uint256 gateBalance;
}
```

`gateBalance` is the raw token balance at mint time. Apps can choose how to display it, but the contract does not label wallets as whales, legends, or other tier names.

## Fees

The factory charges a protocol mint fee for every mint path. Collection deployment itself can be free, but minting is not bypassed.

The marketplace defaults are:

- standard protocol marketplace fee: 2%
- lower fee tier marketplace fee: 0.85%

Creator royalties are read from each collection through EIP-2981 and paid separately from the protocol marketplace fee.

## Build

```bash
npm install
npm run build
```

## License

MIT