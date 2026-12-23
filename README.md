# Forcurr_bot — XAUUSD_Scalper_Phase1 (v1.32)

Backup repository for **XAUUSD_Scalper_Phase1 (v1.32)** — an MT5 MQL5 Expert Advisor for XAUUSD (Gold).

## Contents

- `01_Compiled_Bot_Only_Standard_Recommended/` — Latest compiled binary (`XAUUSD_Scalper_Phase1.ex5`, `0 errors, 0 warnings`)
- `02_Full_Source_Code_12_Files/` — Complete MQL5 source code (`1` EA `.mq5` + `11` custom `.mqh` includes)
- `03_Evidence_and_Proof_Files/` — Backtest equity curve, trade ledger CSV, live demo execution proofs & summary
- `04_Setup_MultiBroker_and_Live_Safety_Guide_EN.docx` — Setup, multi-broker & live safety guide

## Key Features (v1.32 Final)

- **Strategy:** M1 Bollinger Bands / RSI pullback scalper with M15 + H1 strong-trend confirmation (no martingale, no grid)
- **Validated Entry Filters:** Strong Trend Gate (`true`), Active Session Window (`08:00–22:00` server time), Dead-Market Volatility Floor (`M15 ATR >= 0.15%`), 2-hour Post-SL Cooldown
- **Risk & Exit Management:** SL `1000` pts / TP `1500` pts, Break-Even `450` pts (`+50` lock), Trailing `500/250` pts (step `50`), `50%` Partial Close at `700` pts, Bahrain UTC+3 hard daily loss limit
- **Multi-Broker & Auto-Configuration:**
  - Auto Capital Risk & Daily Limit selection (`InpAutoCapitalRisk = true`: `$2,000+` Standard / `$20+` Cent USC → `0.55% / 2.0%`; `$1,000` → `1.05% / 3.0%`; `$500` → `2.10% / 5.0%`; `$200` → `5.10% / 12.0%`; `$100` → `10.50% / 15.0%`; `< $100` safely skipped)
  - Auto Chart Symbol detection (supports `XAUUSD`, `XAUUSDc`, `XAUUSDm`, `GOLD`, `XAUUSD.pro`, etc.)
  - Auto 2-digit / 3-digit broker point scaling (`×10` on `0.001`-point brokers)
- **Live Safety:** Session Guard + Live Economic News Engine (`15m` before / `10m` after high-impact USD news, fail-closed)

## Verified Performance Summary

- **Backtest (EC Markets Demo, `2024.02.12–2026.12.16`, `$10,000`, `0.55%` risk, generated ticks):**
  - `228` trades (`172 W / 56 L`) | **Win Rate:** `75.44%` | **Profit Factor:** `1.47`
  - **Net Profit:** `+$1,381.54` (est. live net after `~$7/lot` EC commission: `+$1,293.41`)
  - **Max Closed-Trade DD:** `$229.38` (`2.29%`) | All 3 years profitable (`2024`, `2025`, `2026`)
- **Live Demo Proof (`ECMarketsLtd-Demo #800273639`):**
  - 3/3 winning trades verified (`+$24.88` total: `#431538455 +$10.04`, `#431693990 +$2.00`, `#434696414 +$12.84`)

> *Note: Strategy Tester uses generated ticks with `$0` tester commission/swap and bypasses live Economic Calendar events inside tester runs. Live performance varies with broker spreads, slippage, swap, and live news blocks.*
