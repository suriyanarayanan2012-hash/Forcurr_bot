#property strict
#property version "1.30"

input string InpTradeSymbol = "XAUUSD";


#include <EAConfig.mqh>
#include <Logger.mqh>
#include <RecoveryManager.mqh>
#include <RiskController.mqh>
#include <TakeProfitManager.mqh>
#include <TradeManager.mqh>
#include <ScalpingEngine.mqh>
#include <NewsTradingEngine_Phase1.mqh>
#include <SessionGuard.mqh>

//+------------------------------------------------------------------+
//| Broker specifications                                            |
//+------------------------------------------------------------------+
string XAU_ActiveSymbol = "";

void XAU_PrintBrokerSpecifications()
{
   string symbol = (XAU_ActiveSymbol != "") ? XAU_ActiveSymbol : InpTradeSymbol;

   Print("========== XAUUSD BROKER DIAGNOSTICS ==========");

   Print("Broker: ", AccountInfoString(ACCOUNT_COMPANY));
   Print("Server: ", AccountInfoString(ACCOUNT_SERVER));
   Print("Account currency: ", AccountInfoString(ACCOUNT_CURRENCY));
   Print("Symbol: ", symbol);

   Print("Digits: ",
         SymbolInfoInteger(symbol, SYMBOL_DIGITS));

   Print("Point: ",
         DoubleToString(SymbolInfoDouble(symbol, SYMBOL_POINT), 8));

   Print("Tick size: ",
         DoubleToString(SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE), 8));

   Print("Tick value profit: ",
         DoubleToString(
            SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE_PROFIT), 8));

   Print("Tick value loss: ",
         DoubleToString(
            SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE_LOSS), 8));

   Print("Contract size: ",
         DoubleToString(
            SymbolInfoDouble(symbol, SYMBOL_TRADE_CONTRACT_SIZE), 2));

   Print("Minimum volume: ",
         DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN), 4));

   Print("Maximum volume: ",
         DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX), 4));

   Print("Volume step: ",
         DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP), 4));

   Print("Stops level: ",
         SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL));

   Print("Freeze level: ",
         SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL));

   Print("================================================");
}



//+------------------------------------------------------------------+
//| Emergency lock test - DEMO ACCOUNT ONLY                          |
//+------------------------------------------------------------------+

void XAU_RunEmergencyLockTest()
{
   static bool testExecuted = false;

   if(!InpTestEmergencyLock || testExecuted)
      return;

   // Never allow this test on a live account.
   ENUM_ACCOUNT_TRADE_MODE accountMode =
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE);

   if(accountMode != ACCOUNT_TRADE_MODE_DEMO)
   {
      Print("[XAU TEST] BLOCKED: This test requires a DEMO account.");
      return;
   }

   // Prevent repeated activation on every tick.
   testExecuted = true;

   Print("========== EMERGENCY LOCK TEST ==========");
   Print("[XAU TEST] Demo account verified.");
   Print("[XAU TEST] Activating persistent emergency lock.");

   // Mark the lock as test-created BEFORE it is persisted. A lock that is
   // written without the marker can never be cleared by the demo switch,
   // which is the safe direction; the reverse must never be possible.
   XAU_RecoverySetTestLock();

   Print("[XAU TEST] Test-lock marker persisted.");

   XAU_SetRiskLock();

   bool cleanupComplete = XAU_EnforceRiskLock();

   if(cleanupComplete)
   {
      Print("[XAU TEST] PASS: Emergency lock activated.");
      Print("[XAU TEST] PASS: Account cleanup verified.");
   }
   else
   {
      Print("[XAU TEST] WARNING: Account cleanup incomplete.");
      Print("[XAU TEST] Risk controller must continue retrying cleanup.");
   }

   Print("[XAU TEST] Disable InpTestEmergencyLock after this test.");
   Print("==========================================");
}


bool XAU_ClearDemoTestLock()
{
   if(!InpClearTestEmergencyLock)
      return true;

   ENUM_ACCOUNT_TRADE_MODE accountMode =
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE);

   if(accountMode != ACCOUNT_TRADE_MODE_DEMO)
   {
      Print("[XAU RESET] BLOCKED: Demo account required.");
      return false;
   }

   // Nothing to clear: the switch must be inert on an unlocked account.
   if(!XAU_RecoveryIsLocked())
   {
      Print("[XAU RESET] No active emergency lock. Nothing to clear.");
      return true;
   }

   // The switch may only remove a lock that a test created. A genuine
   // daily-loss lock carries no test marker and is therefore untouchable
   // here, no matter which inputs are enabled.
   if(!XAU_RecoveryIsTestLock())
   {
      Print("[XAU RESET] BLOCKED: the active emergency lock was not created",
            " by a test. A genuine daily-loss lock cannot be cleared with",
            " this switch.");

      return false;
   }

   // Second safety condition: a real daily-loss breach must never be
   // cleared, even if a stale test marker were somehow present.
   double clearBaseline = XAU_GetDailyBaseline();
   double clearEquity   = AccountInfoDouble(ACCOUNT_EQUITY);

   if(clearBaseline > 0.0 && clearEquity > 0.0)
   {
      double clearLossPercent =
         ((clearBaseline - clearEquity) / clearBaseline) * 100.0;

      if(clearLossPercent >= InpDailyLossLimitPercent)
      {
         Print("[XAU RESET] BLOCKED: daily loss already consumed.",
               " LossPercent=", DoubleToString(clearLossPercent, 2),
               " Limit=", DoubleToString(InpDailyLossLimitPercent, 2),
               " This is a genuine risk lock, not a test lock.");

         return false;
      }
   }

   // Never clear a lock while positions or pending orders exist.
   if(PositionsTotal() > 0 || OrdersTotal() > 0)
   {
      Print("[XAU RESET] BLOCKED: Account must have no positions or orders.");
      return false;
   }

   XAU_RecoveryClearLock();

   // XAU_RecoveryClearLock() removes the lock together with its marker.
   Print("[XAU RESET] Demo test lock cleared (test marker removed).");
   return true;
}
//+------------------------------------------------------------------+
//| Initialization                                                    |
//+------------------------------------------------------------------+


int OnInit()
{
   XAU_LogInfo("EA initialization started.");

   // 1. Resolve active trading symbol (auto-detects broker Gold suffixes like XAUUSDc/XAUUSDm/GOLD)
   XAU_ActiveSymbol = XAU_ResolveActiveSymbol(InpTradeSymbol);

   if(!SymbolSelect(XAU_ActiveSymbol, true))
   {
      XAU_LogError("Cannot select symbol: " + XAU_ActiveSymbol);
      return INIT_FAILED;
   }

   Print("[AUTO BROKER SCALE] Symbol=", XAU_ActiveSymbol,
         " Digits=", SymbolInfoInteger(XAU_ActiveSymbol, SYMBOL_DIGITS),
         " Point=", DoubleToString(SymbolInfoDouble(XAU_ActiveSymbol, SYMBOL_POINT), 8),
         " PointScale=", DoubleToString(XAU_PointScale(XAU_ActiveSymbol), 1));

   // 1b. Validate news protection configuration before any trading starts.
   //     This only rejects unusable news windows; daily risk, emergency lock
   //     and position management are independent of this check.
   if(!XAU_NewsValidateConfiguration())
   {
      XAU_LogError("Invalid news protection configuration.");
      return INIT_PARAMETERS_INCORRECT;
   }

   // 1c. Validate market session protection bounds before any trading starts.
   //     This rejects unusable buffers/thresholds only. An unavailable broker
   //     schedule is not an init failure: the guard stays fail-closed at
   //     runtime and blocks entries without touching position management.
   if(!XAU_SessionValidateConfiguration())
   {
      XAU_LogError("Invalid market session protection configuration.");
      return INIT_PARAMETERS_INCORRECT;
   }

   // 2. Print broker specifications
   XAU_PrintBrokerSpecifications();

   // 3. Print account type
   ENUM_ACCOUNT_MARGIN_MODE marginMode =
      (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);

   if(marginMode == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
      Print("[ACCOUNT TYPE] HEDGING ACCOUNT");
   else if(marginMode == ACCOUNT_MARGIN_MODE_RETAIL_NETTING)
      Print("[ACCOUNT TYPE] NETTING ACCOUNT");
   else if(marginMode == ACCOUNT_MARGIN_MODE_EXCHANGE)
      Print("[ACCOUNT TYPE] EXCHANGE ACCOUNT");

   XAU_LogBothTimes();

   // 4. Initialize recovery manager
   if(!XAU_RecoveryInitialize())
   {
      XAU_LogError("Recovery initialization failed.");
      return INIT_FAILED;
   }
   
   if(!XAU_NewsInitialize())
{
   Print("[MAIN EA] News engine initialization failed.");
   return INIT_FAILED;
}

   // 4b. Bind risk ownership to the exact symbol this EA trades.
   //     Ownership must use the same string that opens the position;
   //     a separately configured symbol can diverge and make the
   //     liquidation verification report a false success.
   if(!XAU_RiskSetOwnershipSymbol(XAU_ActiveSymbol))
   {
      XAU_LogError("Risk ownership symbol initialization failed.");
      return INIT_FAILED;
   }

   if(InpRiskSymbol != XAU_ActiveSymbol)
   {
      XAU_LogInfo("Auto-aligned risk ownership to active symbol: " +
                  XAU_ActiveSymbol + " (InpRiskSymbol was " + InpRiskSymbol + ").");
   }

   // 5. Initialize risk controller
   if(!XAU_RiskInitialize())
   {
      XAU_LogError("Risk controller initialization failed.");
      return INIT_FAILED;
   }

   // 6. Initialize trade manager
   if(!XAU_TradeInitialize())
   {
      XAU_LogError("Trade manager initialization failed.");
      return INIT_FAILED;
   }

   // 7. Initialize scalping engine
   if(!XAU_ScalpingInitialize(XAU_ActiveSymbol))
   {
      XAU_LogError("Scalping engine initialization failed.");
      return INIT_FAILED;
   }

   // 8. Initialize take-profit manager
   if(!XAU_TPInitialize())
   {
      XAU_LogError("Take Profit manager initialization failed.");
      return INIT_FAILED;
   }

   // 8b. Bind the protective stop distance and audit any position that
   //     survived a restart before new entries are permitted.
   if(!XAU_TPSetConfiguredStopPoints(XAU_ScaledPoints(XAU_ActiveSymbol, (double)InpScalpStopLossPoints)))
   {
      XAU_LogError("Take Profit stop distance initialization failed.");
      return INIT_FAILED;
   }

   XAU_TPAuditOpenPositions(XAU_ActiveSymbol);

   // 8c. Initialize the market session guard. It reads the published broker
   //     schedule only and never changes risk state, ownership rules or the
   //     protective stop distance configured above.
   if(!XAU_SessionGuardInitialize(XAU_ActiveSymbol))
   {
      // Initialization failure means the schedule could not be read at all.
      // The guard then blocks new entries but must not stop the EA: existing
      // positions still need management and protective retries.
      XAU_LogWarning("Market session guard initialization failed." +
                     " New entries will remain blocked until a schedule" +
                     " can be read; position management continues.");
   }

   // 9. Optional demo lock reset
   if(!XAU_ClearDemoTestLock())
   {
      XAU_LogError("Demo test lock reset failed.");
      return INIT_FAILED;
   }

   // 10. Optional emergency lock test
   XAU_RunEmergencyLockTest();

   // 11. Start timer
   if(!EventSetTimer(5))
   {
      XAU_LogError("Failed to start EA timer.");
      XAU_ScalpingShutdown();
      return INIT_FAILED;
   }

   XAU_LogInfo("Recovery manager initialized.");
   XAU_LogInfo("Risk controller initialized.");
   XAU_LogInfo("Trade manager initialized.");
   XAU_LogInfo("Scalping engine initialized.");
   XAU_LogInfo("Take Profit manager initialized.");
   XAU_LogInfo("India and Bahrain time display enabled.");

   XAU_LogInfo("EA initialization completed.");

   return INIT_SUCCEEDED;
}


//+------------------------------------------------------------------+
//| Deinitialization                                                  |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();

   Print("[MAIN EA] OnDeinit called. Reason: ", reason);

   XAU_ScalpingShutdown();

   Print("[MAIN EA] Scalping shutdown completed.");

   XAU_TradeManagerShutdown();
   XAU_NewsShutdown();
   XAU_SessionGuardShutdown();
   XAU_RecoveryShutdown();

   XAU_LogInfo(
      "EA stopped. Reason: " + IntegerToString(reason)
   );
}
//+------------------------------------------------------------------+
//| Tick event                                                        |
//+------------------------------------------------------------------+



void OnTick()
{
   // Circuit-breaker simulation only
   // Circuit-breaker simulation only. Restricted to the Strategy Tester or
   // a DEMO account: on a live account this switch would silently keep the
   // EA in a permanent no-trading state without any real risk check.
   if(InpSimulateCircuitBreaker && XAU_SimulationAllowed())
   {
      XAU_RunCircuitBreakerTest();
      return;
   }

   // Check daily risk permission
   bool tradingAllowed = XAU_TradingAllowed();

   // TEMPORARY DEBUG
 // Print only when trading permission changes
static bool previousTradingAllowed = false;
static bool tradingStatusInitialized = false;

if(!tradingStatusInitialized ||
   tradingAllowed != previousTradingAllowed)
{
   Print("[MAIN EA DEBUG] Trading allowed: ",
         tradingAllowed ? "YES" : "NO");

   previousTradingAllowed = tradingAllowed;
   tradingStatusInitialized = true;
}

   // Stop if emergency lock is active
   if(XAU_RecoveryIsLocked())
      return;

   // Manage existing positions even if new entries are blocked
   XAU_TradeManagerOnTick(XAU_ActiveSymbol);

   // Session guard protection. Deliberately placed BEFORE every entry gate so
   // the pre-close buffer and the unexpected-closure handling keep running
   // after new entries have been denied by risk, TP recovery or this module.
   // It only ever closes positions owned by InpTradeSymbol + InpRiskMagicNumber.
   XAU_SessionGuardOnTick(XAU_ActiveSymbol);

   // Block new entries if daily risk permission is denied
   if(!tradingAllowed)
      return;

   // Block new entries while an EA position has no verified stop loss.
   // Position management above keeps retrying the recovery.
   if(XAU_TPEntriesBlocked())
      return;

   // Block new entries before a scheduled/actual market closure, outside a
   // published session, when the schedule is unknown, or when the quote is
   // stale or abnormally wide during reopening. This gate only removes
   // permission; management and protective closure ran above.
   if(XAU_SessionEntriesBlocked(XAU_ActiveSymbol))
      return;

   // Block new entries around high-impact USD news
   if(XAU_NewsIsProtectionActive(TimeTradeServer()))
      return;

   // Get scalping signal
   XAU_SCALP_SIGNAL signal =
      XAU_ScalpingGetSignal(XAU_ActiveSymbol);

   // Execute signal
   if(signal == XAU_SIGNAL_BUY)
   {
      Print("[MAIN EA] BUY signal received.");

      XAU_TradeOpenScalpSignal(
         XAU_ActiveSymbol,
         (int)signal
      );
   }
   else if(signal == XAU_SIGNAL_SELL)
   {
      Print("[MAIN EA] SELL signal received.");

      XAU_TradeOpenScalpSignal(
         XAU_ActiveSymbol,
         (int)signal
      );
   }
}


//+------------------------------------------------------------------+
//| Timer event                                                       |
//+------------------------------------------------------------------+

void OnTimer()
{
   // Circuit-breaker simulation mode
   // Circuit-breaker simulation mode. Restricted to the Strategy Tester or
   // a DEMO account for the same reason as in OnTick.
   if(InpSimulateCircuitBreaker && XAU_SimulationAllowed())
   {
      XAU_RunCircuitBreakerTest();
      return;
   }

   // Continue daily risk checks and reset monitoring.
   // No repeated trading-status or timezone logs here.
   XAU_TradingAllowed();

   // G1: while the emergency lock is active the risk controller owns every
   // position and XAU_EnforceRiskLock() may be liquidating right now. Running
   // break-even, trailing or the partial close here would compete with that
   // liquidation, so the timer path returns exactly like OnTick() does.
   if(XAU_RecoveryIsLocked())
      return;

   // G2: position management runs before the session guard, matching the
   // OnTick() order, so the same market state produces the same sequence.
   // This adds no entry logic: management only ever modifies or reduces.
   XAU_TradeManagerOnTick(XAU_ActiveSymbol);

   // Session guard on the timer path.
   // OnTick does not fire while the broker stops publishing quotes, which is
   // exactly the condition the guard must detect. The 5-second timer therefore
   // also drives the scheduled-buffer and unexpected-closure protection.
   // The guard never opens positions; it can only close EA-owned ones.
   XAU_SessionGuardOnTick(XAU_ActiveSymbol);
}
