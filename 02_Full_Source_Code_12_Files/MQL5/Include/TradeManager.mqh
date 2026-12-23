#ifndef XAUUSD_TRADE_MANAGER_MQH
#define XAUUSD_TRADE_MANAGER_MQH

#include <EAConfig.mqh>
#include <Trade/Trade.mqh>
#include <TakeProfitManager.mqh>

// Trade-outcome, exit-reason and daily performance analytics.
// ANALYTICS ONLY: it observes deal history and open positions and reports.
// It never opens, modifies or closes a position and it never touches the
// risk-controller, recovery-manager or production Global Variables.
// Included here because the trade lifecycle (entry capture, position
// observation, shutdown report) has its single integration point in this file.
#include <TradeAnalytics.mqh>

//+------------------------------------------------------------------+
//| IMPORTANT - SL/TP modification behaviour on MetaTrader 5          |
//|                                                                  |
//| A TRADE_ACTION_SLTP request whose SL and TP are both identical to |
//| the values already stored on the position is NOT answered with    |
//| TRADE_RETCODE_NO_CHANGES (10025). The terminal/tester validates   |
//| the request first and returns 10016 "invalid stops" (OrderSend    |
//| fails, GetLastError() = 4756).                                    |
//|                                                                  |
//| Market orders normally fill at the quoted price (SELL at Bid,     |
//| BUY at Ask). Because the provisional SL/TP are calculated from    |
//| that same quote, "recalculating from the actual fill" produces    |
//| the very same prices and therefore a null modification that is    |
//| always rejected. This module now detects that case, verifies the  |
//| existing protection and skips the redundant request instead of    |
//| reporting a false failure. Real changes are still sent and        |
//| verified against the broker.                                      |
//+------------------------------------------------------------------+

// SL and TP are verified independently after every modification. The
// position cache can lag the trade result, so the readback is retried a
// bounded number of times before a leg is declared unconfirmed.
#define XAU_TRADE_READBACK_ATTEMPTS 3
#define XAU_TRADE_READBACK_DELAY_MS 120

CTrade XAU_TradeManager;

// Initial automatic scalping execution settings
input double InpScalpRiskPercent       = 0.55;
input int    InpScalpStopLossPoints    = 1000;
input int    InpScalpTakeProfitPoints  = 1500;
input int    InpScalpMaxSpreadPoints   = 500;

// v1.32 Post-SL cooldown (0 disables; 120 = wait 2h after a losing stop-loss exit).
input int    InpPostSLCooldownMinutes  = 120;

//+------------------------------------------------------------------+
//| Initialize Trade Manager                                         |
//+------------------------------------------------------------------+
bool XAU_TradeInitialize()
{
   XAU_TradeManager.SetExpertMagicNumber(InpRiskMagicNumber);
   XAU_TradeManager.SetDeviationInPoints(InpRiskDeviationPoints);
   XAU_TradeManager.SetAsyncMode(false);
   // The filling mode must be resolved for the symbol that will actually be
   // traded. _Symbol is the chart symbol and may be a different instrument
   // (or a suffixed alias) than the configured execution symbol.
   string tradeSymbol = (XAU_ActiveTradeSymbol != "") ? XAU_ActiveTradeSymbol : InpTradeSymbol;
   if(tradeSymbol == "")
      tradeSymbol = _Symbol;

   if(tradeSymbol != InpRiskSymbol)
   {
      Print("[AUTO SYMBOL] Risk symbol auto-aligned to active trade symbol: ",
            tradeSymbol, " (InpRiskSymbol was ", InpRiskSymbol, ").");
   }

   if(!SymbolSelect(tradeSymbol, true))
   {
      Print("[XAU TRADE] INIT FAILED: trade symbol is not available: ",
            tradeSymbol);
      return false;
   }

   XAU_TradeManager.SetTypeFillingBySymbol(tradeSymbol);

   Print("[XAU TRADE] Automatic trade manager initialized.");

   // Trade analytics. Initialisation failure is logged only: analytics must
   // never block trading. Only reporting thresholds are passed in, so the
   // module has no dependency on the declaration order of this file.
   if(!XAU_AnalyticsInitialize(tradeSymbol,
                               InpRiskMagicNumber,
                               (double)InpBreakEvenOffsetPoints,
                               XAU_ScaledPoints(tradeSymbol, (double)InpScalpStopLossPoints),
                               InpBahrainUtcOffsetHours))
   {
      Print("[ANALYTICS] WARNING: analytics initialisation reported a problem.",
            " Trading behaviour is unaffected.");
   }
   //--------------------------------------------------------------
   // Capital and minimum-lot readiness diagnostic.
   //
   // Read-only: it reports whether the account can carry the smallest
   // tradable lot inside the configured risk percentage. It never fails
   // initialisation, never alters a risk limit and never changes a lot.
   //--------------------------------------------------------------
   {
      const double capitalEquity    = AccountInfoDouble(ACCOUNT_EQUITY);
      const double capitalMinVolume = SymbolInfoDouble(tradeSymbol, SYMBOL_VOLUME_MIN);
      const double capitalPoint     = SymbolInfoDouble(tradeSymbol, SYMBOL_POINT);
      MqlTick      capitalTick;

      XAU_ResolveAutoCapitalRisk(capitalEquity, InpScalpRiskPercent);

      const double effectiveInitRisk = XAU_GetEffectiveRiskPercent(InpScalpRiskPercent);

      if(effectiveInitRisk <= 0.0)
      {
         Print("[XAU CAPITAL CHECK] Skipped: Risk percent is not positive.");
      }
      else if(capitalMinVolume <= 0.0 || capitalPoint <= 0.0 ||
              !SymbolInfoTick(tradeSymbol, capitalTick))
      {
         Print("[XAU CAPITAL CHECK] Skipped: symbol volume/point/tick data unavailable. Error=",
               GetLastError());
      }
      else
      {
         // A BUY opened at the ask and closed at a lower price is the
         // conservative worst case for both sides of the book.
         const double minStopPoints  = XAU_ScaledPoints(tradeSymbol, (double)InpScalpStopLossPoints);
         const double deepStopPoints = XAU_ScaledPoints(tradeSymbol, 1000.0);
         double minLotLoss   = 0.0;
         double deepStopLoss = 0.0;
         const double riskPercent = XAU_GetEffectiveRiskPercent(InpScalpRiskPercent);

         if(OrderCalcProfit(ORDER_TYPE_BUY, tradeSymbol, capitalMinVolume,
                            capitalTick.ask,
                            capitalTick.ask - minStopPoints * capitalPoint,
                            minLotLoss) &&
            OrderCalcProfit(ORDER_TYPE_BUY, tradeSymbol, capitalMinVolume,
                            capitalTick.ask,
                            capitalTick.ask - deepStopPoints * capitalPoint,
                            deepStopLoss))
         {
            const double minEquityRequired =
               MathAbs(minLotLoss) * 100.0 / riskPercent;

            Print("[XAU CAPITAL CHECK] Equity=", DoubleToString(capitalEquity, 2),
                  " | Risk%=", DoubleToString(riskPercent, 2),
                  " | MinLot=", DoubleToString(capitalMinVolume, 2),
                  " | RiskAtMinStop=", DoubleToString(MathAbs(minLotLoss), 2),
                  " (", DoubleToString(minStopPoints, 0), " pts)",
                  " | RiskAt1000=", DoubleToString(MathAbs(deepStopLoss), 2),
                  " | MinEquityNeeded=", DoubleToString(minEquityRequired, 2));

            if(capitalEquity < minEquityRequired)
            {
               Print("[XAU CAPITAL CHECK] WARNING: equity is below the minimum required for the smallest allowed lot.",
                     " At InpScalpStopLossPoints=", DoubleToString(minStopPoints, 0),
                     " points the minimum lot risks ", DoubleToString(MathAbs(minLotLoss), 2),
                     " which is more than ", DoubleToString(riskPercent, 2),
                     "% of equity ", DoubleToString(capitalEquity, 2),
                     ". Entries will be skipped until capital or InpScalpRiskPercent is increased.",
                     " Recommended minimum equity=", DoubleToString(minEquityRequired, 2));
            }
         }
         else
         {
            Print("[XAU CAPITAL CHECK] Skipped: OrderCalcProfit failed. Error=",
                  GetLastError());
         }
      }
   }

   return true;
}

//+------------------------------------------------------------------+
//| Normalize price to broker tick size                              |
//+------------------------------------------------------------------+
double XAU_TradeNormalizePrice(const string symbol, const double price)
{
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   if(tickSize <= 0.0)
      return NormalizeDouble(price, digits);

   return NormalizeDouble(MathRound(price / tickSize) * tickSize, digits);
}

//+------------------------------------------------------------------+
//| Price comparison tolerance (half a tick)                         |
//+------------------------------------------------------------------+
double XAU_TradePriceTolerance(const string symbol)
{
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0)
      tickSize = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(tickSize <= 0.0)
      return 1e-8;

   return tickSize * 0.5;
}

//+------------------------------------------------------------------+
//| Compare two stop prices on the broker price grid                 |
//+------------------------------------------------------------------+
bool XAU_TradePricesEqual(const string symbol,
                          const double priceA,
                          const double priceB)
{
   if(priceA == 0.0 || priceB == 0.0)
      return (priceA == 0.0 && priceB == 0.0);

   return (MathAbs(priceA - priceB) <= XAU_TradePriceTolerance(symbol));
}

//+------------------------------------------------------------------+
//| Get volume decimal places                                        |
//+------------------------------------------------------------------+
int XAU_TradeVolumeDigits(const double step)
{
   for(int digits = 0; digits <= 8; digits++)
   {
      if(MathAbs(step - NormalizeDouble(step, digits)) < 1e-9)
         return digits;
   }
   return 8;
}

//+------------------------------------------------------------------+
//| Minimum distance between market price and a stop (in price)      |
//| Stops level and freeze level are separate broker restrictions.   |
//| A zero stops level does NOT mean that any price is acceptable.   |
//+------------------------------------------------------------------+
double XAU_TradeMinStopDistance(const string symbol)
{
   int stopsLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);

   if(point <= 0.0)
      return 0.0;

   int levels = (int)MathMax((double)stopsLevel, (double)freezeLevel);
   double distance = (double)levels * point;

   // One tick of safety margin keeps the request off the price grid edge.
   if(tickSize > 0.0)
      distance += tickSize;

   return distance;
}

//+------------------------------------------------------------------+
//| Successful retcodes for a position modification                  |
//+------------------------------------------------------------------+
bool XAU_TradeModifySucceeded(const uint retcode)
{
   return(retcode == TRADE_RETCODE_DONE ||
          retcode == TRADE_RETCODE_DONE_PARTIAL ||
          retcode == TRADE_RETCODE_NO_CHANGES);
}

//+------------------------------------------------------------------+
//| Find the EA position for this symbol (symbol + magic + ticket)   |
//| PositionSelect(symbol) is ambiguous on hedging accounts, so the  |
//| position is resolved explicitly by magic number and newest tick. |
//+------------------------------------------------------------------+
bool XAU_TradeFindOwnPosition(const string symbol, ulong &ticket)
{
   ticket = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong candidate = PositionGetTicket(i);
      if(candidate == 0 || !PositionSelectByTicket(candidate))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpRiskMagicNumber)
         continue;

      // Highest ticket = most recently opened EA position.
      if(candidate > ticket)
         ticket = candidate;
   }

   return (ticket != 0);
}

//+------------------------------------------------------------------+
//| Check if a position already exists on this symbol                |
//| Conservative: avoids conflicts with manual/other EA positions.  |
//+------------------------------------------------------------------+
//--------------------------------------------------
// THROTTLED ENTRY-BLOCK LOGGING
//--------------------------------------------------

// Entry checks run on every tick that still carries a qualifying signal, so
// an unthrottled rejection message floods the journal for as long as the
// position stays open or the spread stays wide. Transient market-state
// reasons are therefore reported once per minute and per reason code.
// Execution failures, modification results and every state transition stay
// unthrottled, so no critical warning is suppressed.
#define XAU_TRADE_BLOCK_LOG_SECONDS 60
#define XAU_TRADE_BLOCK_MAX_REASONS 8

void XAU_TradeLogBlocked(const int reasonCode, const string message)
{
   static datetime lastLogged[XAU_TRADE_BLOCK_MAX_REASONS];
   static bool     initialized = false;

   if(!initialized)
   {
      ArrayInitialize(lastLogged, 0);

      initialized = true;
   }

   int slot = reasonCode % XAU_TRADE_BLOCK_MAX_REASONS;

   if(slot < 0)
      slot += XAU_TRADE_BLOCK_MAX_REASONS;

   datetime now = TimeCurrent();

   if(lastLogged[slot] != 0 &&
      now - lastLogged[slot] < XAU_TRADE_BLOCK_LOG_SECONDS)
      return;

   lastLogged[slot] = now;

   Print(message);
}

bool XAU_TradeBlockShouldLog(const int reasonCode,
                             const int windowSeconds)
{
   // Separate slots from XAU_TradeLogBlocked() so that a reason code used by
   // a message-building caller can never silence a state-change line.
   static datetime lastLogged[XAU_TRADE_BLOCK_MAX_REASONS];
   static bool     initialized = false;

   if(!initialized)
   {
      ArrayInitialize(lastLogged, 0);

      initialized = true;
   }

   int slot = reasonCode % XAU_TRADE_BLOCK_MAX_REASONS;

   if(slot < 0)
      slot += XAU_TRADE_BLOCK_MAX_REASONS;

   datetime now = TimeCurrent();

   if(lastLogged[slot] != 0 &&
      now - lastLogged[slot] < windowSeconds)
      return false;

   lastLogged[slot] = now;

   return true;
}

bool XAU_TradeHasPositionOnSymbol(const string symbol)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      string positionSymbol = PositionGetSymbol(i);
      if(positionSymbol == symbol)
      {
         // Reported once per minute instead of once per tick: this check
         // runs for every tick that still carries a qualifying signal.
         XAU_TradeLogBlocked(1,
            "[XAU TRADE] Entry blocked: a position already exists on " +
               symbol);
         return true;
      }
   }
   return false;
}

//+------------------------------------------------------------------+
//| Validate SL/TP side and distance against a fresh tick            |
//| BUY : SL below Bid, TP above Ask                                  |
//| SELL: SL above Ask, TP below Bid                                  |
//| The opposite side of the spread is used on purpose: a stop that  |
//| sits inside the spread is rejected by the server as invalid.     |
//+------------------------------------------------------------------+
bool XAU_TradeValidateStops(const string symbol,
                            const ENUM_POSITION_TYPE positionType,
                            const double sl,
                            const double tp,
                            const MqlTick &tick,
                            string &reason)
{
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
   double margin = XAU_TradeMinStopDistance(symbol);

   if(tick.bid <= 0.0 || tick.ask <= 0.0)
   {
      reason = "invalid Bid/Ask";
      return false;
   }

   if(positionType == POSITION_TYPE_BUY)
   {
      if(sl <= 0.0 || tp <= 0.0)
      {
         reason = "SL/TP missing";
         return false;
      }

      if(sl >= tick.bid - margin)
      {
         reason = "SL not below Bid by the required distance"
                  " (SL=" + DoubleToString(sl, digits) +
                  " Bid=" + DoubleToString(tick.bid, digits) +
                  " required=" + DoubleToString(margin, digits) + ")";
         return false;
      }

      if(tp <= tick.ask + margin)
      {
         reason = "TP not above Ask by the required distance"
                  " (TP=" + DoubleToString(tp, digits) +
                  " Ask=" + DoubleToString(tick.ask, digits) +
                  " required=" + DoubleToString(margin, digits) + ")";
         return false;
      }
   }
   else if(positionType == POSITION_TYPE_SELL)
   {
      if(sl <= 0.0 || tp <= 0.0)
      {
         reason = "SL/TP missing";
         return false;
      }

      if(sl <= tick.ask + margin)
      {
         reason = "SL not above Ask by the required distance"
                  " (SL=" + DoubleToString(sl, digits) +
                  " Ask=" + DoubleToString(tick.ask, digits) +
                  " required=" + DoubleToString(margin, digits) + ")";
         return false;
      }

      if(tp >= tick.bid - margin)
      {
         reason = "TP not below Bid by the required distance"
                  " (TP=" + DoubleToString(tp, digits) +
                  " Bid=" + DoubleToString(tick.bid, digits) +
                  " required=" + DoubleToString(margin, digits) + ")";
         return false;
      }
   }
   else
   {
      reason = "unsupported position type";
      return false;
   }

   reason = "ok";
   return true;
}

//+------------------------------------------------------------------+
//| Money risk of a given stop for this position                     |
//+------------------------------------------------------------------+
bool XAU_TradeRiskAtStop(const string symbol,
                         const ENUM_POSITION_TYPE positionType,
                         const double volume,
                         const double entryPrice,
                         const double stopPrice,
                         double &riskMoney)
{
   riskMoney = 0.0;

   if(volume <= 0.0 || entryPrice <= 0.0 || stopPrice <= 0.0)
      return false;

   ENUM_ORDER_TYPE orderType = (positionType == POSITION_TYPE_BUY)
                               ? ORDER_TYPE_BUY
                               : ORDER_TYPE_SELL;

   double profit = 0.0;
   if(!OrderCalcProfit(orderType, symbol, volume, entryPrice, stopPrice, profit))
      return false;

   riskMoney = MathAbs(profit);
   return (riskMoney > 0.0);
}

//+------------------------------------------------------------------+
//| Calculate risk-based volume                                      |
//+------------------------------------------------------------------+
bool XAU_TradeCalculateVolume(
   const string symbol,
   const ENUM_ORDER_TYPE orderType,
   const double entryPrice,
   const double stopLoss,
   double &volume)
{
   volume = 0.0;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   double plannedRiskPercent = XAU_GetEffectiveRiskPercent(InpScalpRiskPercent);

   if(equity <= 0.0 || plannedRiskPercent <= 0.0)
      return false;

   // Remaining daily risk budget. A new trade must never consume more than
   // what is left of the daily equity-loss allowance, less a small buffer so
   // that one fill cannot push the account through the limit. The planned
   // risk is never increased, only reduced or skipped.
   double riskPercent = plannedRiskPercent;

   double remainingBudgetPercent = XAU_GetRemainingDailyRiskPercent();
   double allowedPercent = remainingBudgetPercent - XAU_DAILY_BUDGET_BUFFER_PERCENT;

   if(allowedPercent < riskPercent)
   {
      riskPercent = allowedPercent;

      if(riskPercent <= 0.0)
      {
         Print("[XAU TRADE] Trade skipped: remaining daily risk budget exhausted.",
               " RemainingPercent=", DoubleToString(remainingBudgetPercent, 2),
               " BufferPercent=", DoubleToString(XAU_DAILY_BUDGET_BUFFER_PERCENT, 2));

         return false;
      }

      Print("[XAU TRADE] Risk capped by remaining daily budget.",
            " PlannedPercent=", DoubleToString(plannedRiskPercent, 2),
            " AllowedPercent=", DoubleToString(riskPercent, 2),
            " RemainingPercent=", DoubleToString(remainingBudgetPercent, 2));
   }

   double riskMoney = equity * riskPercent / 100.0;
   double oneLotProfit = 0.0;

   if(!OrderCalcProfit(orderType, symbol, 1.0, entryPrice, stopLoss,
                       oneLotProfit))
   {
      Print("[XAU TRADE] OrderCalcProfit failed. Error: ", GetLastError());
      return false;
   }

   double oneLotLoss = MathAbs(oneLotProfit);
   if(oneLotLoss <= 0.0)
   {
      Print("[XAU TRADE] Invalid calculated one-lot loss.");
      return false;
   }

   double rawVolume = riskMoney / oneLotLoss;
   double minVolume = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
   double maxVolume = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX);
   double volumeStep = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);

   if(minVolume <= 0.0 || maxVolume < minVolume || volumeStep <= 0.0)
   {
      Print("[XAU TRADE] Invalid broker volume specifications.");
      return false;
   }

   // Never round volume upward: that could exceed planned risk.
   double normalizedVolume =
      MathFloor((rawVolume + 1e-10) / volumeStep) * volumeStep;
   normalizedVolume = NormalizeDouble(
      normalizedVolume, XAU_TradeVolumeDigits(volumeStep));

   if(normalizedVolume < minVolume)
   {
      Print("[XAU TRADE] Calculated volume is below broker minimum.",
            " Calculated=", normalizedVolume,
            " Minimum=", minVolume,
            " Trade skipped to protect risk limit.");
      return false;
   }

   if(normalizedVolume > maxVolume)
      normalizedVolume = maxVolume;

   double estimatedProfit = 0.0;
   if(!OrderCalcProfit(orderType, symbol, normalizedVolume,
                       entryPrice, stopLoss, estimatedProfit))
   {
      Print("[XAU TRADE] Final risk calculation failed.");
      return false;
   }

   double estimatedLoss = MathAbs(estimatedProfit);
   if(estimatedLoss > riskMoney + 0.01)
   {
      Print("[XAU TRADE] Trade skipped: calculated risk exceeds limit.",
            " Estimated=", estimatedLoss,
            " Allowed=", riskMoney);
      return false;
   }

   volume = normalizedVolume;
   Print("[XAU TRADE] Risk calculation:",
         " Equity=", DoubleToString(equity, 2),
         " Risk amount=", DoubleToString(riskMoney, 2),
         " Volume=", DoubleToString(volume, 3),
         " Estimated SL loss=", DoubleToString(estimatedLoss, 2));
   return true;
}

//+------------------------------------------------------------------+
//| Send one SL/TP request with OrderCheck preflight                 |
//| Returns true only when the broker accepted the request.          |
//+------------------------------------------------------------------+
bool XAU_TradeSendStops(const string symbol,
                        const ulong ticket,
                        const double sl,
                        const double tp,
                        const string stage)
{
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   MqlTradeRequest     request = {};
   MqlTradeCheckResult check   = {};

   request.action   = TRADE_ACTION_SLTP;
   request.position = ticket;
   request.symbol   = symbol;
   request.magic    = InpRiskMagicNumber;
   request.sl       = sl;
   request.tp       = tp;

   ResetLastError();
   bool preflightOk = OrderCheck(request, check);
   int  preflightError = GetLastError();

   Print("[XAU TRADE DEBUG] ", stage,
         " preflight. Ticket=", ticket,
         " SL=", DoubleToString(sl, digits),
         " TP=", DoubleToString(tp, digits),
         " OrderCheck=", preflightOk ? "OK" : "REJECTED",
         " CheckRetcode=", check.retcode,
         " CheckComment=", check.comment,
         " LastError=", preflightError);

   if(!preflightOk)
   {
      Print("[XAU TRADE] WARNING: OrderCheck rejected the ", stage,
            " request. Retcode=", check.retcode,
            " Comment=", check.comment,
            " Existing protection is left untouched.");
      return false;
   }

   ResetLastError();
   bool sent = XAU_TradeManager.PositionModify(ticket, sl, tp);
   uint retcode = XAU_TradeManager.ResultRetcode();
   int  lastError = GetLastError();

   Print("[XAU TRADE DEBUG] ", stage, " result.",
         " Ticket=", ticket,
         " Modified=", sent,
         " Retcode=", retcode,
         " Description=", XAU_TradeManager.ResultRetcodeDescription(),
         " Comment=", XAU_TradeManager.ResultComment(),
         " LastError=", lastError);

   if(!sent || !XAU_TradeModifySucceeded(retcode))
   {
      Print("[XAU TRADE] WARNING: ", stage,
            " request was not accepted by the broker.",
            " Retcode=", retcode,
            " Description=", XAU_TradeManager.ResultRetcodeDescription(),
            " RequestedSL=", DoubleToString(sl, digits),
            " RequestedTP=", DoubleToString(tp, digits),
            " Existing protection is left untouched.");
      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Rebase SL/TP from actual fill price with detailed diagnostics    |
//+------------------------------------------------------------------+
bool XAU_TradeApplyActualFillStops(const string symbol)
{
   // Step 1: resolve the EA position by symbol + magic (not by symbol only)
   ulong ticket = 0;
   if(!XAU_TradeFindOwnPosition(symbol, ticket))
   {
      Print("[XAU TRADE DEBUG] No EA position found on ", symbol,
            ". Provisional SL/TP, if any, remain attached.");
      return false;
   }

   if(!PositionSelectByTicket(ticket))
   {
      Print("[XAU TRADE DEBUG] Position not selectable. Ticket=", ticket);
      return false;
   }

   // Step 2: verify ticket identity before any modification
   if(PositionGetString(POSITION_SYMBOL) != symbol)
   {
      Print("[XAU TRADE DEBUG] Symbol mismatch for ticket ", ticket,
            ". Modification aborted.");
      return false;
   }

   ulong magic = (ulong)PositionGetInteger(POSITION_MAGIC);
   if(magic != InpRiskMagicNumber)
   {
      Print("[XAU TRADE DEBUG] Magic number mismatch. Ticket=", ticket,
            " Magic=", magic,
            " Expected=", InpRiskMagicNumber);
      return false;
   }

   // Step 3: read actual position information
   ENUM_POSITION_TYPE positionType =
      (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

   double actualEntry = PositionGetDouble(POSITION_PRICE_OPEN);
   double currentSL   = PositionGetDouble(POSITION_SL);
   double currentTP   = PositionGetDouble(POSITION_TP);
   double volume      = PositionGetDouble(POSITION_VOLUME);

   // Step 4: read broker specifications
   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
   int stopsLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   double minDistance = XAU_TradeMinStopDistance(symbol);

   if(actualEntry <= 0.0 || point <= 0.0 || tickSize <= 0.0 || volume <= 0.0)
   {
      Print("[XAU TRADE DEBUG] Invalid position or broker specifications.",
            " Entry=", actualEntry,
            " Point=", DoubleToString(point, 8),
            " TickSize=", DoubleToString(tickSize, 8),
            " Volume=", DoubleToString(volume, 3));
      return false;
   }

   // Step 5: calculate the configured SL/TP from the actual fill
   double desiredSL = 0.0;
   double desiredTP = 0.0;

   if(positionType == POSITION_TYPE_BUY)
   {
      desiredSL = actualEntry - XAU_ScaledPoints(symbol, (double)InpScalpStopLossPoints) * point;
      desiredTP = actualEntry + XAU_ScaledPoints(symbol, (double)InpScalpTakeProfitPoints) * point;
   }
   else if(positionType == POSITION_TYPE_SELL)
   {
      desiredSL = actualEntry + XAU_ScaledPoints(symbol, (double)InpScalpStopLossPoints) * point;
      desiredTP = actualEntry - XAU_ScaledPoints(symbol, (double)InpScalpTakeProfitPoints) * point;
   }
   else
   {
      Print("[XAU TRADE DEBUG] Unsupported position type.");
      return false;
   }

   desiredSL = XAU_TradeNormalizePrice(symbol, desiredSL);
   desiredTP = XAU_TradeNormalizePrice(symbol, desiredTP);

   // Step 6: fresh market prices
   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
   {
      Print("[XAU TRADE DEBUG] Unable to obtain current market tick.");
      return false;
   }

   // Step 7: complete diagnostics before any request
   Print("========== ACTUAL FILL SL/TP DIAGNOSTICS ==========");

   Print("[XAU TRADE DEBUG] Ticket=", ticket,
         " Magic=", magic,
         " Volume=", DoubleToString(volume, 3),
         " Type=", positionType == POSITION_TYPE_BUY ? "BUY" : "SELL");

   Print("[XAU TRADE DEBUG] Actual Entry=", DoubleToString(actualEntry, digits),
         " Current Bid=", DoubleToString(tick.bid, digits),
         " Current Ask=", DoubleToString(tick.ask, digits),
         " Spread=", DoubleToString((tick.ask - tick.bid) / point, 0),
         " points");

   Print("[XAU TRADE DEBUG] Existing SL=", DoubleToString(currentSL, digits),
         " Existing TP=", DoubleToString(currentTP, digits));

   Print("[XAU TRADE DEBUG] Requested SL=", DoubleToString(desiredSL, digits),
         " Requested TP=", DoubleToString(desiredTP, digits));

   Print("[XAU TRADE DEBUG] Digits=", digits,
         " Point=", DoubleToString(point, 8),
         " TickSize=", DoubleToString(tickSize, 8),
         " StopsLevel=", stopsLevel,
         " FreezeLevel=", freezeLevel,
         " MinDistance=", DoubleToString(minDistance, digits));

   Print("[XAU TRADE DEBUG] Configured SL points=", InpScalpStopLossPoints,
         " TP points=", InpScalpTakeProfitPoints,
         " RiskPercent=", DoubleToString(InpScalpRiskPercent, 2));

   // Step 8: null-modification guard.
   // A request that repeats the current SL and TP is rejected with
   // 10016 "invalid stops", so it must not be sent at all.
   bool slAligned = XAU_TradePricesEqual(symbol, desiredSL, currentSL);
   bool tpAligned = XAU_TradePricesEqual(symbol, desiredTP, currentTP);

   if(slAligned && tpAligned && currentSL > 0.0)
   {
      string alignedReason = "";
      if(!XAU_TradeValidateStops(symbol, positionType, currentSL, currentTP,
                                 tick, alignedReason))
      {
         Print("[XAU TRADE] WARNING: actual-fill SL/TP already match the",
               " position but protection is not valid at the current price: ",
               alignedReason);
         return false;
      }

      Print("[XAU TRADE] Actual-fill SL/TP already match the broker state",
            " (no modification required).",
            " Ticket=", ticket,
            " Entry=", DoubleToString(actualEntry, digits),
            " SL=", DoubleToString(currentSL, digits),
            " TP=", DoubleToString(currentTP, digits),
            " SL distance=", DoubleToString(MathAbs(actualEntry - currentSL) / point, 1),
            " points",
            " TP distance=", DoubleToString(MathAbs(currentTP - actualEntry) / point, 1),
            " points");
      return true;
   }

   // Step 9: never widen an existing stop.
   // Moving the SL further away increases the money at risk, so the
   // tighter broker-side stop is kept and the reason is reported.
   double finalSL = desiredSL;
   double finalTP = desiredTP;

   if(!slAligned && currentSL > 0.0)
   {
      double currentRisk = 0.0;
      double desiredRisk = 0.0;

      bool currentRiskOk = XAU_TradeRiskAtStop(symbol, positionType, volume,
                                               actualEntry, currentSL,
                                               currentRisk);
      bool desiredRiskOk = XAU_TradeRiskAtStop(symbol, positionType, volume,
                                               actualEntry, desiredSL,
                                               desiredRisk);

      if(currentRiskOk && desiredRiskOk && desiredRisk > currentRisk + 0.01)
      {
         Print("[XAU TRADE] SL widening blocked by risk control.",
               " ExistingRisk=", DoubleToString(currentRisk, 2),
               " RequestedRisk=", DoubleToString(desiredRisk, 2),
               " ExistingSL kept=", DoubleToString(currentSL, digits));
         finalSL = currentSL;
      }
   }

   // Step 10: validate the final request against the fresh tick
   string reason = "";
   if(!XAU_TradeValidateStops(symbol, positionType, finalSL, finalTP,
                              tick, reason))
   {
      Print("[XAU TRADE] WARNING: actual-fill SL/TP are not valid at the ",
            "current price: ", reason);
      Print("[XAU TRADE] Existing SL=", DoubleToString(currentSL, digits),
            " TP=", DoubleToString(currentTP, digits),
            " have not been changed. Broker stops level=", stopsLevel,
            " freeze level=", freezeLevel, ".");
      return false;
   }

   // Step 11: re-select and verify the position immediately before sending
   if(!PositionSelectByTicket(ticket))
   {
      Print("[XAU TRADE DEBUG] Position disappeared before modification.",
            " Ticket=", ticket);
      return false;
   }

   if((ulong)PositionGetInteger(POSITION_MAGIC) != InpRiskMagicNumber ||
      PositionGetString(POSITION_SYMBOL) != symbol)
   {
      Print("[XAU TRADE DEBUG] Position identity changed before modification.",
            " Ticket=", ticket);
      return false;
   }

   bool slChanged = !XAU_TradePricesEqual(symbol, finalSL, currentSL);
   bool tpChanged = !XAU_TradePricesEqual(symbol, finalTP, currentTP);

   if(!slChanged && !tpChanged)
   {
      Print("[XAU TRADE] Nothing to modify after risk validation.",
            " Ticket=", ticket,
            " SL=", DoubleToString(currentSL, digits),
            " TP=", DoubleToString(currentTP, digits));
      return true;
   }

   // Step 12: send the request (with one protection-preserving fallback)
   bool applied = XAU_TradeSendStops(symbol, ticket, finalSL, finalTP,
                                     "ACTUAL FILL");

   if(!applied && slChanged && tpChanged)
   {
      // The combined request failed. Try each changed leg separately while
      // always keeping the other leg at its current broker value. Protection
      // is never removed and the SL is never widened.
      Print("[XAU TRADE] Combined request failed; retrying changed legs",
            " separately without removing any protection.");

      if(XAU_TradeSendStops(symbol, ticket, finalSL, currentTP,
                            "ACTUAL FILL SL ONLY"))
         applied = true;
      if(XAU_TradeSendStops(symbol, ticket, currentSL, finalTP,
                                 "ACTUAL FILL TP ONLY"))
         applied = true;
   }

   if(!applied)
   {
      Print("[XAU TRADE] MODIFICATION REJECTED.",
            " Ticket=", ticket,
            " Bid=", DoubleToString(tick.bid, digits),
            " Ask=", DoubleToString(tick.ask, digits),
            " RequestedSL=", DoubleToString(finalSL, digits),
            " RequestedTP=", DoubleToString(finalTP, digits));
      Print("[XAU TRADE] Existing SL=", DoubleToString(currentSL, digits),
            " TP=", DoubleToString(currentTP, digits),
            " remain active. Verify position protection manually.");
      return false;
   }

   // Step 13: verify the broker-confirmed SL/TP
   if(!PositionSelectByTicket(ticket))
   {
      Print("[XAU TRADE] WARNING: could not reselect the position after",
            " the modification. Manual verification required.",
            " Ticket=", ticket);
      return false;
   }

   double confirmedSL = PositionGetDouble(POSITION_SL);
   double confirmedTP = PositionGetDouble(POSITION_TP);

   // Bounded readback: re-read until both legs match the request or the
   // attempt budget is exhausted. The position cache can lag the result of
   // the preceeding modification request.
   for(int readbackAttempt = 1; readbackAttempt <= XAU_TRADE_READBACK_ATTEMPTS; readbackAttempt++)
   {
      if(!PositionSelectByTicket(ticket))
         break;

      confirmedSL = PositionGetDouble(POSITION_SL);
      confirmedTP = PositionGetDouble(POSITION_TP);

      if(XAU_TradePricesEqual(symbol, confirmedSL, finalSL) &&
         XAU_TradePricesEqual(symbol, confirmedTP, finalTP))
         break;

      if(readbackAttempt < XAU_TRADE_READBACK_ATTEMPTS &&
         MQLInfoInteger(MQL_TESTER) == 0)
         Sleep(XAU_TRADE_READBACK_DELAY_MS);
   }

   double slDistance = 0.0;
   double tpDistance = 0.0;

   if(positionType == POSITION_TYPE_BUY)
   {
      slDistance = (actualEntry - confirmedSL) / point;
      tpDistance = (confirmedTP - actualEntry) / point;
   }
   else
   {
      slDistance = (confirmedSL - actualEntry) / point;
      tpDistance = (actualEntry - confirmedTP) / point;
   }

   Print("========== FINAL SL/TP VERIFICATION ==========");

   Print("[XAU TRADE] Actual-fill SL/TP adjustment confirmed.",
         " Ticket=", ticket,
         " Fill=", DoubleToString(actualEntry, digits),
         " SL=", DoubleToString(confirmedSL, digits),
         " SL Distance=", DoubleToString(slDistance, 1), " points",
         " TP=", DoubleToString(confirmedTP, digits),
         " TP Distance=", DoubleToString(tpDistance, 1), " points");

   bool slConfirmed = XAU_TradePricesEqual(symbol, confirmedSL, finalSL);
   bool tpConfirmed = XAU_TradePricesEqual(symbol, confirmedTP, finalTP);

   if(!slConfirmed || !tpConfirmed)
   {
      Print("[XAU TRADE] WARNING: broker-confirmed values differ from the",
            " request. RequestedSL=", DoubleToString(finalSL, digits),
            " ConfirmedSL=", DoubleToString(confirmedSL, digits),
            " RequestedTP=", DoubleToString(finalTP, digits),
            " ConfirmedTP=", DoubleToString(confirmedTP, digits));

      // Each leg is verified separately. Full protection is never reported
      // when only the stop loss or only the take profit was applied.
      if(!slConfirmed)
      {
         Print("[XAU TRADE] CRITICAL: stop loss NOT confirmed after the",
               " modification. Ticket=", ticket,
               " RequestedSL=", DoubleToString(finalSL, digits),
               " ConfirmedSL=", DoubleToString(confirmedSL, digits),
               " PreviousSL=", DoubleToString(currentSL, digits),
               " Manual verification required.");
         return false;
      }

      if(!tpConfirmed)
      {
         Print("[XAU TRADE] CRITICAL: take profit NOT confirmed after the",
               " modification. Ticket=", ticket,
               " RequestedTP=", DoubleToString(finalTP, digits),
               " ConfirmedTP=", DoubleToString(confirmedTP, digits),
               " The stop loss remains the active protection.");
         return false;
      }
   }

   // Protection must exist after the update.
   if(confirmedSL <= 0.0)
   {
      Print("[XAU TRADE] WARNING: the position has no stop loss after the",
            " modification. Immediate manual review required.",
            " Ticket=", ticket);
      return false;
   }

   string verifyReason = "";
   if(!XAU_TradeValidateStops(symbol, positionType, confirmedSL, confirmedTP,
                              tick, verifyReason))
   {
      // A stop can legitimately be closer than the required distance when the
      // market moved during the request; report it, keep the protection.
      Print("[XAU TRADE] NOTE: confirmed SL/TP are close to the market after",
            " the update: ", verifyReason,
            " Protection remains active.");
   }

   return true;
}

//+------------------------------------------------------------------+
//| Check whether a losing stop-loss closed inside the cooldown window |
//+------------------------------------------------------------------+
bool XAU_TradeInPostSLCooldown(const string symbol)
{
   if(InpPostSLCooldownMinutes <= 0)
      return false;

   const datetime now = TimeCurrent();
   if(now <= 0)
      return false;

   const int cooldownSeconds = InpPostSLCooldownMinutes * 60;
   const datetime fromTime = (now > cooldownSeconds + 60) ? (now - cooldownSeconds - 60) : 0;

   if(!HistorySelect(fromTime, now))
      return false;

   const int totalDeals = HistoryDealsTotal();
   for(int i = totalDeals - 1; i >= 0; i--)
   {
      const ulong dealTicket = HistoryDealGetTicket(i);
      if(dealTicket == 0)
         continue;

      const ENUM_DEAL_ENTRY entryType =
         (ENUM_DEAL_ENTRY)HistoryDealGetInteger(dealTicket, DEAL_ENTRY);

      if(entryType != DEAL_ENTRY_OUT && entryType != DEAL_ENTRY_INOUT)
         continue;

      if(HistoryDealGetString(dealTicket, DEAL_SYMBOL) != symbol)
         continue;

      if((ulong)HistoryDealGetInteger(dealTicket, DEAL_MAGIC) != InpRiskMagicNumber)
         continue;

      const ENUM_DEAL_REASON reason =
         (ENUM_DEAL_REASON)HistoryDealGetInteger(dealTicket, DEAL_REASON);

      if(reason != DEAL_REASON_SL)
         continue;

      const double netDeal =
         HistoryDealGetDouble(dealTicket, DEAL_PROFIT) +
         HistoryDealGetDouble(dealTicket, DEAL_SWAP) +
         HistoryDealGetDouble(dealTicket, DEAL_COMMISSION) +
         HistoryDealGetDouble(dealTicket, DEAL_FEE);

      // Only genuine losing stop-loss exits trigger cooldown; break-even
      // and trailing-stop wins also carry DEAL_REASON_SL in MT5.
      if(netDeal >= -0.01)
         continue;

      const datetime dealTime =
         (datetime)HistoryDealGetInteger(dealTicket, DEAL_TIME);

      if(dealTime > 0 && now >= dealTime && (now - dealTime) < cooldownSeconds)
      {
         const int remainingMin = (int)((cooldownSeconds - (now - dealTime) + 59) / 60);
         XAU_TradeLogBlocked(3,
            "[XAU TRADE] Entry blocked by post-SL cooldown (" +
            IntegerToString(remainingMin) + " min remaining).");
         return true;
      }
   }

   return false;
}

//+------------------------------------------------------------------+
//| Open a scalping BUY or SELL signal                               |
//| signal: 1 = BUY, -1 = SELL, 0 = no signal                         |
//+------------------------------------------------------------------+
bool XAU_TradeOpenScalpSignal(const string symbol, const int signal)
{
   if(signal != 1 && signal != -1)
      return false;

   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) ||
      !MQLInfoInteger(MQL_TRADE_ALLOWED) ||
      !AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))
   {
      Print("[XAU TRADE] Trading permission denied.");
      return false;
   }

   if(XAU_TradeHasPositionOnSymbol(symbol))
      return false;

   if(XAU_TradeInPostSLCooldown(symbol))
      return false;

   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
   {
      Print("[XAU TRADE] Cannot obtain market tick.");
      return false;
   }

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0.0 || tick.ask <= 0.0 || tick.bid <= 0.0 || tick.ask < tick.bid)
   {
      Print("[XAU TRADE] Invalid market prices.");
      return false;
   }

   double spreadPoints = (tick.ask - tick.bid) / point;
   double maxSpreadScaled = XAU_ScaledPoints(symbol, (double)InpScalpMaxSpreadPoints);
   if(spreadPoints > maxSpreadScaled)
   {
      // Reported once per minute while the spread stays above the limit.
      if(XAU_TradeBlockShouldLog(2, XAU_TRADE_BLOCK_LOG_SECONDS))
         Print("[XAU TRADE] Entry blocked by spread protection.",
            " Current=", DoubleToString(spreadPoints, 1),
            " Maximum=", InpScalpMaxSpreadPoints);
      return false;
   }

   ENUM_ORDER_TYPE orderType;
   ENUM_POSITION_TYPE positionType;
   double expectedEntry = 0.0;
   double provisionalSL = 0.0;
   double provisionalTP = 0.0;
   long tradeMode = SymbolInfoInteger(symbol, SYMBOL_TRADE_MODE);

   if(signal == 1)
   {
      if(tradeMode == SYMBOL_TRADE_MODE_DISABLED ||
         tradeMode == SYMBOL_TRADE_MODE_CLOSEONLY ||
         tradeMode == SYMBOL_TRADE_MODE_SHORTONLY)
      {
         Print("[XAU TRADE] BUY is not allowed for this symbol.");
         return false;
      }

      orderType = ORDER_TYPE_BUY;
      positionType = POSITION_TYPE_BUY;
      expectedEntry = tick.ask;
      provisionalSL = expectedEntry - XAU_ScaledPoints(symbol, (double)InpScalpStopLossPoints) * point;
      provisionalTP = expectedEntry + XAU_ScaledPoints(symbol, (double)InpScalpTakeProfitPoints) * point;
   }
   else
   {
      if(tradeMode == SYMBOL_TRADE_MODE_DISABLED ||
         tradeMode == SYMBOL_TRADE_MODE_CLOSEONLY ||
         tradeMode == SYMBOL_TRADE_MODE_LONGONLY)
      {
         Print("[XAU TRADE] SELL is not allowed for this symbol.");
         return false;
      }

      orderType = ORDER_TYPE_SELL;
      positionType = POSITION_TYPE_SELL;
      expectedEntry = tick.bid;
      provisionalSL = expectedEntry + XAU_ScaledPoints(symbol, (double)InpScalpStopLossPoints) * point;
      provisionalTP = expectedEntry - XAU_ScaledPoints(symbol, (double)InpScalpTakeProfitPoints) * point;
   }

   provisionalSL = XAU_TradeNormalizePrice(symbol, provisionalSL);
   provisionalTP = XAU_TradeNormalizePrice(symbol, provisionalTP);

   // Validate against the opposite side of the spread: a stop that sits
   // inside the spread is rejected by the broker as invalid stops.
   string stopReason = "";
   if(!XAU_TradeValidateStops(symbol, positionType, provisionalSL,
                              provisionalTP, tick, stopReason))
   {
      Print("[XAU TRADE] Entry blocked: provisional SL/TP are not valid",
            " at the current price: ", stopReason);
      return false;
   }

   double volume = 0.0;
   if(!XAU_TradeCalculateVolume(symbol, orderType, expectedEntry,
                               provisionalSL, volume))
      return false;

   double requiredMargin = 0.0;
   if(!OrderCalcMargin(orderType, symbol, volume, expectedEntry, requiredMargin))
   {
      Print("[XAU TRADE] Margin calculation failed.");
      return false;
   }

   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if(requiredMargin <= 0.0 || requiredMargin > freeMargin)
   {
      Print("[XAU TRADE] Entry blocked: insufficient free margin.",
            " Required=", DoubleToString(requiredMargin, 2),
            " Available=", DoubleToString(freeMargin, 2));
      return false;
   }

   string comment = (signal == 1) ? "XAU Scalping BUY" : "XAU Scalping SELL";
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   Print("[XAU TRADE] Sending ", signal == 1 ? "BUY" : "SELL",
         " order. Volume=", DoubleToString(volume, 3),
         " ProvisionalSL=", DoubleToString(provisionalSL, digits),
         " ProvisionalTP=", DoubleToString(provisionalTP, digits),
         " Bid=", DoubleToString(tick.bid, digits),
         " Ask=", DoubleToString(tick.ask, digits));

   bool sent = false;
   if(signal == 1)
      sent = XAU_TradeManager.Buy(volume, symbol, 0.0,
                                  provisionalSL, provisionalTP, comment);
   else
      sent = XAU_TradeManager.Sell(volume, symbol, 0.0,
                                   provisionalSL, provisionalTP, comment);

   uint retcode = XAU_TradeManager.ResultRetcode();
   if(!sent ||
      (retcode != TRADE_RETCODE_DONE &&
       retcode != TRADE_RETCODE_DONE_PARTIAL &&
       retcode != TRADE_RETCODE_PLACED))
   {
      Print("[XAU TRADE] Order failed.",
            " Retcode=", retcode,
            " Description=", XAU_TradeManager.ResultRetcodeDescription(),
            " Comment=", XAU_TradeManager.ResultComment(),
            " LastError=", GetLastError());
      return false;
   }

   Print("[XAU TRADE] Order request accepted.",
         " Direction=", signal == 1 ? "BUY" : "SELL",
         " Volume=", DoubleToString(volume, 3),
         " Retcode=", retcode,
         " FillPrice=", DoubleToString(XAU_TradeManager.ResultPrice(), digits));

   // Market execution can fill at a different price from the quote.
   // Recalculate the configured SL/TP distances from the actual fill.

   // Analytics: capture the entry context of the position the EA has just
   // opened (direction, open price, live stop and the market classification
   // that was current when this signal was executed). ANALYTICS ONLY: this
   // call reads the position and never modifies or closes anything.
   // Analytics only: publish the execution facts of this entry request so
   // the capture below can attribute them to the position it opened.
   // ANALYTICS ONLY: nothing here is checked and no trading call depends on
   // the result; the risk amount is 0 when the symbol cannot price it.
   XAU_AnEntryExec entryExec;
   entryExec.valid         = 1;
   entryExec.noteTime      = TimeCurrent();
   entryExec.signal        = signal;
   entryExec.expectedEntry = expectedEntry;
   entryExec.requestedSL   = provisionalSL;
   entryExec.requestedTP   = provisionalTP;
   entryExec.spreadPoints  = spreadPoints;
   entryExec.volume        = volume;
   entryExec.riskMoney     = XAU_AnRiskMoney(symbol, expectedEntry,
                                             provisionalSL, volume);
   entryExec.retcode       = (int)retcode;
   entryExec.latencyMs     = -1;

   XAU_AnalyticsNoteEntryExecution(entryExec);

   XAU_AnalyticsCaptureNewPosition(symbol);

   if(retcode == TRADE_RETCODE_DONE || retcode == TRADE_RETCODE_DONE_PARTIAL)
   {
      if(!XAU_TradeApplyActualFillStops(symbol))
         Print("[XAU TRADE] IMPORTANT: actual-fill SL/TP adjustment needs review.");
      else
         // Analytics only: the broker confirmed the applied stops, so the
         // provisional request can be replaced by the confirmed snapshot.
         XAU_AnalyticsFinaliseEntryStops(symbol);
   }
   else
   {
      Print("[XAU TRADE] Order is placed but not yet confirmed filled; ",
            "provisional SL/TP remain attached.");
   }

   return true;
}

//+------------------------------------------------------------------+
//| Manage existing EA positions                                     |
//+------------------------------------------------------------------+
void XAU_TradeManagerOnTick(const string symbol)
{
   XAU_TPManagePositions(symbol);

   // Analytics observation runs after position management, so the stop-loss
   // evidence it records is the latest stop the EA has actually applied.
   // ANALYTICS ONLY: this call never trades or modifies protection.
   XAU_AnalyticsOnTick(symbol);
}

//+------------------------------------------------------------------+
//| Shutdown                                                         |
//+------------------------------------------------------------------+
void XAU_TradeManagerShutdown()
{
   Print("[XAU TRADE] Trade manager shutdown.");

   // Final analytics catch-up and report. ANALYTICS ONLY: reads history,
   // writes the analytics report and the analytics ledger file. It does not
   // touch the risk-controller, recovery-manager or production variables.
   XAU_AnalyticsOnShutdown();
}

#endif
