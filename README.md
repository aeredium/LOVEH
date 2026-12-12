# LOVEH

Lending markets on the AEREDIUM chain, with no owner, no administrative key and no governance, save the naming of the price source described below.

Anyone may create a market by naming the token lent, the collateral accepted, the price source, the borrowing limit and the rate formula. Once created, a market is fixed for its whole life: nobody can change it, pause it or upgrade it. Lenders earn the interest borrowers pay, less a protocol fee of 10 percent written into the code and paid by the contract to the AEREDIUM Foundation, in the token the market lends. Liquidation is open to anyone, at a published discount.

## What a market depends on

A market is only as sound as its price. By ruling of 13 December 2026, the price of every market comes from one LOVEH price source: for each asset, the midpoint of the Chainlink price and the CoinGecko price, in USD. Whoever creates a market does not choose it. If one of the two sources is missing, or the two differ by more than a set bound, the last agreed price stays in place and new borrowing stops, while repayment and liquidation continue. The AEREDIUM Foundation may name a different source if one of them changes, and holds no other power over any market.

The contracts in this repository do not enforce this yet. In the version deployed on the testnet, the creator of a market names its price source and the contract does not vet it, so a price source that reports a wrong price can cost that market's lenders their deposits and its borrowers their collateral. It cannot touch the deposits, loans or collateral of another market; a market that takes this market's receipt token as its collateral or loan token takes on this market's risk.

The same holds for the two tokens. A market credits what it receives, so a token that takes a fee on transfer works, and a loan in it may take more than one payment to close. A token whose balances change by themselves, or that takes from the sender more than the amount sent, is not supported: it breaks the accounting of the market built on it, and of no other.

## The yield and the rate

A lender's yield is roughly the borrowing rate, multiplied by the utilisation, multiplied by 0.9. Interest is charged on the loans alone, at a per-second rate the market's rate formula computes from the utilisation (loans divided by deposits); 10 percent of it is the protocol fee and the rest is added to the deposits, so every receipt redeems for more of the token lent.

A rate formula is a contract whose every figure is fixed when it is deployed. LOVEH1, the first family of markets, permits one formula, the kinked formula (`src/rates/KinkedRateFormula.sol`): a base rate, a slope below a target utilisation, a steeper slope above it, and the target. Its four figures are the average of the three leaders at the time, by ruling of 15 November 2026, frozen at deployment. `script/DeployLoveh1.s.sol` takes them as inputs and this repository does not hold them; anyone may read them from the deployed formula: `baseRate()`, `slopeBelow()`, `slopeAbove()` and `targetUtilisation()`.

## Deployment

LOVEH1 on the AEREDIUM testnet (chain 2237), deployed on 30 November 2026 from commit `bca9e06` with `script/DeployLoveh1.s.sol`:

| Contract | Address |
| --- | --- |
| `FoundationTill` | `0x6e5Af5675Fde36B35A58993Be75468DbDae6E9cf` |
| `KinkedRateFormula` | `0xc9bCe4a775d2a4eB6aDf5795e34CC73A0479914B` |
| `MarketFactory` | `0x7aFBc2171F46c08899587f195c322a3Ec3812E8b` |

## Build and test

The contracts are built with [Foundry](https://book.getfoundry.sh/) on Solidity 0.8.39, targeting the
Cancun EVM that the AEREDIUM chain's execution layer (EVMSO) supports. The only dependencies are
forge-std and OpenZeppelin Contracts (used for `SafeERC20`, `IERC20` and `ReentrancyGuard`), pulled in
as git submodules.

```sh
git clone --recurse-submodules <this repository>
forge build
forge test          # unit, fuzz (10,000 runs) and invariant (1,000 runs) tests, as set in foundry.toml
forge coverage
```

Every pull request and every push to `main` runs `forge fmt --check`, `forge build` and `forge test` on forge 1.9.0 (`.github/workflows/test.yml`).

Layout:

- `src/` — `MarketFactory`, `Market`, `ReceiptToken`, the rate formulas under `src/rates/` (PolyForm Shield).
- `interfaces/` — the Solidity interfaces, their JSON ABIs under `interfaces/abi/`, and usage examples (MIT).
- `test/` — the Foundry tests, with mock tokens (including fee-on-transfer and freezable tokens), a
  mock price source, and the invariant handler under `test/invariant/`.

To regenerate the ABIs after a change: `forge inspect <Contract> abi --json > interfaces/abi/<Contract>.json`.

## Licences

- **Core contracts** (everything outside the `interfaces` folder): PolyForm Shield License 1.0.0. The code may be read, checked and used, but not to provide anything that competes with it. This licence does not expire. See `LICENSE`.
- **Interfaces, contract descriptions, software kit and examples** (the `interfaces` folder): MIT License, so that anyone may build wallets, dashboards and other tools on the markets from day one. See `interfaces/LICENSE`.

Required Notice: Copyright Aeredium IP Limited (https://aeredium.io)
