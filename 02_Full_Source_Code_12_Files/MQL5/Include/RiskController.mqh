#ifndef XAUUSD_RISK_CONTROLLER_MQH
#define XAUUSD_RISK_CONTROLLER_MQH

#include <EAConfig.mqh>
#include <RecoveryManager.mqh>
#include <Trade/Trade.mqh>

CTrade XAU_RiskTrade;




//--------------------------------------------------
// PREFIX AND TIME
//--------------------------------------------------

string XAU_RiskPrefix()
{
   return "XAU_RISK_" +
          IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)) +
          "_" +
          IntegerToString((long)InpRiskMagicNumber);
}

datetime XAU_BahrainNow()
{
   return TimeGMT() + InpBahrainUtcOffsetHours * 3600;
}

datetime XAU_IndiaNow()
{
   return TimeGMT() + 19800;
}

void XAU_LogBothTimes()
{
   Print("========== EA TIMEZONE STATUS ==========");

   Print("India Time (IST): ",
         TimeToString(XAU_IndiaNow(), TIME_DATE | TIME_SECONDS));

   Print("Bahrain Time (BH): ",
         TimeToString(XAU_BahrainNow(), TIME_DATE | TIME_SECONDS));

   Print("Daily Risk Reset: Bahrain UTC+",
         InpBahrainUtcOffsetHours);

   Print("========================================");
}

int XAU_BahrainDayKey()
{
   MqlDateTime dt;
   TimeToStruct(XAU_BahrainNow(), dt);

   return dt.year * 10000 + dt.mon * 100 + dt.day;
}

string XAU_DayKeyName(const string suffix)
{
   return XAU_RiskPrefix() + "_" +
          IntegerToString(XAU_BahrainDayKey()) +
          "_" + suffix;
}



//--------------------------------------------------
// PERSISTENT DAILY ROLLOVER STATE
//--------------------------------------------------

#define XAU_RESET_GRACE_SECONDS 60

// Number of liquidation attempts after which the risk controller reports an
// explicit escalation. Retrying continues; only the reporting is bounded.
#define XAU_LIQUIDATION_ESCALATION_ATTEMPTS 5

// Percentage points of the daily limit held back so that a single fill can
// never push the account through the daily equity-loss limit.
#define XAU_DAILY_BUDGET_BUFFER_PERCENT 0.20

string XAU_DailyStateKey(const string suffix)
{
   return XAU_RiskPrefix() + "_" + suffix;
}

int XAU_GetLastActiveDay()
{
   string key = XAU_DailyStateKey("LAST_ACTIVE_DAY");

   if(!GlobalVariableCheck(key))
      return 0;

   return (int)GlobalVariableGet(key);
}

datetime XAU_GetLastCheckUtc()
{
   string key = XAU_DailyStateKey("LAST_CHECK_UTC");

   if(!GlobalVariableCheck(key))
      return 0;

   return (datetime)GlobalVariableGet(key);
}

bool XAU_ResetIsPending()
{
   string key = XAU_DailyStateKey("RESET_PENDING");

   if(!GlobalVariableCheck(key))
      return false;

   return GlobalVariableGet(key) > 0.5;
}

void XAU_SetResetPending(const bool pending)
{
   GlobalVariableSet(
      XAU_DailyStateKey("RESET_PENDING"),
      pending ? 1.0 : 0.0
   );

   GlobalVariablesFlush();
}


void XAU_SaveDailyState(const int dayKey)
{
   string dayKeyName = XAU_DailyStateKey("LAST_ACTIVE_DAY");
   string checkKeyName = XAU_DailyStateKey("LAST_CHECK_UTC");

   ResetLastError();

   datetime dayResult = GlobalVariableSet(
      dayKeyName,
      (double)dayKey
   );

   int dayError = GetLastError();

   ResetLastError();

   datetime checkResult = GlobalVariableSet(
      checkKeyName,
      (double)TimeGMT()
   );

   int checkError = GetLastError();

   GlobalVariablesFlush();

   Print("[XAU RISK DEBUG] Saving daily state.");
   Print("[XAU RISK DEBUG] Day key: ", dayKeyName);
   Print("[XAU RISK DEBUG] Day save result: ", dayResult);
   Print("[XAU RISK DEBUG] Day error: ", dayError);

   Print("[XAU RISK DEBUG] Check key: ", checkKeyName);
   Print("[XAU RISK DEBUG] Check save result: ", checkResult);
   Print("[XAU RISK DEBUG] Check error: ", checkError);

   Print("[XAU RISK DEBUG] Bahrain day: ", dayKey);
}


bool XAU_CreateBaselineForDay(const int dayKey)
{
   // The key uses the current Bahrain date.
   if(dayKey != XAU_BahrainDayKey())
   {
      Print("[XAU RISK] Date changed during baseline creation.");
      return false;
   }

   string baselineKey = XAU_DayKeyName("BASELINE");

   // The baseline of a Bahrain day is immutable once written.
   // Recreating it from current equity would silently forgive every loss
   // already consumed during that day - for example after a reset-pending
   // acknowledgement - and would let a restart reset the 2% daily budget.
   if(GlobalVariableCheck(baselineKey))
   {
      double existingBaseline = GlobalVariableGet(baselineKey);

      if(existingBaseline > 0.0)
      {
         Print("[XAU RISK] Daily baseline preserved (immutable): ",
               DoubleToString(existingBaseline, 2));

         return true;
      }
   }

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(equity <= 0.0)
   {
      Print("[XAU RISK] Cannot create daily baseline: invalid equity.");
      return false;
   }

   GlobalVariableSet(baselineKey, equity);
   GlobalVariablesFlush();

   XAU_SaveDailyState(dayKey);

   Print("[XAU RISK] New Bahrain daily baseline: ",
         DoubleToString(equity, 2));

   return true;
}


//--------------------------------------------------
// DAILY BASELINE
//--------------------------------------------------

bool XAU_EnsureDailyBaseline()
{
   string key = XAU_DayKeyName("BASELINE");

   if(GlobalVariableCheck(key))
      return true;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(equity <= 0.0)
   {
      Print("[XAU RISK] Invalid equity. Baseline not created.");
      return false;
   }

   GlobalVariableSet(key, equity);
   GlobalVariablesFlush();

   Print("[XAU RISK] Bahrain daily baseline: ",
         DoubleToString(equity, 2));

   return true;
}

double XAU_GetDailyBaseline()
{
   string key = XAU_DayKeyName("BASELINE");

   if(!GlobalVariableCheck(key))
      return 0.0;

   return GlobalVariableGet(key);
}

//--------------------------------------------------
// TEST / SIMULATION PERMISSION
//--------------------------------------------------

bool XAU_SimulationAllowed()
{
   // Test and simulation switches must never alter behaviour on a live
   // account. The Strategy Tester and demo accounts are allowed; a real
   // account is not, regardless of input values.
   if(MQLInfoInteger(MQL_TESTER) != 0)
      return true;

   ENUM_ACCOUNT_TRADE_MODE accountMode =
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE);

   return (accountMode == ACCOUNT_TRADE_MODE_DEMO);
}

//--------------------------------------------------
// REMAINING DAILY RISK BUDGET
//--------------------------------------------------

double XAU_GetRemainingDailyRiskPercent()
{
   // Daily consumption is measured once, from the immutable daily baseline
   // to current EQUITY. Equity already contains realized P/L, commission,
   // swap and floating P/L, so every loss is counted exactly once. There is
   // deliberately no separate realized-loss term: adding one would double
   // count the losses that are already reflected in equity.
   double baseline = XAU_GetDailyBaseline();

   if(baseline <= 0.0)
      return 0.0;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(equity <= 0.0)
      return 0.0;

   double consumedPercent = 0.0;

   if(equity < baseline)
      consumedPercent = ((baseline - equity) / baseline) * 100.0;

   double remainingPercent = XAU_GetEffectiveDailyLossLimitPercent() - consumedPercent;

   if(remainingPercent < 0.0)
      remainingPercent = 0.0;

   return remainingPercent;
}

//--------------------------------------------------
// POSITION AND ORDER OWNERSHIP
//--------------------------------------------------

bool XAU_IsOwnedPositionSelected()
{
   return ((ulong)PositionGetInteger(POSITION_MAGIC)
           == InpRiskMagicNumber);
}

bool XAU_IsOwnedPendingOrderSelected()
{
   return ((ulong)OrderGetInteger(ORDER_MAGIC)
           == InpRiskMagicNumber);
}


//--------------------------------------------------
// OWNERSHIP SYMBOL (single source of truth)
//--------------------------------------------------
// Ownership must be evaluated against the exact symbol string this EA uses
// to place its orders. A separately configured value can diverge from the
// traded symbol and make the controller report a successful liquidation
// while the EA's own position is still open.
string XAU_RiskOwnershipSymbol = "";

bool XAU_RiskOwnershipSymbolReady()
{
   return (XAU_RiskOwnershipSymbol != "");
}

bool XAU_RiskSetOwnershipSymbol(const string tradedSymbol)
{
   if(StringLen(tradedSymbol) == 0 ||
      SymbolInfoDouble(tradedSymbol, SYMBOL_POINT) <= 0.0)
   {
      Print("[XAU RISK] Ownership symbol rejected: empty or invalid symbol.");

      return false;
   }

   XAU_RiskOwnershipSymbol = tradedSymbol;

   Print("[XAU RISK] Ownership symbol initialized: ",
         XAU_RiskOwnershipSymbol);

   return true;
}

int XAU_CountOwnedPositions()
{
   int count = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      // Ownership requires BOTH the traded symbol and this EA's magic.
      // Symbol-only matching would also count manual and foreign-EA
      // exposure and make liquidation verification impossible to satisfy.
      if(!XAU_RiskOwnershipSymbolReady() ||
         PositionGetString(POSITION_SYMBOL) != XAU_RiskOwnershipSymbol)
         continue;

      if(!XAU_IsOwnedPositionSelected())
         continue;

      count++;
   }

   return count;
}


int XAU_CountOwnedPendingOrders()
{
   int count = 0;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);

      if(ticket == 0 || !OrderSelect(ticket))
         continue;

      if(!XAU_RiskOwnershipSymbolReady() ||
         OrderGetString(ORDER_SYMBOL) != XAU_RiskOwnershipSymbol)
         continue;

      if(!XAU_IsOwnedPendingOrderSelected())
         continue;

      count++;
   }

   return count;
}

//--------------------------------------------------
// FOREIGN (NON-EA) EXPOSURE - REPORTED ONLY, NEVER LIQUIDATED
//--------------------------------------------------

int XAU_CountForeignPositions()
{
   int count = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(!XAU_RiskOwnershipSymbolReady() ||
         PositionGetString(POSITION_SYMBOL) != XAU_RiskOwnershipSymbol)
         continue;

      if(XAU_IsOwnedPositionSelected())
         continue;

      count++;
   }

   return count;
}

int XAU_CountForeignPendingOrders()
{
   int count = 0;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);

      if(ticket == 0 || !OrderSelect(ticket))
         continue;

      if(!XAU_RiskOwnershipSymbolReady() ||
         OrderGetString(ORDER_SYMBOL) != XAU_RiskOwnershipSymbol)
         continue;

      if(XAU_IsOwnedPendingOrderSelected())
         continue;

      count++;
   }

   return count;
}


//--------------------------------------------------
// CLOSE EA POSITIONS
//--------------------------------------------------

bool XAU_CloseOwnedPositions()
{
   bool allSucceeded = true;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
      {
         allSucceeded = false;
         continue;
      }

      // Only close THIS EA's positions on the traded symbol.
      // Manual positions and positions owned by other EAs are never
      // modified or closed by the risk controller.
      if(!XAU_RiskOwnershipSymbolReady() ||
         PositionGetString(POSITION_SYMBOL) != XAU_RiskOwnershipSymbol)
         continue;

      if(!XAU_IsOwnedPositionSelected())
         continue;

      bool closeResult = XAU_RiskTrade.PositionClose(ticket);

      uint retcode = XAU_RiskTrade.ResultRetcode();

      if(!closeResult ||
         (retcode != TRADE_RETCODE_DONE &&
          retcode != TRADE_RETCODE_DONE_PARTIAL))
      {
         Print("[XAU RISK] EA POSITION CLOSE FAILED. Ticket=",
               ticket,
               " Retcode=", retcode,
               " Description=",
               XAU_RiskTrade.ResultRetcodeDescription());

         allSucceeded = false;
      }
      else
      {
         Print("[XAU RISK] EA position close accepted. Ticket=",
               ticket);
      }
   }

   return allSucceeded;
}

//--------------------------------------------------
// DELETE EA PENDING ORDERS
//--------------------------------------------------

bool XAU_DeleteOwnedPendingOrders()
{
   bool allSucceeded = true;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);

      if(ticket == 0 || !OrderSelect(ticket))
      {
         allSucceeded = false;
         continue;
      }

      // Only delete THIS EA's pending orders on the traded symbol.
      if(!XAU_RiskOwnershipSymbolReady() ||
         OrderGetString(ORDER_SYMBOL) != XAU_RiskOwnershipSymbol)
         continue;

      if(!XAU_IsOwnedPendingOrderSelected())
         continue;

      bool deleteResult = XAU_RiskTrade.OrderDelete(ticket);

      uint retcode = XAU_RiskTrade.ResultRetcode();

      if(!deleteResult || retcode != TRADE_RETCODE_DONE)
      {
         Print("[XAU RISK] EA ORDER DELETE FAILED. Ticket=",
               ticket,
               " Retcode=", retcode,
               " Description=",
               XAU_RiskTrade.ResultRetcodeDescription());

         allSucceeded = false;
      }
      else
      {
         Print("[XAU RISK] EA pending order deleted. Ticket=",
               ticket);
      }
   }

   return allSucceeded;
}

//--------------------------------------------------
// LIQUIDATION AND VERIFICATION
//--------------------------------------------------

bool XAU_EnforceRiskLock()
{
   if(!XAU_RecoveryIsLocked())
      return true;

   // A verified liquidation is never repeated. XAU_RecoverySetLock() clears
   // the completion flag whenever a new lock is persisted.
   // Fail closed: without an ownership symbol no exposure can be identified,
   // so a successful cleanup must never be reported.
   if(!XAU_RiskOwnershipSymbolReady())
   {
      Print("[XAU RISK] OWNERSHIP SYMBOL NOT INITIALIZED.",
            " Liquidation cannot be verified. Manual intervention required.");

      return false;
   }

   if(XAU_RecoveryCleanupIsComplete())
      return true;

   static int  liquidationAttempts = 0;
   static bool escalationLogged = false;

   bool positionsClosed = XAU_CloseOwnedPositions();

   bool ordersDeleted = XAU_DeleteOwnedPendingOrders();

   // Verification uses EA-owned exposure only. Manual and foreign-EA
   // positions define neither success nor failure of this liquidation.
   int remainingPositions = XAU_CountOwnedPositions();
   int remainingOrders = XAU_CountOwnedPendingOrders();

   int foreignPositions = XAU_CountForeignPositions();
   int foreignOrders = XAU_CountForeignPendingOrders();

   bool complete = positionsClosed &&
                   ordersDeleted &&
                   remainingPositions == 0 &&
                   remainingOrders == 0;

   if(complete)
   {
      XAU_RecoverySetCleanupComplete();

      liquidationAttempts = 0;
      escalationLogged = false;

      Print("[XAU RISK] Liquidation verified successfully.",
            " OwnedPositions=0 OwnedPendingOrders=0",
            " ForeignPositionsProtected=", foreignPositions,
            " ForeignPendingOrdersProtected=", foreignOrders);
   }
   else
   {
      liquidationAttempts++;

      // Bounded reporting: the first failure and the escalation milestone
      // only, so a stuck liquidation cannot flood the journal per tick.
      if(liquidationAttempts == 1 ||
         liquidationAttempts == XAU_LIQUIDATION_ESCALATION_ATTEMPTS)
      {
         Print("[XAU RISK] LIQUIDATION INCOMPLETE. Retrying.",
               " Attempt=", liquidationAttempts,
               " Positions=", remainingPositions,
               " PendingOrders=", remainingOrders,
               " ForeignPositionsProtected=", foreignPositions,
               " ForeignPendingOrdersProtected=", foreignOrders);
      }

      if(liquidationAttempts >= XAU_LIQUIDATION_ESCALATION_ATTEMPTS &&
         !escalationLogged)
      {
         escalationLogged = true;

         Print("[XAU RISK] LOCK ESCALATION: own exposure remains after ",
               XAU_LIQUIDATION_ESCALATION_ATTEMPTS,
               " liquidation attempts. Manual intervention required.");
      }
   }

   return complete;

}

//--------------------------------------------------
// DAILY LOCK AND RESET
//--------------------------------------------------

bool XAU_RiskLocked()
{
   return XAU_RecoveryIsLocked();
}

void XAU_SetRiskLock()
{
   if(!XAU_RecoveryIsLocked())
   {
      XAU_RecoverySetLock(XAU_BahrainDayKey());
   }
}



bool XAU_ProcessDailyReset()
{
   int currentDay = XAU_BahrainDayKey();
   datetime nowUtc = TimeGMT();

   int lastDay = XAU_GetLastActiveDay();
   datetime lastCheck = XAU_GetLastCheckUtc();

   // First installation or migration from the previous version.
   if(lastDay == 0)
   {
      string baselineKey = XAU_DayKeyName("BASELINE");

      // Preserve an existing baseline or create today's baseline.
      if(!GlobalVariableCheck(baselineKey))
      {
         if(!XAU_CreateBaselineForDay(currentDay))
            return false;
      }
      else
      {
         XAU_SaveDailyState(currentDay);
         Print("[XAU RISK] Existing daily baseline preserved.");
      }

      // Reconcile an existing emergency lock.
      if(XAU_RecoveryIsLocked())
      {
         int lockDay = XAU_RecoveryGetLockDay();

         // Missing lock-day information: fail safely.
         if(lockDay <= 0)
         {
            Print("[XAU RISK] Emergency lock day is missing.");
            Print("[XAU RISK] Manual reconciliation required.");
            XAU_SetResetPending(true);
            return false;
         }

         // Do not clear a lock from the current or a future day.
         if(currentDay <= lockDay)
         {
            Print("[XAU RISK] Emergency lock is still active.");
            return false;
         }

         // Never clear a lock until liquidation is verified.
         if(!XAU_RecoveryCleanupIsComplete())
         {
            Print("[XAU RISK] Previous liquidation is incomplete.");
            XAU_EnforceRiskLock();
            return false;
         }

         // Clear only a completed lock from an earlier day.
         XAU_RecoveryClearLock();

         Print("[XAU RISK] Previous-day emergency lock cleared.");
      }

      return true;
   }

   // Never accept an unexplained backward date movement.
   if(currentDay < lastDay)
   {
      Print("[XAU RISK] Bahrain date moved backwards. Trading blocked.");
      XAU_SetResetPending(true);
      return false;
   }

   // Same Bahrain day: retain the original baseline.
   if(currentDay == lastDay && !XAU_ResetIsPending())
   {
      string baselineKey = XAU_DayKeyName("BASELINE");

      if(!GlobalVariableCheck(baselineKey))
      {
         Print("[XAU RISK] Today's baseline is missing. Trading blocked.");
         XAU_SetResetPending(true);
         return false;
      }

      GlobalVariableSet(
         XAU_DailyStateKey("LAST_CHECK_UTC"),
         (double)nowUtc
      );

      return true;
   }

   // A new Bahrain day has started.
   if(currentDay > lastDay && !XAU_ResetIsPending())
   {
      long elapsed = (long)(nowUtc - lastCheck);

      // Genuine anomalies still block trading.
      if(lastCheck <= 0 || elapsed < 0)
      {
         XAU_SetResetPending(true);

         Print("[XAU RISK] Missed Bahrain midnight reset.");
         Print("[XAU RISK] Trading blocked pending reconciliation.");

         if(XAU_RecoveryIsLocked())
            XAU_EnforceRiskLock();

         return false;
      }

      // Ordinary downtime across Bahrain midnight (terminal restart,
      // weekend, maintenance) is expected. It must not block trading and it
      // must not forgive a loss already consumed today: the previous day's
      // baseline is carried forward by the immutable-baseline rule.
      if(elapsed > XAU_RESET_GRACE_SECONDS)
      {
         Print("[XAU RISK] Rollover after downtime.",
               " ElapsedSeconds=", elapsed,
               " PreviousDay=", lastDay,
               " CurrentDay=", currentDay);
      }
   }

   // A previous emergency lock must have completed liquidation.
   if(XAU_RecoveryIsLocked())
   {
      if(!XAU_RecoveryCleanupIsComplete())
      {
         Print("[XAU RISK] Previous liquidation is incomplete.");
         XAU_EnforceRiskLock();
         return false;
      }

      if(currentDay <= XAU_RecoveryGetLockDay())
         return false;
   }

   // A missed reset requires explicit operator acknowledgement.
   if(XAU_ResetIsPending() &&
      !InpAcknowledgeMissedDailyReset)
   {
      static bool acknowledgementNoticeLogged = false;

      if(!acknowledgementNoticeLogged)
      {
         acknowledgementNoticeLogged = true;

         Print("[XAU RISK] Manual reset acknowledgement required.",
               " Set InpAcknowledgeMissedDailyReset=true to accept the",
               " reconciliation. The current day's loss accounting is",
               " preserved and will not be reset.");
      }

      return false;
   }

   // Acknowledged reconciliation must never mint a fresh budget for a day
   // that has already started: the opening equity of that day is unknown
   // and any reconstruction would forgive the losses already consumed.
   if(currentDay == lastDay)
   {
      Print("[XAU RISK] Same-day reconciliation without a usable baseline.",
            " The baseline will NOT be recreated from current equity.");
      Print("[XAU RISK] Recovery: verify the account manually, then delete",
            " the documented state keys for this account and magic number",
            " (XAU_RISK_<login>_<magic>_LAST_ACTIVE_DAY,",
            " _RESET_PENDING and the _BASELINE key of this Bahrain day).",
            " A fresh install will then create a baseline on the next start.");

      return false;
   }

   // Create and persist the new daily baseline.
   if(!XAU_CreateBaselineForDay(currentDay))
      return false;

   XAU_SetResetPending(false);

   // Clear only a completed previous-day emergency lock.
   if(XAU_RecoveryIsLocked())
   {
      XAU_RecoveryClearLock();
      Print("[XAU RISK] Previous-day emergency lock cleared.");
   }

   Print("[XAU RISK] Bahrain daily rollover completed.");

   return true;
}


//--------------------------------------------------
// RISK INITIALIZATION
//--------------------------------------------------


bool XAU_RiskInitialize()
{
   if(InpDailyLossLimitPercent <= 0.0 ||
      InpDailyLossLimitPercent > 100.0)
   {
      Print("[XAU RISK] Invalid daily loss percentage.");
      return false;
   }

   if(InpBahrainUtcOffsetHours < -12 ||
      InpBahrainUtcOffsetHours > 14)
   {
      Print("[XAU RISK] Invalid Bahrain UTC offset.");
      return false;
   }

   XAU_RiskTrade.SetExpertMagicNumber(InpRiskMagicNumber);
   XAU_RiskTrade.SetAsyncMode(false);
   XAU_RiskTrade.SetDeviationInPoints(InpRiskDeviationPoints);

   // Ownership must be bound before any daily state is evaluated.
   if(!XAU_RiskOwnershipSymbolReady())
   {
      Print("[XAU RISK] Ownership symbol not initialized.",
            " Risk initialization aborted.");

      return false;
   }
   
   
Print("[XAU RISK DEBUG] RiskInitialize calling ProcessDailyReset.");

Print("[XAU RISK DEBUG] Existing last day: ",
      XAU_GetLastActiveDay());

Print("[XAU RISK DEBUG] Existing last check: ",
      (long)XAU_GetLastCheckUtc());

Print("[XAU RISK DEBUG] Current Bahrain day: ",
      XAU_BahrainDayKey());

Print("[XAU RISK DEBUG] Current baseline: ",
      DoubleToString(XAU_GetDailyBaseline(), 2));

   // Initialize or reconcile the Bahrain daily state.
   if(!XAU_ProcessDailyReset())
   {
      Print("[XAU RISK] Daily reset is pending reconciliation.");
      Print("[XAU RISK] New trading entries remain blocked.");
   }

   XAU_ResolveAutoCapitalRisk(AccountInfoDouble(ACCOUNT_EQUITY), 0.55);
   Print("[XAU RISK] Initialized.");
   Print("[XAU RISK] Daily limit: ",
         DoubleToString(XAU_GetEffectiveDailyLossLimitPercent(), 2), "%");

   return true;
}

//--------------------------------------------------
// DAILY LOSS CHECK
//--------------------------------------------------



bool XAU_CheckDailyLoss()
{
   // Daily rollover must be valid before checking the loss limit.
   if(!XAU_ProcessDailyReset())
   {
      if(XAU_RecoveryIsLocked() &&
         !XAU_RecoveryCleanupIsComplete())
      {
         XAU_EnforceRiskLock();
      }

      return false;
   }

   // An emergency lock always blocks new entries.
   if(XAU_RecoveryIsLocked())
   {
      if(!XAU_RecoveryCleanupIsComplete())
      {
         XAU_EnforceRiskLock();
      }

      return false;
   }

   double baseline = XAU_GetDailyBaseline();
   double currentEquity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(baseline <= 0.0 || currentEquity <= 0.0)
   {
      Print("[XAU RISK] Invalid equity or missing baseline.");
      Print("[XAU RISK] Trading blocked pending reconciliation.");

      XAU_SetResetPending(true);
      return false;
   }

   // Includes floating P/L, commissions and swaps
   // as reflected in account equity.
   double lossAmount = baseline - currentEquity;
   double lossPercent = 0.0;

   if(lossAmount > 0.0)
      lossPercent = (lossAmount / baseline) * 100.0;

   if(lossPercent >= XAU_GetEffectiveDailyLossLimitPercent())
   {
      Print("[XAU RISK] DAILY HARD LOSS LIMIT REACHED.");
      Print("[XAU RISK] Starting equity: ",
            DoubleToString(baseline, 2));
      Print("[XAU RISK] Current equity: ",
            DoubleToString(currentEquity, 2));
      Print("[XAU RISK] Loss amount: ",
            DoubleToString(lossAmount, 2));
      Print("[XAU RISK] Loss percentage: ",
            DoubleToString(lossPercent, 2), "%");

      // Persist the emergency lock before liquidation.
      XAU_SetRiskLock();

      // Attempt EA-only liquidation and verification.
      XAU_EnforceRiskLock();

      return false;
   }

   return true;
}

//--------------------------------------------------
// SIMULATION MODE
//--------------------------------------------------

bool XAU_RunCircuitBreakerTest()
{
   if(!InpSimulateCircuitBreaker)
      return false;

   // Simulation must never run on a live account: it would keep the EA in
   // a permanent no-trading state with no real risk check being performed.
   if(!XAU_SimulationAllowed())
   {
      static bool blockedLogged = false;

      if(!blockedLogged)
      {
         blockedLogged = true;

         Print("[XAU SIMULATION] BLOCKED: simulation mode requires the",
               " Strategy Tester or a DEMO account. Normal trading",
               " continues; InpSimulateCircuitBreaker is ignored.");
      }

      return false;
   }

   static bool testCompleted = false;

   if(testCompleted)
      return true;

   double baseline = XAU_GetDailyBaseline();

   if(baseline <= 0.0)
   {
      Print("[XAU SIMULATION] Invalid daily baseline.");
      return true;
   }

   if(InpSimulationLossPercent <= 0.0 ||
      InpSimulationLossPercent > 100.0)
   {
      Print("[XAU SIMULATION] Invalid simulated loss percentage.");
      return true;
   }

   double simulatedLoss =
      baseline * (InpSimulationLossPercent / 100.0);

   double simulatedEquity = baseline - simulatedLoss;

   double simulatedLossPercent =
      ((baseline - simulatedEquity) / baseline) * 100.0;

   Print("========== CIRCUIT BREAKER SIMULATION ==========");

   Print("[XAU SIMULATION] Daily baseline: ",
         DoubleToString(baseline, 2));

   Print("[XAU SIMULATION] Simulated equity: ",
         DoubleToString(simulatedEquity, 2));

   Print("[XAU SIMULATION] Simulated loss: ",
         DoubleToString(simulatedLoss, 2));

   Print("[XAU SIMULATION] Simulated loss percentage: ",
         DoubleToString(simulatedLossPercent, 2), "%");

   if(simulatedLossPercent >= InpDailyLossLimitPercent)
   {
      Print("[XAU SIMULATION] PASS: Circuit breaker condition detected.");
      Print("[XAU SIMULATION] Real risk lock NOT activated.");
      Print("[XAU SIMULATION] No positions closed.");
      Print("[XAU SIMULATION] No pending orders deleted.");
   }
   else
   {
      Print("[XAU SIMULATION] PASS: Loss is below daily limit.");
   }

   Print("================================================");

   testCompleted = true;

   return true;
}


//--------------------------------------------------
// MAIN TRADING PERMISSION
//--------------------------------------------------



bool XAU_TradingAllowed()
{
   if(XAU_RecoveryIsLocked())
   {
      XAU_ProcessDailyReset();

      if(XAU_RecoveryIsLocked())
      {
         if(!XAU_RecoveryCleanupIsComplete())
         {
            XAU_EnforceRiskLock();
         }

         return false;
      }
   }

   return XAU_CheckDailyLoss();
}




bool XAU_VerifyAccountCleanup()
{
   // Diagnostic helper. Retained for post-liquidation inspection; the live
   // path verifies inside XAU_EnforceRiskLock(). Both use EA-owned counts.
   if(!XAU_RiskOwnershipSymbolReady())
   {
      Print("[XAU RISK] Ownership symbol not initialized.",
            " Cleanup verification aborted.");

      return false;
   }

   int openPositions = XAU_CountOwnedPositions();

   int pendingOrders = XAU_CountOwnedPendingOrders();

   Print("[XAU RISK] EA CLEANUP VERIFICATION");

   Print("[XAU RISK] Remaining EA positions: ",
         openPositions);

   Print("[XAU RISK] Remaining EA pending orders: ",
         pendingOrders);

   if(openPositions == 0 && pendingOrders == 0)
   {
      Print("[XAU RISK] EA cleanup verified.");

      return true;
   }

   Print("[XAU RISK] EA still has active positions or orders.");

   return false;
}

#endif
