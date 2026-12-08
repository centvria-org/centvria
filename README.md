# Centvria (CTA)

An ERC-20 token on Arbitrum One with a fixed 100M cap, minute-by-minute issuance to stakers, and a 100-year rule: coins that are not moved for a century are burned and re-issued to active stakers. The contract has no owner and cannot be upgraded.

Website: [centvria.org](https://centvria.org) · Contact: data@centvria.org · [Leer en español](README.es.md)

| | |
|---|---|
| Network | Arbitrum One |
| Contract | [`0x2cf4e664deb19c5475fc38f42c4f11980a385d95`](https://arbiscan.io/address/0x2cf4e664deb19c5475fc38f42c4f11980a385d95#code) (exact-match verified on Arbiscan) |
| Deployed | 7 December 2026, block 531,201,614 |
| Genesis wallet (deployer) | [`0xA8Dac2460Bc2930964fc762B60D11e0E5E6413Bd`](https://arbiscan.io/address/0xA8Dac2460Bc2930964fc762B60D11e0E5E6413Bd) |
| Test network | Arbitrum Sepolia, [`0xbd1a48f0f398df221b4a1204221860e6ddc8fb2e`](https://sepolia.arbiscan.io/address/0xbd1a48f0f398df221b4a1204221860e6ddc8fb2e#code) |
| Owner / admin | None |
| Pre-sale, private sale, team allocation | None. The only pre-mine is 1 CTA, used for the first stake at launch. |

## How it works

- **Cap:** 100,000,000 CTA, including a 1 CTA pre-mine to the genesis wallet.
- **Issuance:** 23.78234398 CTA per minute, computed from time, halving every 2,102,400 minutes (1,460 days). Base issuance reaches the cap around year 107.
- **Staking:** issuance is shared among stakers in proportion to their stake, with no minimum. If nobody is staking, it accumulates and goes to the next staker. `stake`, `unstake` and `claim` pay out rewards and restart the stake's clock.
- **100-year rule:** each wallet keeps its deposits grouped by UTC day, and sends spend the oldest first. A deposit that has not moved for 36,500 days is burned. Sending CTA to yourself restarts the clock. A stake left untouched for 100 years is also burned, together with its unclaimed rewards.
- **Re-issuance:** everything burned (and any forfeited rewards) is issued again evenly over 1,825 days, on top of normal issuance.
- **No wallet scanning:** the contract keeps global per-day totals, so each day's burn costs the same regardless of how many wallets exist.
- **Immutable:** no owner, no admin functions, no proxy.

## Files

| Path | Contents |
|---|---|
| `src/Centvria.sol` | The contract (Solidity 0.8.24). Identical to the source verified on Arbiscan. Code comments are in Spanish. |
| `test/Centvria.t.sol` | Foundry tests, including a fuzz test (15/15 passing). |
| `sim/centvria_model.py` | A line-by-line Python model of the contract logic, used to check the math. |
| `sim/test_model.py` | 73 checks on the model, including a random ~250-year simulation. |
| `sim/resultado_simulacion.txt` | Output of those checks (73/73 passing). |
| `verification/centvria-standard-input-arbitrum-one.json` | Standard JSON input used to verify the contract on Arbiscan. |

## Build and test

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone https://github.com/centvria-org/centvria.git
cd centvria
forge install foundry-rs/forge-std --no-git
forge build
forge test -vv
```

The Python simulation needs nothing extra:

```bash
cd sim
python3 test_model.py
```

## Verify the deployed bytecode yourself

Compile with solc 0.8.24 (commit e11b9ed9), optimizer on, 200 runs, EVM version cancun, or submit `verification/centvria-standard-input-arbitrum-one.json` to any Solidity compiler. The constructor argument is the genesis wallet address.

## Things to know

1. **The first staker collects what has accumulated.** If days pass with nobody staking, whoever stakes first receives all accumulated issuance.
2. **Sync.** Each operation processes pending days (up to 400). If the network goes more than 400 days without any operation, someone must call `sync(days)` before transfers work again.
3. **Balance can drop without a transfer.** When a deposit turns 100 years old, `balanceOf` drops without an event at that moment. The `Transfer` to `address(0)` is emitted the next time that wallet sends.
4. **Transfer cost** is higher than a plain ERC-20 because deposits are tracked per day.
5. **Rounding.** Integer division leaves dust that is never issued (under 0.000001 CTA in 250 simulated years). It can never push supply above 100M.
6. **Contracts that hold CTA** (pools, bridges, exchanges) are subject to the 100-year rule like any wallet.

## License

MIT
