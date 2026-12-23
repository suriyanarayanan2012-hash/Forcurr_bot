#ifndef XAUUSD_EA_CONFIG_MQH
#define XAUUSD_EA_CONFIG_MQH

// Daily risk settings
input string InpRiskSymbol = "XAUUSD";

input double InpDailyLossLimitPercent = 2.0;
input bool   InpAutoCapitalRisk       = true; // Auto-select Risk% & DailyLimit% from equity (false = manual)
input ulong  InpRiskMagicNumber = 27102026;
input int    InpBahrainUtcOffsetHours = 3;
input int    InpRiskDeviationPoints = 30;

// Emergency test mode - DEMO ACCOUNT ONLY
input bool InpTestEmergencyLock = false;
input bool InpClearTestEmergencyLock = false;

// Circuit breaker simulation
input bool   InpSimulateCircuitBreaker = false;
input double InpSimulationLossPercent = 2.10;

// Manual approval after a missed Bahrain daily reset
input bool InpAcknowledgeMissedDailyReset = false;

// Break-even settings
input int InpBreakEvenTriggerPoints = 450;
input int InpBreakEvenOffsetPoints  = 50;

// Trailing stop settings
input int InpTrailingStartPoints    = 500;
input int InpTrailingDistancePoints = 250;

// Partial close settings
input int    InpPartialCloseTriggerPoints = 700;
input double InpPartialClosePercent       = 50.0;

// TP Manager demo testing
input bool   InpEnableTPDemoOrder = false;
input double InpTPDemoVolume = 0.02;
input int InpTPDemoStopPoints = 1200;
input int InpTPDemoTargetPoints = 1500;
input int InpTPDemoMaxSpreadPoints = 500;

// News protection settings
// Phase 1 scope: news-based ENTRY BLOCKING only.
// This switch must never disable daily loss protection, the emergency lock,
// recovery logic or any other safety control. It only gates the news filter.
input bool InpEnableNewsProtection = true;
input int  InpNewsBeforeMinutes = 15;
input int  InpNewsAfterMinutes = 10;
input bool InpNewsDebugLogging = true;

// Market session protection settings (SessionGuard.mqh)
// Phase 1 scope: session-aware ENTRY BLOCKING plus protective closure of
// positions owned by this EA. This switch must never disable the daily loss
// limit, the emergency lock, the recovery logic or any other safety control.
// InpSessionReopenMaxSpreadPoints is deliberately independent of
// InpScalpMaxSpreadPoints: the scalp limit gates ordinary entries, while the
// reopening threshold gates entries and protective decisions during the
// post-session reopening window, where the observed spread dislocation is far
// larger than the normal trading range.
input bool InpEnableSessionProtection = true;
input int  InpSessionEntryCutoffMinutes = 30;
input int  InpSessionCloseBufferMinutes = 15;
input int  InpSessionWeekendCloseBufferMinutes = 30;
input int  InpSessionReopenConfirmSeconds = 120;
input int  InpSessionReopenMaxSpreadPoints = 150;
input int  InpSessionTickMaxAgeSeconds = 60;
input int  InpSessionNoTickWarnSeconds = 300;
input int  InpSessionCacheSeconds = 60;

// Controlled retry policy for protective closure submissions.
// SessionGuard.mqh requires these two bounds: without them a failed close
// would either be resubmitted every tick or abandoned after one attempt.
input int  InpSessionCloseRetrySeconds = 30;
input int  InpSessionCloseMaxAttempts = 3;

// News window defaults and validation limits.
// The defaults preserve the required Phase 1 behaviour:
// 15 minutes before and 10 minutes after high-impact USD events.
#define XAU_CONFIG_NEWS_BEFORE_DEFAULT 15
#define XAU_CONFIG_NEWS_AFTER_DEFAULT  10
#define XAU_CONFIG_NEWS_WINDOW_MAX     1440

//+------------------------------------------------------------------+
//| News diagnostic logging                                          |
//| Gates informational news messages only. Errors and safety         |
//| warnings are never routed through this helper, so enabling or     |
//| disabling InpNewsDebugLogging cannot hide a protection failure.   |
//+------------------------------------------------------------------+
void XAU_ConfigNewsLog(const string message)
{
   if(!InpNewsDebugLogging)
      return;

   Print("[CONFIG NEWS] ", message);
}

//+------------------------------------------------------------------+
//| Validate news protection inputs                                  |
//| Returns: true = both windows usable, false = invalid input found. |
//| Invalid values are always reported regardless of                   |
//| InpNewsDebugLogging, because they affect a safety filter.         |
//| Intended use: call from OnInit() and treat false as               |
//| INIT_PARAMETERS_INCORRECT; runtime reads must use the effective   |
//| accessors below so an invalid value cannot create an inverted or  |
//| empty protection window.                                          |
//+------------------------------------------------------------------+
bool XAU_ConfigValidateNewsProtectionInputs()
{
   bool valid = true;

   if(InpNewsBeforeMinutes < 0)
   {
      Print("[CONFIG ERROR] InpNewsBeforeMinutes=",
            InpNewsBeforeMinutes,
            " is negative. Effective value falls back to ",
            XAU_CONFIG_NEWS_BEFORE_DEFAULT,
            " minutes.");

      valid = false;
   }
   else if(InpNewsBeforeMinutes > XAU_CONFIG_NEWS_WINDOW_MAX)
   {
      Print("[CONFIG ERROR] InpNewsBeforeMinutes=",
            InpNewsBeforeMinutes,
            " exceeds ", XAU_CONFIG_NEWS_WINDOW_MAX,
            " minutes. Effective value falls back to ",
            XAU_CONFIG_NEWS_BEFORE_DEFAULT,
            " minutes.");

      valid = false;
   }

   if(InpNewsAfterMinutes < 0)
   {
      Print("[CONFIG ERROR] InpNewsAfterMinutes=",
            InpNewsAfterMinutes,
            " is negative. Effective value falls back to ",
            XAU_CONFIG_NEWS_AFTER_DEFAULT,
            " minutes.");

      valid = false;
   }
   else if(InpNewsAfterMinutes > XAU_CONFIG_NEWS_WINDOW_MAX)
   {
      Print("[CONFIG ERROR] InpNewsAfterMinutes=",
            InpNewsAfterMinutes,
            " exceeds ", XAU_CONFIG_NEWS_WINDOW_MAX,
            " minutes. Effective value falls back to ",
            XAU_CONFIG_NEWS_AFTER_DEFAULT,
            " minutes.");

      valid = false;
   }

   // A 0/0 window is legal but silently removes the filter; warn instead of
   // failing so the operator is told without breaking an intentional test.
   if(InpEnableNewsProtection &&
      InpNewsBeforeMinutes == 0 &&
      InpNewsAfterMinutes == 0)
   {
      Print("[CONFIG WARNING] InpNewsBeforeMinutes=0 and InpNewsAfterMinutes=0.",
            " News protection is enabled but no protection window exists.",
            " Entries will not be blocked around high-impact USD events.");
   }
   else if(valid)
   {
      XAU_ConfigNewsLog("News protection window: " +
                        IntegerToString(InpNewsBeforeMinutes) +
                        " min before / " +
                        IntegerToString(InpNewsAfterMinutes) +
                        " min after high-impact USD events.");
   }

   if(InpEnableNewsProtection)
      XAU_ConfigNewsLog("News protection enabled.");
   else
      XAU_ConfigNewsLog("News protection disabled by input." +
                        " Daily loss limit, emergency lock and other" +
                        " safety controls remain active.");

   return valid;
}

//+------------------------------------------------------------------+
//| Effective news protection windows                                |
//| Runtime consumers must read these helpers, not the raw inputs, so |
//| an invalid value can never produce an inverted or empty window.   |
//+------------------------------------------------------------------+
int XAU_ConfigNewsBeforeMinutes()
{
   if(InpNewsBeforeMinutes < 0 ||
      InpNewsBeforeMinutes > XAU_CONFIG_NEWS_WINDOW_MAX)
      return XAU_CONFIG_NEWS_BEFORE_DEFAULT;

   return InpNewsBeforeMinutes;
}

int XAU_ConfigNewsAfterMinutes()
{
   if(InpNewsAfterMinutes < 0 ||
      InpNewsAfterMinutes > XAU_CONFIG_NEWS_WINDOW_MAX)
      return XAU_CONFIG_NEWS_AFTER_DEFAULT;

   return InpNewsAfterMinutes;
}

bool XAU_ConfigNewsProtectionEnabled()
{
   return InpEnableNewsProtection;
}

//+------------------------------------------------------------------+
//| Automatic Capital-Based Risk & Daily Limit Selector              |
//| Resolves effective risk% and daily loss limit% from account      |
//| equity at initialization. Never forces trades below $100.        |
//+------------------------------------------------------------------+
double XAU_EffectiveRiskPercent           = 0.55;
double XAU_EffectiveDailyLossLimitPercent = 2.0;
bool   XAU_AutoCapitalRiskResolved        = false;

void XAU_ResolveAutoCapitalRisk(const double equity,
                                const double manualRiskPercent)
{
   double safeManualRisk  = (manualRiskPercent > 0.0) ? manualRiskPercent : 0.55;
   double safeManualDaily = (InpDailyLossLimitPercent > 0.0) ? InpDailyLossLimitPercent : 2.0;

   if(!InpAutoCapitalRisk)
   {
      XAU_EffectiveRiskPercent           = safeManualRisk;
      XAU_EffectiveDailyLossLimitPercent = safeManualDaily;
      XAU_AutoCapitalRiskResolved        = true;

      Print("[AUTO CAPITAL RISK] Disabled (manual mode). Equity=",
            DoubleToString(equity, 2),
            " | Risk=", DoubleToString(XAU_EffectiveRiskPercent, 2), "%",
            " | DailyLimit=", DoubleToString(XAU_EffectiveDailyLossLimitPercent, 2), "%");
      return;
   }

   string tierLabel = "SAFE_DEFAULT";

   if(equity >= 1820.0)
   {
      // Standard $2,000+ OR Cent USC $20+ (2,000+ USC)
      XAU_EffectiveRiskPercent           = 0.55;
      XAU_EffectiveDailyLossLimitPercent = 2.0;
      tierLabel = "STANDARD_2000+_OR_CENT_20+";
   }
   else if(equity >= 1000.0)
   {
      XAU_EffectiveRiskPercent           = 1.05;
      XAU_EffectiveDailyLossLimitPercent = 3.0;
      tierLabel = "STANDARD_1000_MODERATE";
   }
   else if(equity >= 500.0)
   {
      XAU_EffectiveRiskPercent           = 2.10;
      XAU_EffectiveDailyLossLimitPercent = 5.0;
      tierLabel = "STANDARD_500_HIGH_RISK";
   }
   else if(equity >= 200.0)
   {
      XAU_EffectiveRiskPercent           = 5.10;
      XAU_EffectiveDailyLossLimitPercent = 12.0;
      tierLabel = "STANDARD_200_HIGH_RISK";
   }
   else if(equity >= 100.0)
   {
      XAU_EffectiveRiskPercent           = 10.50;
      XAU_EffectiveDailyLossLimitPercent = 15.0;
      tierLabel = "STANDARD_100_HIGH_RISK";
   }
   else
   {
      // Below $100 standard: never force 0.01 lot (margin/blow-up protection).
      XAU_EffectiveRiskPercent           = 0.55;
      XAU_EffectiveDailyLossLimitPercent = 2.0;
      tierLabel = "BELOW_100_PROTECTED_SKIP";
   }

   XAU_AutoCapitalRiskResolved = true;

   Print("[AUTO CAPITAL RISK] Enabled. Equity=", DoubleToString(equity, 2),
         " | Tier=", tierLabel,
         " | EffectiveRisk=", DoubleToString(XAU_EffectiveRiskPercent, 2), "%",
         " | EffectiveDailyLimit=", DoubleToString(XAU_EffectiveDailyLossLimitPercent, 2), "%");

   if(equity >= 100.0 && equity < 1000.0)
   {
      Print("[AUTO CAPITAL RISK] WARNING: Small standard equity detected.",
            " A single 1000-pt SL at 0.01 lot risks $10.00.",
            " Cent Account (USC) is strongly recommended for lower drawdown.");
   }
   else if(equity < 100.0)
   {
      Print("[AUTO CAPITAL RISK] WARNING: Equity is below $100.00.",
            " Standard XAUUSD 0.01 lot trades are safely blocked.",
            " Deposit $100+ or use a Cent Account (USC).");
   }
}

double XAU_GetEffectiveRiskPercent(const double manualRiskPercent)
{
   if(!XAU_AutoCapitalRiskResolved)
      XAU_ResolveAutoCapitalRisk(AccountInfoDouble(ACCOUNT_EQUITY), manualRiskPercent);

   return XAU_EffectiveRiskPercent;
}

double XAU_GetEffectiveDailyLossLimitPercent()
{
   if(!XAU_AutoCapitalRiskResolved)
      XAU_ResolveAutoCapitalRisk(AccountInfoDouble(ACCOUNT_EQUITY), 0.55);

   return XAU_EffectiveDailyLossLimitPercent;
}

//+------------------------------------------------------------------+
//| Multi-Broker Auto Symbol & Digit Scaling Helpers                 |
//| - Automatically binds to chart _Symbol when attaching on a       |
//|   broker with a Gold suffix (XAUUSDc, XAUUSDm, GOLD, XAUUSD.pro).|
//| - Scales point-based inputs by 10x on 3-digit brokers (0.001)    |
//|   so SL=1000 / TP=1500 / BE=450 always represent the exact same  |
//|   dollar distance ($10 / $15 / $4.50) as on 2-digit brokers.     |
//+------------------------------------------------------------------+
string XAU_ActiveTradeSymbol = "";

string XAU_ResolveActiveSymbol(const string inputTradeSymbol)
{
   string chartUpper = _Symbol;
   StringToUpper(chartUpper);

   string chosen = inputTradeSymbol;
   StringTrimLeft(chosen);
   StringTrimRight(chosen);

   bool chartIsGold = (StringFind(chartUpper, "XAU") >= 0 ||
                       StringFind(chartUpper, "GOLD") >= 0);

   if(chosen == "")
   {
      chosen = _Symbol;
   }
   else if(chosen == "XAUUSD" && _Symbol != "XAUUSD" && chartIsGold)
   {
      // User attached with default input onto a suffixed Gold symbol (e.g. XAUUSDc / XAUUSDm / GOLD).
      chosen = _Symbol;
   }
   else if(!SymbolSelect(chosen, true))
   {
      Print("[AUTO SYMBOL] Configured symbol '", chosen,
            "' unavailable on this broker. Falling back to chart symbol '",
            _Symbol, "'.");
      chosen = _Symbol;
   }

   XAU_ActiveTradeSymbol = chosen;

   if(chosen != inputTradeSymbol)
   {
      Print("[AUTO SYMBOL] Bound automatically to chart symbol: ", chosen,
            " (input was '", inputTradeSymbol, "').");
   }

   return chosen;
}

double XAU_PointScale(const string symbol)
{
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
   if(digits == 3)
      return 10.0;
   return 1.0;
}

double XAU_ScaledPoints(const string symbol, const double points)
{
   return points * XAU_PointScale(symbol);
}

#endif