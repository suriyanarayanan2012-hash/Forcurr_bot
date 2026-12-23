#ifndef XAU_NEWS_TRADING_ENGINE_PHASE1_MQH
#define XAU_NEWS_TRADING_ENGINE_PHASE1_MQH

#include <EAConfig.mqh>
#include <CalendarProvider_Phase1.mqh>

//+------------------------------------------------------------------+
//| News trading decisions                                           |
//+------------------------------------------------------------------+
enum XAU_NEWS_DECISION
{
   XAU_NEWS_SKIP = 0,
   XAU_NEWS_BUY  = 1,
   XAU_NEWS_SELL = -1
};

//+------------------------------------------------------------------+
//| Phase 1 test approval switch                                     |
//|                                                                  |
//| An enabled news protection with a 0/0 window removes the filter   |
//| without disabling the feature flag. That combination is rejected  |
//| at OnInit unless this switch is set explicitly. It exists only to |
//| allow an audited test run; it must stay false in production.      |
//+------------------------------------------------------------------+
input bool InpAllowZeroNewsWindowTest = false;

//+------------------------------------------------------------------+
//| News diagnostics gated by InpNewsDebugLogging                    |
//|                                                                  |
//| Only informational messages pass through this helper. Calendar   |
//| failures, blocked entries and configuration errors are printed    |
//| unconditionally, so turning debug logging off can never hide a    |
//| protection failure.                                              |
//+------------------------------------------------------------------+
void XAU_NewsLogDebug(const string message)
{
   if(!InpNewsDebugLogging)
      return;

   Print("[NEWS ENGINE] ", message);
}

//+------------------------------------------------------------------+
//| Validate the news protection configuration                       |
//|                                                                  |
//| Returns: true = the EA may start, false = inputs must be fixed.   |
//| Call from OnInit() and treat false as INIT_PARAMETERS_INCORRECT.  |
//+------------------------------------------------------------------+
bool XAU_NewsValidateConfiguration()
{
   // Range validation and diagnostics live in EAConfig.mqh.
   bool valid = XAU_ConfigValidateNewsProtectionInputs();

   // An enabled 0/0 window is inside the allowed numeric range but removes
   // the filter completely, so it is rejected unless explicitly approved
   // as a test configuration.
   if(InpEnableNewsProtection &&
      XAU_ConfigNewsBeforeMinutes() == 0 &&
      XAU_ConfigNewsAfterMinutes() == 0)
   {
      // The 0/0 exception is a test aid. It must never be reachable on a
      // live account, even when the approval input is enabled.
      bool testEnvironment =
         (MQLInfoInteger(MQL_TESTER) != 0) ||
         ((ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE) ==
          ACCOUNT_TRADE_MODE_DEMO);

      if(!InpAllowZeroNewsWindowTest)
      {
         Print("[NEWS ENGINE] CONFIGURATION ERROR: InpEnableNewsProtection=true",
               " with a 0/0 window. Set a positive window or enable",
               " InpAllowZeroNewsWindowTest for an approved test run.");

         valid = false;
      }
      else if(!testEnvironment)
      {
         Print("[NEWS ENGINE] CONFIGURATION ERROR: InpAllowZeroNewsWindowTest",
               " is only permitted on a DEMO account or in the Strategy Tester.",
               " Account trade mode=",
               (int)AccountInfoInteger(ACCOUNT_TRADE_MODE),
               " Tester=", (int)MQLInfoInteger(MQL_TESTER),
               ". The 0/0 news window is rejected.");

         valid = false;
      }
      else
      {
         Print("[NEWS ENGINE] WARNING: approved 0/0 news window test.",
               " News entry blocking is effectively disabled on this",
               " demo/test run.");
      }
   }

   if(!InpEnableNewsProtection)
   {
      XAU_NewsLogDebug("News protection disabled by input." +
                       " Daily risk, emergency lock and position management" +
                       " remain active.");
   }
   else
   {
      XAU_NewsLogDebug("Effective news window: " +
                       IntegerToString(XAU_ConfigNewsBeforeMinutes()) +
                       " min before / " +
                       IntegerToString(XAU_ConfigNewsAfterMinutes()) +
                       " min after high-impact USD events.");
   }

   return valid;
}

//+------------------------------------------------------------------+
//| Get news trading decision                                        |
//|                                                                  |
//| NOT WIRED: this function is retained as design intent only. It is |
//| never called by the EA, so no autonomous news trading takes place. |
//| Its actual-vs-forecast rule (actual > forecast => SELL gold) is    |
//| not valid for inverse indicators such as jobless claims or the    |
//| unemployment rate, and must not be wired up unmodified.            |
//+------------------------------------------------------------------+
XAU_NEWS_DECISION XAU_NewsGetDecision(
   const datetime currentTime)
{
   if(currentTime <= 0)
      return XAU_NEWS_SKIP;

   XAU_NEWS_EVENT events[];

   int beforeMinutes = XAU_ConfigNewsBeforeMinutes();
   int afterMinutes  = XAU_ConfigNewsAfterMinutes();

   datetime fromTime =
      currentTime - afterMinutes * 60;

   datetime toTime =
      currentTime + beforeMinutes * 60;

   int total = XAU_CalendarGetHighImpactEvents(
      fromTime,
      toTime,
      events
   );

   if(total <= 0)
      return XAU_NEWS_SKIP;

   int validSignals = 0;

   XAU_NEWS_DECISION finalDecision = XAU_NEWS_SKIP;

   for(int i = 0; i < total; i++)
   {
      long actual = events[i].actualValue;
      long forecast = events[i].forecastValue;

      // Do not trade before the event is released.
      if(events[i].eventTime > currentTime)
         continue;

      // Missing or zero values are treated as unclear.
      if(actual == 0 || forecast == 0)
         continue;

      if(actual == forecast)
         continue;

      XAU_NEWS_DECISION decision;

      // Stronger USD result can create downward pressure on Gold.
      if(actual > forecast)
         decision = XAU_NEWS_SELL;
      else
         decision = XAU_NEWS_BUY;

      // Conflicting news signals mean SKIP.
      if(validSignals > 0 && decision != finalDecision)
         return XAU_NEWS_SKIP;

      finalDecision = decision;
      validSignals++;
   }

   // No confirmed directional news signal.
   if(validSignals == 0)
      return XAU_NEWS_SKIP;

   return finalDecision;
}

//+------------------------------------------------------------------+
//| Check news protection with 60-second calendar cache              |
//|                                                                  |
//| Windows come from EAConfig.mqh accessors, so the configured        |
//| InpNewsBeforeMinutes / InpNewsAfterMinutes values are the single   |
//| source of truth. No hard-coded window remains in this file.        |
//+------------------------------------------------------------------+

bool XAU_NewsIsProtectionActive(const datetime currentTime)
{
   // Logging state: prevents repeated messages.
   static bool wasBlocked = false;
   static bool invalidTimeLogged = false;
   static datetime lastLoggedEventTime = 0;
   static string lastLoggedEventName = "";

   // Calendar availability is a protection state, not a per-minute event.
   static bool calendarFailureActive = false;
   static int  lastLoggedEventCount = -1;

   static datetime lastRefresh = 0;
   static XAU_NEWS_EVENT cachedEvents[];

   // Strategy Tester: live Economic Calendar is unavailable.
   static bool testerMessagePrinted = false;

   if(MQLInfoInteger(MQL_TESTER))
   {
      if(!testerMessagePrinted)
      {
         Print("[NEWS ENGINE] Strategy Tester detected. ",
               "Live calendar protection bypassed for this test.",
               " LIMITATION: calendar blocking cannot be proven in the",
               " tester; protection tests require a demo account in live",
               " trading.");

         testerMessagePrinted = true;
      }

      return false;
   }

   // News protection disabled: no news-based entry blocking. Daily loss
   // limit, emergency lock, recovery and position management are evaluated
   // independently and are deliberately not affected here.
   if(!XAU_ConfigNewsProtectionEnabled())
   {
      static bool disabledMessagePrinted = false;

      // Reset block tracking so a later re-enable logs a fresh transition.
      wasBlocked            = false;
      lastLoggedEventTime   = 0;
      lastLoggedEventName   = "";
      invalidTimeLogged     = false;
      calendarFailureActive = false;
      lastLoggedEventCount  = -1;
      lastRefresh           = 0;

      if(!disabledMessagePrinted)
      {
         Print("[NEWS ENGINE] News protection disabled",
               " (InpEnableNewsProtection=false).",
               " Only news-based entry blocking is off;",
               " daily loss limit, emergency lock and position management",
               " remain active.");

         disabledMessagePrinted = true;
      }

      return false;
   }

   int beforeMinutes = XAU_ConfigNewsBeforeMinutes();
   int afterMinutes  = XAU_ConfigNewsAfterMinutes();

   if(currentTime <= 0)
   {
      if(!invalidTimeLogged)
      {
         Print("[NEWS ENGINE] Invalid server time. New entries blocked.");
         invalidTimeLogged = true;
      }

      return true;
   }

   invalidTimeLogged = false;

   // Refresh calendar data every 60 seconds.
   if(lastRefresh == 0 || currentTime - lastRefresh >= 60)
   {
      datetime fromTime =
         currentTime - afterMinutes * 60;

      datetime toTime =
         currentTime +
         (beforeMinutes + 1) * 60;

      int total = XAU_CalendarGetHighImpactEvents(
         fromTime,
         toTime,
         cachedEvents
      );

      if(total < 0)
      {
         // A failed retrieval invalidates the cache: stale events must never
         // be evaluated after a failure.
         ArrayResize(cachedEvents, 0);

         // Retry on the normal 60-second cadence. calendarFailureActive keeps
         // every call between retries blocked.
         lastRefresh = currentTime;

         // Fail-closed, but reported as a state transition rather than a
         // silent block repeated every minute.
         if(!calendarFailureActive)
         {
            calendarFailureActive = true;

            Print("[NEWS ENGINE] CALENDAR UNAVAILABLE.",
                  " Fail-closed: new entries are blocked until the",
                  " economic calendar becomes reachable again.");
         }

         return true;
      }

      lastRefresh = currentTime;

      if(calendarFailureActive)
      {
         calendarFailureActive = false;

         Print("[NEWS ENGINE] Calendar recovered.",
               " News protection is being evaluated normally again.");
      }

      if(total != lastLoggedEventCount)
      {
         lastLoggedEventCount = total;

         XAU_NewsLogDebug("Calendar cache refreshed. Events: " +
                          IntegerToString(total));
      }
   }

   // Persistent calendar failure: every call must block until a scheduled
   // retry succeeds. Stale cached events are never evaluated in this state.
   if(calendarFailureActive)
      return true;

   // Check active news protection windows.
   for(int i = 0; i < ArraySize(cachedEvents); i++)
   {
      datetime eventTime = cachedEvents[i].eventTime;

      datetime protectionStart =
         eventTime - beforeMinutes * 60;

      datetime protectionEnd =
         eventTime + afterMinutes * 60;

      if(currentTime >= protectionStart &&
         currentTime <= protectionEnd)
      {
         string eventName = cachedEvents[i].eventName;

         // Log only once when a new event block starts.
         if(!wasBlocked ||
            lastLoggedEventTime != eventTime ||
            lastLoggedEventName != eventName)
         {
            Print("[NEWS ENGINE] Trading blocked. Event: ",
                  eventName,
                  " | Event time: ",
                  TimeToString(eventTime, TIME_DATE | TIME_MINUTES));
         }

         wasBlocked = true;
         lastLoggedEventTime = eventTime;
         lastLoggedEventName = eventName;

         return true;
      }
   }

   // Log once when news protection ends.
   if(wasBlocked)
   {
      XAU_NewsLogDebug("News protection ended. " +
                       "New entries are allowed if other filters pass.");

      wasBlocked = false;
      lastLoggedEventTime = 0;
      lastLoggedEventName = "";
   }

   return false;
}


//+------------------------------------------------------------------+
//| Initialize news trading engine                                   |
//+------------------------------------------------------------------+
bool XAU_NewsInitialize()
{
   Print("[NEWS ENGINE] Initializing...");

   if(!XAU_CalendarInitialize())
   {
      Print("[NEWS ENGINE] Calendar initialization failed.");
      return false;
   }

   Print("[NEWS ENGINE] Initialized successfully.");

   return true;
}

//+------------------------------------------------------------------+
//| Shutdown news trading engine                                     |
//+------------------------------------------------------------------+
void XAU_NewsShutdown()
{
   XAU_CalendarShutdown();

   Print("[NEWS ENGINE] Shutdown complete.");
}

#endif