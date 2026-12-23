#ifndef XAUUSD_TAKE_PROFIT_MANAGER_MQH
#define XAUUSD_TAKE_PROFIT_MANAGER_MQH

#include <EAConfig.mqh>
#include <Trade/Trade.mqh>

CTrade XAU_TPTrade;

// Minimum improvement required before sending another trailing SL request.
// Set to 0 to restore tick-by-tick trailing modifications.
input double InpTrailingStepPoints = 50.0;

// TEST ONLY: simulate one rejected trailing modification in Strategy Tester.
input bool InpTestSimulateTrailingReject = false;

// Strategy Tester only: guard flag for one simulated trailing rejection.
static bool simulatedTrailingRejectUsed = false;

//+------------------------------------------------------------------+
//| Log a message only when it differs from the previous one         |
//| Position management runs on every tick; without throttling a      |
//| single losing position writes one line per tick to the journal.   |
//+------------------------------------------------------------------+
void XAU_TPLogOnce(const string message)
{
   static string lastMessage = "";

   if(message == lastMessage)
      return;

   lastMessage = message;

   Print(message);
}

//+------------------------------------------------------------------+
//| Normalize price to broker tick size                              |
//+------------------------------------------------------------------+
double XAU_TPNormalizePrice(const string symbol, const double price)
{
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   if(tickSize <= 0.0)
      return 0.0;

   return NormalizeDouble(MathRound(price / tickSize) * tickSize, digits);
}

//+------------------------------------------------------------------+
//| Compare two prices at half-tick resolution                       |
//+------------------------------------------------------------------+
bool XAU_TPPricesEqual(
   const string symbol,
   const double first,
   const double second)
{
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);

   if(tickSize <= 0.0)
      tickSize = SymbolInfoDouble(symbol, SYMBOL_POINT);

   if(tickSize <= 0.0)
      return (first == second);

   return (MathAbs(first - second) <= tickSize * 0.5);
}

//+------------------------------------------------------------------+
//| Calculate profit in points                                       |
//+------------------------------------------------------------------+
double XAU_TPProfitPoints(
   const string symbol,
   const ENUM_POSITION_TYPE type,
   const double openPrice)
{
   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
      return 0.0;

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return 0.0;

   double currentPrice = (type == POSITION_TYPE_BUY) ? tick.bid : tick.ask;

   if(type == POSITION_TYPE_BUY)
      return (currentPrice - openPrice) / point;

   return (openPrice - currentPrice) / point;
}

//+------------------------------------------------------------------+
//| Modify Stop Loss safely                                          |
//+------------------------------------------------------------------+
// A protective modification is only accepted when the server reports the
// requested stop back. The position cache can lag the trade result, so the
// readback is retried a bounded number of times before a failure is declared.
#define XAU_TP_READBACK_ATTEMPTS 3
#define XAU_TP_READBACK_DELAY_MS 120

bool XAU_TPModifyStop(
   const ulong ticket,
   const string symbol,
   const ENUM_POSITION_TYPE type,
   const string managementType,
   const double previousSL,
   const double requestedSL,
   const double currentTP)
{
   double newSL = XAU_TPNormalizePrice(symbol, requestedSL);
   if(newSL <= 0.0)
      return false;

   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   // Strategy Tester only: simulate exactly one trailing rejection.
   // No trade request is sent to the broker for this simulated rejection.
   if(managementType == "TRAILING" &&
      InpTestSimulateTrailingReject &&
      MQLInfoInteger(MQL_TESTER) &&
      !simulatedTrailingRejectUsed)
   {
      simulatedTrailingRejectUsed = true;

      Print("[TP TEST] SIMULATED TRAILING REJECTION.",
            " Ticket=", ticket,
            " RequestedSL=", DoubleToString(newSL, digits),
            " CurrentSL=", DoubleToString(previousSL, digits));

      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
      return false;

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return false;

   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0)
      tickSize = point;

   int stopsLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL);

   // One extra tick of margin: a stop placed exactly on the broker minimum
   // is rejected as an invalid stop by some servers.
   double minimumDistance =
      MathMax(stopsLevel, freezeLevel) * point + tickSize;

   if(type == POSITION_TYPE_BUY)
   {
      if(newSL >= tick.bid || (tick.bid - newSL) < minimumDistance)
      {
         XAU_TPLogOnce("[TP MANAGER] BUY SL modification rejected." +
                       " Ticket=" + IntegerToString((long)ticket) +
                       " NewSL=" + DoubleToString(newSL, digits) +
                       " Bid=" + DoubleToString(tick.bid, digits) +
                       " MinimumDistance=" + DoubleToString(minimumDistance, digits));
         return false;
      }
   }
   else if(type == POSITION_TYPE_SELL)
   {
      if(newSL <= tick.ask || (newSL - tick.ask) < minimumDistance)
      {
         XAU_TPLogOnce("[TP MANAGER] SELL SL modification rejected." +
                       " Ticket=" + IntegerToString((long)ticket) +
                       " NewSL=" + DoubleToString(newSL, digits) +
                       " Ask=" + DoubleToString(tick.ask, digits) +
                       " MinimumDistance=" + DoubleToString(minimumDistance, digits));
         return false;
      }
   }
   else
   {
      Print("[TP MANAGER] Invalid position type.");
      return false;
   }

   // Re-read the live position before deciding to send anything.
   if(!PositionSelectByTicket(ticket))
   {
      XAU_TPLogOnce("[TP MANAGER] Position not selectable before modification." +
                    " Ticket=" + IntegerToString((long)ticket));
      return false;
   }

   double liveSL = PositionGetDouble(POSITION_SL);
   double liveTP = PositionGetDouble(POSITION_TP);

   // Never send a request that repeats the current stop: MetaTrader answers
   // a redundant SLTP request with 10016 "invalid stops", not 10025.
   if(XAU_TPPricesEqual(symbol, newSL, liveSL) &&
      XAU_TPPricesEqual(symbol, currentTP, liveTP))
   {
      XAU_TPLogOnce("[TP MANAGER] " + managementType +
                    " already applied (no request). Ticket=" +
                    IntegerToString((long)ticket) +
                    " SL=" + DoubleToString(liveSL, digits));
      return true;
   }

   // Preflight. Only stop/price rejections block the request; other
   // preflight results are advisory, because a failed preflight must never
   // prevent protective modification of an existing position.
   MqlTradeRequest request = {};
   MqlTradeCheckResult check = {};

   request.action   = TRADE_ACTION_SLTP;
   request.symbol   = symbol;
   request.position = ticket;
   request.sl       = newSL;
   request.tp       = currentTP;
   request.magic    = InpRiskMagicNumber;

   if(!OrderCheck(request, check))
   {
      if(check.retcode == TRADE_RETCODE_INVALID_STOPS ||
         check.retcode == TRADE_RETCODE_INVALID_PRICE)
      {
         XAU_TPLogOnce("[TP MANAGER] Preflight rejected." +
                       " Ticket=" + IntegerToString((long)ticket) +
                       " Retcode=" + IntegerToString((long)check.retcode) +
                       " Comment=" + check.comment);
         return false;
      }

      Print("[TP MANAGER] Preflight advisory. Ticket=", ticket,
            " Retcode=", check.retcode,
            " Comment=", check.comment,
            " Proceeding with the request.");
   }

   if(!XAU_TPTrade.PositionModify(ticket, newSL, currentTP))
   {
      Print("[TP MANAGER] SL modification failed. Ticket=", ticket,
            " Retcode=", XAU_TPTrade.ResultRetcode(),
            " ", XAU_TPTrade.ResultRetcodeDescription());
      return false;
   }

   uint retcode = XAU_TPTrade.ResultRetcode();
   if(retcode != TRADE_RETCODE_DONE && retcode != TRADE_RETCODE_NO_CHANGES)
   {
      Print("[TP MANAGER] SL modification not confirmed. Ticket=", ticket,
            " Retcode=", retcode);
      return false;
   }

   // Readback verification: the protection is only considered applied when
   // the server returns the requested stop.
   bool   confirmed   = false;
   double confirmedSL = 0.0;

   if(PositionSelectByTicket(ticket))
      confirmedSL = PositionGetDouble(POSITION_SL);

   // Bounded readback: the position cache can lag the trade result by a few
   // milliseconds, so the requested stop is verified more than once before
   // the modification is declared failed.
   for(int readbackAttempt = 1; readbackAttempt <= XAU_TP_READBACK_ATTEMPTS; readbackAttempt++)
   {
      if(PositionSelectByTicket(ticket))
         confirmedSL = PositionGetDouble(POSITION_SL);

      if(XAU_TPPricesEqual(symbol, confirmedSL, newSL))
      {
         confirmed = true;
         break;
      }

      if(readbackAttempt < XAU_TP_READBACK_ATTEMPTS &&
         MQLInfoInteger(MQL_TESTER) == 0)
         Sleep(XAU_TP_READBACK_DELAY_MS);
   }

   if(!confirmed)
   {
      Print("[TP MANAGER] WARNING: SL reported as modified but readback",
            " differs. Ticket=", ticket,
            " Requested=", DoubleToString(newSL, digits),
            " Confirmed=", DoubleToString(confirmedSL, digits),
            " Retcode=", retcode);

      // The requested stop was not returned by the server: protection is NOT
      // confirmed. Whatever the broker still reports (previousSL) remains
      // active, so no protection is removed, but the caller must not treat
      // this modification as applied.
      Print("[TP MANAGER] CRITICAL: SL modification NOT confirmed.",
            " Ticket=", ticket,
            " Requested=", DoubleToString(newSL, digits),
            " PreviousSL=", DoubleToString(previousSL, digits),
            " Confirmed=", DoubleToString(confirmedSL, digits));

      return false;
   }

   Print("[TP MANAGER] ", managementType,
         " stop-loss modification confirmed. Ticket=", ticket,
         " PreviousSL=", DoubleToString(previousSL, digits),
         " NewSL=", DoubleToString(newSL, digits),
         " Retcode=", retcode);

   return true;
}

//+------------------------------------------------------------------+
//| Break-even management                                            |
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| Log a diagnostic at most once per throttle window                |
//| Break-even diagnostics embed live values (points, SL, target), so |
//| a text-based dedupe can never suppress them: the string differs   |
//| on every tick. Each reason code therefore owns one slot with its  |
//| own time window. A ticket change always produces one line, then   |
//| that position stays silent for the rest of the window.            |
//+------------------------------------------------------------------+
#define XAU_TP_DIAG_THROTTLE_SECONDS 900
#define XAU_TP_DIAG_MAX_REASONS 8

void XAU_TPLogThrottled(const int reasonCode, const ulong ticket, const string message)
{
   static ulong    ticketOfSlot[XAU_TP_DIAG_MAX_REASONS];
   static datetime lastPrintAt[XAU_TP_DIAG_MAX_REASONS];

   int slot = reasonCode;
   if(slot < 0 || slot >= XAU_TP_DIAG_MAX_REASONS)
      slot = 0;

   datetime now = TimeCurrent();

   if(ticketOfSlot[slot] == ticket &&
      lastPrintAt[slot] > 0 &&
      now >= lastPrintAt[slot] &&
      (now - lastPrintAt[slot]) < XAU_TP_DIAG_THROTTLE_SECONDS)
      return;

   ticketOfSlot[slot] = ticket;
   lastPrintAt[slot]  = now;

   Print(message);
}

void XAU_TPManageBreakEven(
   const ulong ticket,
   const string symbol,
   const ENUM_POSITION_TYPE type,
   const double openPrice,
   const double currentSL,
   const double currentTP,
   const double profitPoints)
{
   double beTrigger = XAU_ScaledPoints(symbol, (double)InpBreakEvenTriggerPoints);
   if(beTrigger <= 0.0 ||
      profitPoints < beTrigger)
   {
      // Throttled: fires on every tick for every losing position otherwise.
      XAU_TPLogThrottled(1, ticket, "[TP DEBUG] BE skipped. Ticket=" +
                    IntegerToString((long)ticket) +
                    " ProfitPoints=" + DoubleToString(profitPoints, 1) +
                    " Required=" + DoubleToString(beTrigger, 1));
      return;
   }

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return;

   double offset = XAU_ScaledPoints(symbol, (double)InpBreakEvenOffsetPoints) * point;

   double targetSL = (type == POSITION_TYPE_BUY)
                     ? openPrice + offset
                     : openPrice - offset;

   targetSL = XAU_TPNormalizePrice(symbol, targetSL);

   // Never move SL backwards.
   if(type == POSITION_TYPE_BUY &&
      currentSL != 0.0 &&
      currentSL >= targetSL)
   {
      XAU_TPLogThrottled(2, ticket, "[TP DEBUG] BE skipped: existing BUY SL is already better." +
                    " Ticket=" + IntegerToString((long)ticket) +
                    " CurrentSL=" + DoubleToString(currentSL, 5) +
                    " BETarget=" + DoubleToString(targetSL, 5));
      return;
   }

   if(type == POSITION_TYPE_SELL &&
      currentSL != 0.0 &&
      currentSL <= targetSL)
   {
      XAU_TPLogThrottled(3, ticket, "[TP DEBUG] BE skipped: existing SELL SL is already better." +
                    " Ticket=" + IntegerToString((long)ticket) +
                    " CurrentSL=" + DoubleToString(currentSL, 5) +
                    " BETarget=" + DoubleToString(targetSL, 5));
      return;
   }

   XAU_TPLogThrottled(4, ticket, "[TP DEBUG] BE fallback attempting modification." +
                 " Ticket=" + IntegerToString((long)ticket) +
                 " CurrentSL=" + DoubleToString(currentSL, 5) +
                 " BETarget=" + DoubleToString(targetSL, 5));

   XAU_TPModifyStop(ticket, symbol, type, "BREAK-EVEN",
                    currentSL, targetSL, currentTP);
}

//+------------------------------------------------------------------+
//| Trailing Stop management                                         |
//+------------------------------------------------------------------+
bool XAU_TPManageTrailing(
   const ulong ticket,
   const string symbol,
   const ENUM_POSITION_TYPE type,
   const double currentSL,
   const double currentTP,
   const double profitPoints)
{
   double trailStart = XAU_ScaledPoints(symbol, (double)InpTrailingStartPoints);
   double trailDist  = XAU_ScaledPoints(symbol, (double)InpTrailingDistancePoints);
   double trailStep  = XAU_ScaledPoints(symbol, InpTrailingStepPoints);
   if(trailStart <= 0.0 ||
      trailDist <= 0.0 ||
      profitPoints < trailStart)
      return false;

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return false;

   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
      return false;

   double targetSL = (type == POSITION_TYPE_BUY)
                     ? tick.bid - trailDist * point
                     : tick.ask + trailDist * point;

   targetSL = XAU_TPNormalizePrice(symbol, targetSL);
   if(targetSL <= 0.0)
      return false;

   if(type == POSITION_TYPE_BUY)
   {
      if(currentSL != 0.0)
      {
         if(targetSL <= currentSL)
            return true;

         double improvementPoints = (targetSL - currentSL) / point;
         if(improvementPoints + 1e-8 < trailStep)
            return true;
      }
   }
   else if(type == POSITION_TYPE_SELL)
   {
      if(currentSL != 0.0)
      {
         if(targetSL >= currentSL)
            return true;

         double improvementPoints = (currentSL - targetSL) / point;
         if(improvementPoints + 1e-8 < trailStep)
            return true;
      }
   }
   else
      return false;

   return XAU_TPModifyStop(ticket, symbol, type, "TRAILING",
                           currentSL, targetSL, currentTP);
}

//+------------------------------------------------------------------+
//| Persistent partial-close marker                                  |
//+------------------------------------------------------------------+
string XAU_TPPartialKey(const ulong ticket)
{
   return "XAU_TP_PARTIAL_" +
          IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)) + "_" +
          IntegerToString((long)InpRiskMagicNumber) + "_" +
          IntegerToString((long)ticket);
}

//+------------------------------------------------------------------+
//| Partial profit booking                                           |
//+------------------------------------------------------------------+
void XAU_TPManagePartialClose(
   const ulong ticket,
   const string symbol,
   const double profitPoints)
{
   double partialTrigger = XAU_ScaledPoints(symbol, (double)InpPartialCloseTriggerPoints);
   if(partialTrigger <= 0.0 ||
      InpPartialClosePercent <= 0.0 ||
      InpPartialClosePercent >= 100.0 ||
      profitPoints < partialTrigger)
      return;

   if(!PositionSelectByTicket(ticket))
      return;

   if(PositionGetString(POSITION_SYMBOL) != symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC) != InpRiskMagicNumber)
      return;

   // The position open time identifies this position instance. A marker
   // written for a different instance (previous terminal or tester session,
   // or the legacy value 1.0) must not suppress the partial close.
   datetime positionOpenTime = (datetime)PositionGetInteger(POSITION_TIME);

   string key = XAU_TPPartialKey(ticket);

   if(GlobalVariableCheck(key))
   {
      double storedMarker = GlobalVariableGet(key);

      if(storedMarker > 0.5 &&
         (datetime)(long)(storedMarker + 0.5) == positionOpenTime)
         return;
   }

   ENUM_POSITION_TYPE positionType =
      (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

   double volume = PositionGetDouble(POSITION_VOLUME);
   double minVolume = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
   double step = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);

   if(volume <= 0.0 || minVolume <= 0.0 || step <= 0.0)
      return;

   double closeVolume =
      MathFloor((volume * InpPartialClosePercent / 100.0) / step + 1e-9) * step;

   int volumeDigits = 0;
   double stepCheck = step;
   while(volumeDigits < 8 &&
         MathAbs(stepCheck - MathRound(stepCheck)) > 1e-8)
   {
      stepCheck *= 10.0;
      volumeDigits++;
   }

   closeVolume = NormalizeDouble(closeVolume, volumeDigits);
   double remainingVolume = NormalizeDouble(volume - closeVolume, volumeDigits);

   if(closeVolume < minVolume || remainingVolume < minVolume)
   {
      Print("[TP MANAGER] Partial close skipped: volume constraints.");
      return;
   }

   ENUM_ACCOUNT_MARGIN_MODE mode =
      (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);

   bool requestSent = false;
   uint retcode = 0;
   string retcodeDescription = "";

   Print("[TP MANAGER] Partial-close threshold reached.",
         " Ticket=", ticket,
         " ProfitPoints=", DoubleToString(profitPoints, 1),
         " CurrentVolume=", DoubleToString(volume, volumeDigits),
         " RequestedCloseVolume=", DoubleToString(closeVolume, volumeDigits));

   if(mode == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      requestSent = XAU_TPTrade.PositionClosePartial(ticket, closeVolume);
      retcode = XAU_TPTrade.ResultRetcode();
      retcodeDescription = XAU_TPTrade.ResultRetcodeDescription();

      if(!requestSent ||
         (retcode != TRADE_RETCODE_DONE &&
          retcode != TRADE_RETCODE_DONE_PARTIAL))
      {
         Print("[TP MANAGER] Hedging partial close failed.",
               " Ticket=", ticket,
               " Retcode=", retcode,
               " Description=", retcodeDescription);
         return;
      }
   }
   else
   {
      MqlTick tick;
      if(!SymbolInfoTick(symbol, tick))
      {
         Print("[TP MANAGER] Cannot read tick for netting partial close.");
         return;
      }

      MqlTradeRequest request = {};
      MqlTradeResult result = {};

      request.action    = TRADE_ACTION_DEAL;
      request.position  = ticket;
      request.symbol    = symbol;
      request.volume    = closeVolume;
      request.magic     = InpRiskMagicNumber;
      request.deviation = InpRiskDeviationPoints;

      if(positionType == POSITION_TYPE_BUY)
      {
         request.type  = ORDER_TYPE_SELL;
         request.price = tick.bid;
      }
      else
      {
         request.type  = ORDER_TYPE_BUY;
         request.price = tick.ask;
      }

      long fillingMode = SymbolInfoInteger(symbol, SYMBOL_FILLING_MODE);
      long executionMode = SymbolInfoInteger(symbol, SYMBOL_TRADE_EXEMODE);

      if((fillingMode & SYMBOL_FILLING_FOK) != 0)
         request.type_filling = ORDER_FILLING_FOK;
      else if((fillingMode & SYMBOL_FILLING_IOC) != 0)
         request.type_filling = ORDER_FILLING_IOC;
      else if(executionMode != SYMBOL_TRADE_EXECUTION_MARKET)
         request.type_filling = ORDER_FILLING_RETURN;
      else
      {
         Print("[TP MANAGER] No supported filling mode for partial close.");
         return;
      }

      ResetLastError();
      requestSent = OrderSend(request, result);
      retcode = result.retcode;
      retcodeDescription = result.comment;

      if(!requestSent ||
         (retcode != TRADE_RETCODE_DONE &&
          retcode != TRADE_RETCODE_DONE_PARTIAL))
      {
         Print("[TP MANAGER] Netting partial close failed.",
               " Ticket=", ticket,
               " Retcode=", retcode,
               " Comment=", result.comment,
               " LastError=", GetLastError());
         return;
      }
   }

   // The broker accepted the request. The marker is written in every
   // accepted case so the same position can never be partially closed twice.
   GlobalVariableSet(key, (double)(long)positionOpenTime);
   GlobalVariablesFlush();

   // Verify volume reduction for both hedging and netting accounts.
   if(!PositionSelectByTicket(ticket))
   {
      Print("[TP MANAGER] Position could not be reselected after partial close.",
            " Marker recorded to prevent a repeated close.",
            " Ticket=", ticket,
            " Manual verification required.");
      return;
   }

   double actualRemaining = PositionGetDouble(POSITION_VOLUME);
   if(actualRemaining >= volume - step * 0.5)
   {
      Print("[TP MANAGER] WARNING: partial close volume reduction not confirmed.",
            " Marker recorded to prevent a repeated close.",
            " Ticket=", ticket,
            " Before=", DoubleToString(volume, volumeDigits),
            " After=", DoubleToString(actualRemaining, volumeDigits),
            " Retcode=", retcode);
      return;
   }

   Print("[TP MANAGER] PARTIAL CLOSE CONFIRMED.",
         " Ticket=", ticket,
         " ProfitPoints=", DoubleToString(profitPoints, 1),
         " ClosedVolume=", DoubleToString(volume - actualRemaining, volumeDigits),
         " RemainingVolume=", DoubleToString(actualRemaining, volumeDigits),
         " Retcode=", retcode);
}

//+------------------------------------------------------------------+
//| Protective stop recovery and entry gate                          |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Protective stop recovery                                         |
//|                                                                  |
//| An EA position can survive a restart, or an execution spike, with |
//| no stop loss. Break-even and trailing both require a profit       |
//| threshold, so neither can ever protect such a position. This path |
//| restores the configured stop distance through the existing        |
//| validated modification routine and reports the condition that     |
//| must block new entries until it is resolved.                      |
//+------------------------------------------------------------------+

// Do not resend an identical recovery request while the previous one is
// still recent: a rejected stop must not become a per-tick request stream.
#define XAU_TP_RECOVERY_RETRY_SECONDS 60

// Configured protective stop distance in points. Bound by the caller,
// because InpScalpStopLossPoints is declared in TradeManager.mqh, which is
// included after this module.
double XAU_TPConfiguredStopPoints = 0.0;

// Set while an EA-owned position cannot be shown to carry a stop loss.
bool XAU_TPProtectionUnsafe = false;

//+------------------------------------------------------------------+
//| Per-ticket recovery retry state                                  |
//|                                                                  |
//| A rejected stop must not become a per-tick request stream, and a  |
//| failure on one position must never delay another position. Each   |
//| ticket owns its own timestamp, the table is fixed-size and lives  |
//| only in memory: no Global Variables, no unbounded growth.          |
//|                                                                  |
//| Elapsed time is read from the monotonic counter, so a server or    |
//| terminal clock correction cannot reset a retry interval. Records   |
//| of live positions are never evicted: exhausted capacity blocks     |
//| new entries instead of dropping another ticket's throttle.         |
//+------------------------------------------------------------------+
#define XAU_TP_RECOVERY_SLOTS 16

// Retry spacing in milliseconds, measured on the monotonic counter.
#define XAU_TP_RECOVERY_RETRY_MS 60000

ulong    XAU_TPRetryTicket[XAU_TP_RECOVERY_SLOTS];
ulong    XAU_TPRetryAt[XAU_TP_RECOVERY_SLOTS];           // GetTickCount64() stamp, 0 = unused
ulong    XAU_TPRetryGoneSince[XAU_TP_RECOVERY_SLOTS];    // absence stamp, 0 = not observed

//+------------------------------------------------------------------+
//| Position state as seen by the retry table                        |
//|                                                                  |
//| PositionSelectByTicket() only asks the local cache for a ticket.  |
//| A failure therefore proves nothing on its own: the position may   |
//| be closed, or the cache may be momentarily incomplete. The state  |
//| is only reported as closed when the terminal's own position        |
//| enumeration no longer lists the ticket.                            |
//+------------------------------------------------------------------+
enum ENUM_XAU_TP_POSITION_STATE
{
   XAU_TP_POSITION_OPEN      = 0,   // selectable: the position exists
   XAU_TP_POSITION_CLOSED    = 1,   // absent from the position enumeration
   XAU_TP_POSITION_UNCERTAIN = 2    // listed or unreadable, state unproven
};

ENUM_XAU_TP_POSITION_STATE XAU_TPResolvePositionState(const ulong ticket)
{
   if(ticket == 0)
      return XAU_TP_POSITION_UNCERTAIN;

   // A successful selection is direct proof that the position exists.
   if(PositionSelectByTicket(ticket))
      return XAU_TP_POSITION_OPEN;

   // Selection failed. The position list is the only other authority, and
   // a ticket that still appears in it is neither closed nor readable.
   int total = PositionsTotal();

   for(int i = 0; i < total; i++)
   {
      if((ulong)PositionGetTicket(i) == ticket)
         return XAU_TP_POSITION_UNCERTAIN;
   }

   return XAU_TP_POSITION_CLOSED;
}

int XAU_TPRetryFind(const ulong ticket)
{
   if(ticket == 0)
      return -1;

   for(int i = 0; i < XAU_TP_RECOVERY_SLOTS; i++)
   {
      if(XAU_TPRetryTicket[i] == ticket)
         return i;
   }

   return -1;
}

//+------------------------------------------------------------------+
//| Monotonic elapsed time between two retry stamps                  |
//|                                                                  |
//| Stamps come from GetTickCount64(), which never moves backwards.   |
//| Unsigned subtraction stays correct across counter wraparound,     |
//| which for a 64-bit millisecond counter is not reachable in use.   |
//+------------------------------------------------------------------+
ulong XAU_TPRetryElapsed(const ulong nowMs, const ulong recordedAt)
{
   return (nowMs - recordedAt);
}

bool XAU_TPRetryAllowed(const ulong ticket, const ulong nowMs)
{
   int slot = XAU_TPRetryFind(ticket);

   if(slot < 0)
      return true;

   ulong recordedAt = XAU_TPRetryAt[slot];

   // A stamp of zero means the record is unusable: treat it as expired.
   // Elapsed time is monotonic, so clock changes cannot reset it.
   if(recordedAt == 0)
      return true;

   return (XAU_TPRetryElapsed(nowMs, recordedAt) >= (ulong)XAU_TP_RECOVERY_RETRY_MS);
}

//+------------------------------------------------------------------+
//| Report a retry record whose position state is uncertain          |
//|                                                                  |
//| Throttled to once a minute per ticket, because every management    |
//| pass keeps retrying. The record and its slot are preserved, so     |
//| blocking new entries is the only safe remaining action.            |
//+------------------------------------------------------------------+
void XAU_TPLogPositionStateUncertain(const ulong ticket)
{
   static datetime lastLogAt  = 0;
   static ulong    lastTicket = 0;

   datetime now = TimeCurrent();   // log throttle only, not retry spacing

   if(lastTicket == ticket && lastLogAt > 0 && now >= lastLogAt &&
      (now - lastLogAt) < XAU_TP_RECOVERY_RETRY_SECONDS)
      return;

   lastLogAt  = now;
   lastTicket = ticket;

   Print("[TP MANAGER] CRITICAL: position state is uncertain.",
         " PositionSelectByTicket() failed while the terminal position",
         " list cannot confirm the ticket. Ticket=", ticket,
         " The stop-loss retry record is preserved, its slot is not reused,",
         " and new entries stay blocked until the position is verified.");
}

//+------------------------------------------------------------------+
//| Decide whether a retry record may be released                    |
//|                                                                  |
//| PositionSelectByTicket() is a cache operation, so its failure is  |
//| never accepted as proof that a position closed. A record is        |
//| released only when the terminal's own position enumeration no      |
//| longer contains the ticket AND that absence has persisted for a    |
//| full retry interval on the monotonic counter.                      |
//|                                                                  |
//| An uncertain ticket keeps its record and its slot, blocks new      |
//| entries and is reported once a minute. Removing or reusing a live  |
//| ticket's record would silently drop its throttle, so it is never   |
//| done. Other slots are unaffected, so the remaining positions are   |
//| still managed in the same pass.                                    |
//+------------------------------------------------------------------+
bool XAU_TPRetrySlotReleasable(const int slot)
{
   if(slot < 0 || slot >= XAU_TP_RECOVERY_SLOTS)
      return false;

   ulong ticket = XAU_TPRetryTicket[slot];

   if(ticket == 0)
      return true;

   ENUM_XAU_TP_POSITION_STATE state = XAU_TPResolvePositionState(ticket);

   if(state == XAU_TP_POSITION_OPEN)
   {
      // Presence is confirmed, so any earlier absence observation is void.
      XAU_TPRetryGoneSince[slot] = 0;

      return false;
   }

   if(state == XAU_TP_POSITION_UNCERTAIN)
   {
      // The cache cannot be trusted: keep the record, keep the slot, block
      // entries and void the pending absence so it cannot age into a
      // release while the position is unreadable.
      XAU_TPRetryGoneSince[slot] = 0;
      XAU_TPProtectionUnsafe     = true;

      XAU_TPLogPositionStateUncertain(ticket);

      return false;
   }

   ulong nowMs        = GetTickCount64();
   ulong missingSince = XAU_TPRetryGoneSince[slot];

   if(nowMs == 0)
      return false;   // Monotonic counter unavailable: fail closed.

   if(missingSince == 0)
   {
      // First observation of the absence. Zero is reserved for "not
      // observed", so a zero counter reading is stored as one.
      XAU_TPRetryGoneSince[slot] = (nowMs == 0 ? 1 : nowMs);

      return false;
   }

   return (XAU_TPRetryElapsed(nowMs, missingSince) >=
           (ulong)XAU_TP_RECOVERY_RETRY_MS);
}

//+------------------------------------------------------------------+
//| Find a reusable retry slot                                       |
//|                                                                  |
//| Only unused slots and slots whose position is confirmed closed are |
//| reusable. A record belonging to a live or unreadable position      |
//| keeps its slot, so no ticket can lose its throttle to another one. |
//+------------------------------------------------------------------+
int XAU_TPRetryFindReusable()
{
   for(int i = 0; i < XAU_TP_RECOVERY_SLOTS; i++)
   {
      if(XAU_TPRetryTicket[i] == 0)
         return i;

      // A failed selection alone never releases a record: the slot is
      // reusable only once the position is confirmed closed.
      if(XAU_TPRetrySlotReleasable(i))
      {
         return i;
      }
   }

   return -1;
}

bool XAU_TPRetryRecord(const ulong ticket, const ulong nowMs)
{
   if(ticket == 0)
      return false;

   int slot = XAU_TPRetryFind(ticket);

   // An existing record only needs a fresh stamp.
   if(slot >= 0)
   {
      XAU_TPRetryAt[slot]        = nowMs;
      XAU_TPRetryGoneSince[slot] = 0;

      return true;
   }

   // A slot may be reused only when it is unused or when the
   // position it refers to is confirmed closed. A live or unreadable
   // position keeps its record, so no ticket loses its throttle.


   slot = XAU_TPRetryFindReusable();

   if(slot < 0)
   {
      return false;

   }

   XAU_TPRetryTicket[slot]    = ticket;
   XAU_TPRetryAt[slot]        = nowMs;
   XAU_TPRetryGoneSince[slot] = 0;


   return true;

   // The caller blocks new entries when this returns false.
   // (retry tracking capacity exhausted)
}

void XAU_TPRetryCleanup()
{
   for(int i = 0; i < XAU_TP_RECOVERY_SLOTS; i++)
   {
      ulong recordTicket = XAU_TPRetryTicket[i];

      if(recordTicket == 0)
         continue;

      // Only a position that is confirmed closed may lose its record. A
      // failed selection is not proof of closure, so an unreadable
      // position keeps both its record and its slot.
      if(XAU_TPRetrySlotReleasable(i))
      {
         XAU_TPRetryTicket[i]    = 0;
         XAU_TPRetryAt[i]        = 0;
         XAU_TPRetryGoneSince[i] = 0;
      }
   }
}

//+------------------------------------------------------------------+
//| Report exhausted retry tracking capacity                         |
//+------------------------------------------------------------------+
void XAU_TPLogRetryCapacityExhausted(const ulong ticket)
{
   static datetime lastLogAt = 0;

   datetime now = TimeCurrent();   // log throttle only, not retry spacing

   if(lastLogAt > 0 && now >= lastLogAt &&
      (now - lastLogAt) < XAU_TP_RECOVERY_RETRY_SECONDS)
      return;

   lastLogAt = now;

   Print("[TP MANAGER] CRITICAL: stop-loss retry tracking capacity is",
         " exhausted. Ticket=", ticket,
         " Every retry slot is held by a live position or one not yet",
         " confirmed closed, so no request is sent and no record is evicted.",
         " New entries are blocked until a slot is released and all",
         " positions are verified.");
}

//+------------------------------------------------------------------+
//| Validate an existing stop loss                                   |
//|                                                                  |
//| An existing stop is only accepted when it is on the correct side  |
//| of the market and representable on the symbol price grid. A stop  |
//| that fails either test is reported as unsafe and is never         |
//| overwritten automatically, because repairing it would change the  |
//| client's risk settings.                                           |
//|                                                                  |
//| Distance against the broker stops and freeze levels is checked    |
//| separately: a stop that price has approached is still protective, |
//| it is merely not modifiable, so it is reported through tooClose   |
//| instead of being treated as missing protection.                   |
//+------------------------------------------------------------------+
bool XAU_TPValidateExistingStop(
   const string symbol,
   const ENUM_POSITION_TYPE type,
   const double stopLoss,
   string &reason,
   bool &tooClose)
{
   reason   = "";
   tooClose = false;

   if(stopLoss <= 0.0 || !MathIsValidNumber(stopLoss))
   {
      reason = "stop loss missing";

      return false;
   }

   double point    = SymbolInfoDouble(symbol, SYMBOL_POINT);
   double tickSize = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);

   if(point <= 0.0 || tickSize <= 0.0)
   {
      reason = "symbol point or tick size unavailable";

      return false;
   }

   // Price precision: the stop must sit on the symbol tick grid.
   double normalized = XAU_TPNormalizePrice(symbol, stopLoss);

   if(normalized <= 0.0 ||
      !XAU_TPPricesEqual(symbol, normalized, stopLoss))
   {
      reason = "stop loss not aligned to the symbol tick size";

      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
   {
      reason = "no tick available to validate the stop";

      return false;
   }

   if(tick.bid <= 0.0 || tick.ask <= 0.0)
   {
      reason = "invalid Bid/Ask";

      return false;
   }

   int stopsLevel  = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevel = (int)SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL);

   // The broker minimum governs placing and moving a stop. An existing
   // stop that price has approached is measured against the same distance
   // but only reported, because it still caps the loss.
   // Placement adds one extra tick of margin; validity does not.
   double minimumDistance = MathMax(stopsLevel, freezeLevel) * point;

   if(type == POSITION_TYPE_BUY)
   {
      if(stopLoss >= tick.bid)
      {
         reason = "BUY stop loss is not below the current Bid";

         return false;
      }

      if(minimumDistance > 0.0 && (tick.bid - stopLoss) < minimumDistance)
      {
         tooClose = true;
         reason   = "BUY stop loss is inside the broker minimum distance";

         // Protective but not modifiable: reported, never overwritten.
      }
   }
   else if(type == POSITION_TYPE_SELL)
   {
      if(stopLoss <= tick.ask)
      {
         reason = "SELL stop loss is not above the current Ask";

         return false;
      }

      if(minimumDistance > 0.0 && (stopLoss - tick.ask) < minimumDistance)
      {
         tooClose = true;
         reason   = "SELL stop loss is inside the broker minimum distance";

         // Protective but not modifiable: reported, never overwritten.
      }
   }
   else
   {
      reason = "unsupported position type";

      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Warn once a minute when a protective stop is too close to modify |
//+------------------------------------------------------------------+
void XAU_TPWarnStopTooClose(
   const ulong ticket,
   const string symbol,
   const double stopLoss)
{
   static datetime lastWarnAt = 0;

   datetime now = TimeCurrent();

   // Terminal time moved backwards: log instead of suppressing forever.
   if(lastWarnAt > 0 && now >= lastWarnAt &&
      (now - lastWarnAt) < XAU_TP_RECOVERY_RETRY_SECONDS)
      return;

   lastWarnAt = now;

   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   Print("[TP MANAGER] WARNING: stop loss is inside the broker minimum",
         " distance. Ticket=", ticket,
         " SL=", DoubleToString(stopLoss, digits),
         " The stop still caps the loss and is left unchanged.");

   return;
}

//+------------------------------------------------------------------+
//| Bind the configured protective stop distance                     |
//+------------------------------------------------------------------+
bool XAU_TPSetConfiguredStopPoints(const double stopPoints)
{
   if(stopPoints <= 0.0)
   {
      Print("[TP MANAGER] Invalid configured stop distance: ",
            DoubleToString(stopPoints, 1));

      return false;
   }

   XAU_TPConfiguredStopPoints = stopPoints;

   Print("[TP MANAGER] Protective stop distance: ",
         DoubleToString(XAU_TPConfiguredStopPoints, 1), " points");

   return true;
}

//+------------------------------------------------------------------+
//| Restore a missing stop loss on one EA position                   |
//|                                                                  |
//| The configured distance is applied from the position open price.  |
//| If that price distance is no longer valid at the current market   |
//| (the position has moved beyond its stop), the request is rejected |
//| by the existing stop validation instead of placing a stop on the  |
//| wrong side of the market. The caller must then block new entries. |
//+------------------------------------------------------------------+
bool XAU_TPEnsureProtection(
   const ulong ticket,
   const string symbol,
   const ENUM_POSITION_TYPE type,
   const double openPrice,
   const double currentSL,
   const double currentTP)
{
   // A stop already exists: validate it, never overwrite, tighten or widen
   // it here. Repairing an invalid stop would silently change the client's
   // configured risk, so the stop is reported and left exactly as recorded.
   if(currentSL > 0.0)
   {
      string reason   = "";
      bool   tooClose = false;

      if(XAU_TPValidateExistingStop(symbol, type, currentSL,
                                    reason, tooClose))
      {
         if(tooClose)
            XAU_TPWarnStopTooClose(ticket, symbol, currentSL);

         return true;
      }

      Print("[TP MANAGER] CRITICAL: existing stop loss is not valid",
            " protection. Ticket=", ticket,
            " SL=", DoubleToString(currentSL,
                                   (int)SymbolInfoInteger(symbol,
                                                          SYMBOL_DIGITS)),
            " Reason=", reason,
            " The stop is left unchanged. New entries stay blocked until",
            " an operator restores a valid stop.");

      return false;
   }

   if(XAU_TPConfiguredStopPoints <= 0.0)
   {
      Print("[TP MANAGER] CRITICAL: position has no stop loss and no",
            " configured stop distance is available. Ticket=", ticket,
            " Manual intervention required.");

      return false;
   }

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return false;

   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

   double protectiveSL = (type == POSITION_TYPE_BUY)
                         ? openPrice - XAU_TPConfiguredStopPoints * point
                         : openPrice + XAU_TPConfiguredStopPoints * point;

   protectiveSL = XAU_TPNormalizePrice(symbol, protectiveSL);

   if(protectiveSL <= 0.0)
      return false;

   ulong nowMs = GetTickCount64();
   // Per-ticket throttle: one rejected request must not become a stream.

   // Retry state is fixed size and in memory only: no Global Variables.

   // Each ticket keeps one timestamp; nothing grows with history.
   if(!XAU_TPRetryAllowed(ticket, nowMs))
      return false;

   // Record the attempt for this ticket only; other tickets keep their
   // own timestamps and stay independently recoverable.
   if(!XAU_TPRetryRecord(ticket, nowMs))
   {
      XAU_TPProtectionUnsafe = true;

      XAU_TPLogRetryCapacityExhausted(ticket);

      return false;
   }

   // XAU_TPRetryCleanup() drops the record once closure is confirmed,
   // so the table can never grow with position history.

   Print("[TP MANAGER] MISSING STOP LOSS. Restoring configured protection.",
         " Ticket=", ticket,
         " Type=", (type == POSITION_TYPE_BUY ? "BUY" : "SELL"),
         " Open=", DoubleToString(openPrice, digits),
         " ProtectiveSL=", DoubleToString(protectiveSL, digits));

   if(!XAU_TPModifyStop(ticket, symbol, type, "SL RECOVERY",
                        currentSL, protectiveSL, currentTP))
   {
      Print("[TP MANAGER] CRITICAL: stop-loss recovery NOT confirmed.",
            " Ticket=", ticket,
            " RequestedSL=", DoubleToString(protectiveSL, digits),
            " New entries stay blocked until protection is verified.");

      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Entry gate                                                       |
//| Reports whether new entries must be blocked by the unsafe state.  |
//+------------------------------------------------------------------+
bool XAU_TPEntriesBlocked()
{
   if(!XAU_TPProtectionUnsafe)
      return false;

   static datetime lastLogAt = 0;

   datetime now = TimeCurrent();

   if(lastLogAt == 0 ||
      now < lastLogAt ||
      (now - lastLogAt) >= XAU_TP_RECOVERY_RETRY_SECONDS)
   {
      lastLogAt = now;

      Print("[TP MANAGER] NEW ENTRIES BLOCKED: an EA position has no",
            " verified stop loss or state. Position management continues.");
   }

   return true;
}

//+------------------------------------------------------------------+
//| Startup protection audit                                         |
//|                                                                  |
//| Runs once from OnInit. Every EA position (traded symbol + magic)   |
//| is reported and any missing stop is restored before entries are    |
//| permitted. Manual and foreign positions are never touched.         |
//+------------------------------------------------------------------+
bool XAU_TPAuditOpenPositions(const string symbol)
{
   bool allProtected = true;

   // Retry records are released only for positions confirmed closed.
   XAU_TPRetryCleanup();

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
      {
         // An unreadable position cannot be audited: fail closed.
         Print("[TP MANAGER] CRITICAL: position could not be inspected",
               " during the startup audit. Ticket=", ticket,
               " Index=", i,
               " New entries stay blocked.");
         allProtected = false;

         continue;
      }

      if(PositionGetString(POSITION_SYMBOL) != symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpRiskMagicNumber)
         continue;

      int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

      ENUM_POSITION_TYPE type =
         (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double currentSL = PositionGetDouble(POSITION_SL);
      double currentTP = PositionGetDouble(POSITION_TP);

      Print("[TP MANAGER] Startup protection audit. Ticket=", ticket,
            " Type=", (type == POSITION_TYPE_BUY ? "BUY" : "SELL"),
            " Volume=", DoubleToString(PositionGetDouble(POSITION_VOLUME), 2),
            " Open=", DoubleToString(openPrice, digits),
            " SL=", DoubleToString(currentSL, digits),
            " TP=", DoubleToString(currentTP, digits));

      // An existing stop is validated, never assumed safe. A stop that is
      // already present is never overwritten by the recovery path.

      if(!XAU_TPEnsureProtection(ticket, symbol, type, openPrice,
                                 currentSL, currentTP))
      {
         allProtected = false;

         continue;
      }

      if(!PositionSelectByTicket(ticket) ||
         PositionGetDouble(POSITION_SL) <= 0.0)
      {
         allProtected = false;
      }

      // Readback confirmation: the value the server reports back is
      // validated again, so the gate cannot clear on an unverified stop.
      string verifyReason   = "";
      bool   verifyTooClose = false;
      double confirmedSL    = PositionGetDouble(POSITION_SL);

      if(!XAU_TPValidateExistingStop(symbol, type, confirmedSL,
                                     verifyReason, verifyTooClose))
      {
         Print("[TP MANAGER] CRITICAL: stop-loss readback is not valid",
               " protection. Ticket=", ticket,
               " SL=", DoubleToString(confirmedSL, digits),
               " Reason=", verifyReason,
               " New entries stay blocked.");

         allProtected = false;
      }
   }

   // The audit must not clear a gate it did not establish: retry cleanup
   // can withhold a record whose position state could not be verified.
   XAU_TPProtectionUnsafe = (!allProtected || XAU_TPProtectionUnsafe);

   if(XAU_TPProtectionUnsafe)
   {
      Print("[TP MANAGER] CRITICAL: EA exposure exists without verified",
            " stop-loss protection. New entries are blocked.");
   }

   return allProtected;
}

//+------------------------------------------------------------------+
//| Report a position ticket that could not be selected              |
//|                                                                  |
//| Selection failures are transient by nature, so the same ticket is  |
//| reported at most once a minute while every pass still retries it.  |
//+------------------------------------------------------------------+
void XAU_TPLogSelectionFailure(const ulong ticket, const int index)
{
   static datetime lastLogAt  = 0;
   static ulong    lastTicket = 0;

   datetime now = TimeCurrent();

   // Terminal time moved backwards: log instead of suppressing forever.
   if(lastTicket == ticket && lastLogAt > 0 && now >= lastLogAt &&
      (now - lastLogAt) < XAU_TP_RECOVERY_RETRY_SECONDS)
      return;

   lastLogAt  = now;
   lastTicket = ticket;

   Print("[TP MANAGER] CRITICAL: position could not be selected.",
         " Protection state unknown, new entries blocked, retrying next",
         " pass. Ticket=", ticket,
         " Index=", index);

   return;
}

//+------------------------------------------------------------------+
//| Manage all EA positions                                          |
//+------------------------------------------------------------------+
void XAU_TPManagePositions(const string symbol)
{
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) ||
      !MQLInfoInteger(MQL_TRADE_ALLOWED) ||
      !AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))
      return;

   // Reset the gate for this pass. It is set again only when an EA-owned
   // position cannot be shown to carry a valid stop loss.
   XAU_TPProtectionUnsafe = false;

   // Retry records are released only for positions confirmed closed.
   XAU_TPRetryCleanup();

   // Every pass re-evaluates the gate from scratch, so a position that
   // regains a valid stop clears it on the next management pass.


   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
      {
         XAU_TPProtectionUnsafe = true;

         XAU_TPLogSelectionFailure(0, i);

         continue;
      }

      // A position that cannot be inspected is not silently skipped: its
      // protection state is unknown, so entries are blocked and the next
      // pass retries. Other positions are still managed normally.
      if(!PositionSelectByTicket(ticket))
      {
         XAU_TPProtectionUnsafe = true;

         XAU_TPLogSelectionFailure(ticket, i);

         continue;
      }


      string positionSymbol = PositionGetString(POSITION_SYMBOL);
      ulong magic = (ulong)PositionGetInteger(POSITION_MAGIC);

      if(positionSymbol != symbol || magic != InpRiskMagicNumber)
         continue;

      ENUM_POSITION_TYPE type =
         (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double currentSL = PositionGetDouble(POSITION_SL);
      double currentTP = PositionGetDouble(POSITION_TP);
      double profitPoints = XAU_TPProfitPoints(symbol, type, openPrice);

      // Protection first: a position without a stop is the only state that
      // can produce unlimited loss, so it is corrected before any
      // profit-taking logic runs.
      if(currentSL <= 0.0)
      {
         if(!XAU_TPEnsureProtection(ticket, symbol, type, openPrice,
                                    currentSL, currentTP))
         {
            XAU_TPProtectionUnsafe = true;

            continue;
         }

         if(!PositionSelectByTicket(ticket))
         {
            XAU_TPProtectionUnsafe = true;

            continue;
         }

         currentSL = PositionGetDouble(POSITION_SL);
         currentTP = PositionGetDouble(POSITION_TP);

         if(currentSL <= 0.0)
         {
            XAU_TPProtectionUnsafe = true;

            continue;
         }
      }

      // An existing stop is validated here, and a stop that was just
      // restored is re-checked after readback, so the gate cannot clear on
      // a value the server never confirmed. No stop is ever overwritten.
      string protectionReason   = "";
      bool   protectionTooClose = false;

      if(currentSL <= 0.0 ||
         !XAU_TPValidateExistingStop(symbol, type, currentSL,
                                     protectionReason, protectionTooClose))
      {
         Print("[TP MANAGER] CRITICAL: verified stop loss is not valid",
               " protection. Ticket=", ticket,
               " SL=", DoubleToString(currentSL,
                                      (int)SymbolInfoInteger(symbol,
                                                             SYMBOL_DIGITS)),
               " Reason=", (currentSL <= 0.0 ? "stop loss missing"
                                             : protectionReason),
               " New entries stay blocked.");

         XAU_TPProtectionUnsafe = true;

         continue;
      }

      if(protectionTooClose)
         XAU_TPWarnStopTooClose(ticket, symbol, currentSL);

      XAU_TPManagePartialClose(ticket, symbol, profitPoints);

      if(!PositionSelectByTicket(ticket))
         continue;

      currentSL = PositionGetDouble(POSITION_SL);
      currentTP = PositionGetDouble(POSITION_TP);

      // Once trailing is active, attempt the trailing update first.
      // Then refresh the position SL before evaluating break-even.
      // This prevents a stale SL value from allowing break-even to move
      // an already tighter trailing stop backwards.
      double effTrailStart = XAU_ScaledPoints(symbol, (double)InpTrailingStartPoints);
      if(effTrailStart > 0.0 &&
         profitPoints >= effTrailStart)
      {
         XAU_TPManageTrailing(ticket, symbol, type,
                              currentSL, currentTP, profitPoints);

         // Re-read the position after the trailing request. If trailing
         // succeeded, the refreshed SL will normally be tighter than BE,
         // and the BE manager's no-backwards guard will leave it unchanged.
         // If trailing was rejected and the current SL is absent or weaker,
         // BE gets a chance to establish the configured protection.
         if(!PositionSelectByTicket(ticket))
            continue;

         currentSL = PositionGetDouble(POSITION_SL);
         currentTP = PositionGetDouble(POSITION_TP);

         XAU_TPManageBreakEven(ticket, symbol, type, openPrice,
                               currentSL, currentTP, profitPoints);
      }
      else
      {
         XAU_TPManageBreakEven(ticket, symbol, type, openPrice,
                               currentSL, currentTP, profitPoints);
      }
   }
}

//+------------------------------------------------------------------+
//| Initialize Take Profit Manager                                   |
//+------------------------------------------------------------------+
bool XAU_TPInitialize()
{
   XAU_TPTrade.SetExpertMagicNumber(InpRiskMagicNumber);
   XAU_TPTrade.SetDeviationInPoints(InpRiskDeviationPoints);
   XAU_TPTrade.SetAsyncMode(false);

   Print("[TP MANAGER] Initialized.",
         " TrailingStepPoints=", DoubleToString(InpTrailingStepPoints, 1));

   return true;
}

#endif
