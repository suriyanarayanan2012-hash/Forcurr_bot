
#ifndef XAUUSD_SCALPING_ENGINE_MQH
#define XAUUSD_SCALPING_ENGINE_MQH

#include <EAConfig.mqh>

//==================================================
// STRATEGY SETTINGS
//==================================================

input ENUM_TIMEFRAMES InpScalpEntryTimeframe  = PERIOD_M1;
input ENUM_TIMEFRAMES InpScalpTrendTimeframe1 = PERIOD_M15;
input ENUM_TIMEFRAMES InpScalpTrendTimeframe2 = PERIOD_H1;

input int    InpScalpFastEMA      = 50;
input int    InpScalpSlowEMA      = 200;

input int    InpScalpBBPeriod     = 20;
input double InpScalpBBDeviation = 2.0;

input int    InpScalpRSIPeriod    = 14;
input double InpScalpRSIBuyLevel  = 30.0;
input double InpScalpRSISellLevel = 70.0;

// v1.32 validated entry filters (3-year out-of-sample verified).
// Set StrongTrendGate=false, TradingHours=false, MinM15AtrPercent=0.0,
// RequireMomentumConfirm=false to revert to raw v1.30 behaviour.
input bool   InpV1UseStrongTrendGate     = true;  // Block RANGING/WEAK/CONFLICTING via XAU_ScalpTrendClassify
input bool   InpV1UseTradingHours        = true;  // Restrict entries to active server hours
input int    InpV1StartHour              = 8;     // Server time start hour (inclusive, skips Asia & London open)
input int    InpV1EndHour                = 22;    // Server time end hour (exclusive, stops before rollover)
input double InpV1MinM15AtrPercent       = 0.15;  // Min M15 ATR as % of price (0.0 disables dead-market floor)
input bool   InpV1RequireMomentumConfirm = false; // Optional reversal candle + close > prev close

//==================================================
// SIGNAL ENUM
//==================================================

enum XAU_SCALP_SIGNAL
{
   XAU_SIGNAL_NONE = 0,
   XAU_SIGNAL_BUY  = 1,
   XAU_SIGNAL_SELL = -1
};

//==================================================
// INDICATOR HANDLES
//==================================================

int XAU_ScalpBBHandle  = INVALID_HANDLE;
int XAU_ScalpRSIHandle = INVALID_HANDLE;

int XAU_ScalpM15FastEMA = INVALID_HANDLE;
int XAU_ScalpM15SlowEMA = INVALID_HANDLE;

int XAU_ScalpH1FastEMA = INVALID_HANDLE;
int XAU_ScalpH1SlowEMA = INVALID_HANDLE;

// ATR14 on the trend timeframes, used only by the trend measurement engine.
int XAU_ScalpM15ATR = INVALID_HANDLE;
int XAU_ScalpH1ATR = INVALID_HANDLE;

datetime XAU_ScalpLastBarTime = 0;

//==================================================
// SIGNAL STATISTICS
//==================================================

ulong XAU_ScalpEvaluatedCandles = 0;
ulong XAU_ScalpTrendRejected = 0;
ulong XAU_ScalpBBRejected = 0;
ulong XAU_ScalpRSIRejected = 0;

// Side-specific rejection counters for clearer diagnostics.
ulong XAU_ScalpBuyBBRejected = 0;
ulong XAU_ScalpSellBBRejected = 0;
ulong XAU_ScalpBuyRSIRejected = 0;
ulong XAU_ScalpSellRSIRejected = 0;

ulong XAU_ScalpBuySignals = 0;
ulong XAU_ScalpSellSignals = 0;

bool XAU_ScalpStatsPrinted = false;
ulong XAU_ScalpLastLiveStatsAt = 0;

//==================================================
// FUNCTION DECLARATIONS
//==================================================

void XAU_ScalpingShutdown();

void XAU_ScalpingPrintStatistics();

void XAU_ScalpingPrintLiveStatistics();

bool XAU_ScalpReadValue(
   const int handle,
   const int buffer,
   const int shift,
   const int period,
   const ENUM_TIMEFRAMES timeframe,
   const string kind,
   double &value
);

bool XAU_ScalpGetTrend(int &trend);

//==================================================
// INDICATOR WARM-UP
//
// An indicator buffer is filled from the oldest bar the terminal holds, so
// an early EMA value is dominated by that seed bar. Its weight after n bars
// is (1 - 2/(period+1))^n: three periods leave less than 0.3%, and that is
// the depth required before a value may be traded on.
//
// Warm-up suppresses new entries only. Position management, break-even,
// trailing, partial close and the risk controller never read this engine
// and are therefore unaffected.
//==================================================

#define XAU_SCALP_WARMUP_MULTIPLIER 3
#define XAU_SCALP_WARMUP_LOG_SECONDS 60

// Bound during initialization: every readiness check depends on it.
string XAU_ScalpSymbol = "";

enum XAU_SCALP_WARM_GROUP
{
   XAU_SCALP_GROUP_M1  = 0,
   XAU_SCALP_GROUP_M15 = 1,
   XAU_SCALP_GROUP_H1  = 2
};

// Transition flags: readiness is reported once per group, not per tick.
bool XAU_ScalpWarmReady[3];

//+------------------------------------------------------------------+
//| History bars an indicator needs before its values are usable     |
//|                                                                  |
//| EMA50 -> 150, EMA200 -> 600, BB20 -> 60, RSI14 -> 42 bars.        |
//+------------------------------------------------------------------+
int XAU_ScalpWarmupBars(const int period)
{
   if(period <= 0)
      return 0;

   return (period * XAU_SCALP_WARMUP_MULTIPLIER);
}

//+------------------------------------------------------------------+
//| Throttled warm-up diagnostic                                     |
//|                                                                  |
//| The check runs on every pass while a series is still loading, so   |
//| the same indicator is reported at most once a minute.             |
//+------------------------------------------------------------------+
void XAU_ScalpLogWarmup(const ENUM_TIMEFRAMES timeframe, const string kind,
                        const int period, const int available,
                        const int required, const string reason)
{
   string label = EnumToString(timeframe) + " " + kind +
                  IntegerToString(period);

   static string   lastLabel = "";
   static datetime lastLogAt = 0;

   datetime now = TimeCurrent();

   if(label == lastLabel && lastLogAt > 0 && now >= lastLogAt &&
      (now - lastLogAt) < XAU_SCALP_WARMUP_LOG_SECONDS)
      return;

   lastLabel = label;
   lastLogAt = now;

   if(reason != "")
   {
      Print("[SCALPING] Warm-up: ", label, " not ready: ", reason);

      return;
   }

   Print("[SCALPING] Warm-up: ", label, " ", available, "/", required,
         " bars");
}

//+------------------------------------------------------------------+
//| Indicator readiness                                              |
//|                                                                  |
//| A created handle proves nothing about data. Five conditions must   |
//| hold before a buffer value may be read:                           |
//|   1. the handle is valid,                                        |
//|   2. the series is synchronized with the server,                  |
//|   3. the series holds enough bars,                                |
//|   4. the oldest required bar carries a real timestamp,            |
//|   5. BarsCalculated() reached the same depth.                     |
//|                                                                  |
//| Series indexing: shift counts back from the forming bar, so the    |
//| evaluated bar is shift and the oldest bar that must exist is       |
//| shift + warmup. The series needs shift + warmup + 1 bars in total, |
//| which leaves exactly warmup bars older than the evaluated one.     |
//+------------------------------------------------------------------+
bool XAU_ScalpDataReady(const int handle, const ENUM_TIMEFRAMES timeframe,
                        const int period, const int shift,
                        const string kind)
{
   if(handle == INVALID_HANDLE)
      return false;

   if(XAU_ScalpSymbol == "")
      return false;

   int warmupBars = XAU_ScalpWarmupBars(period);

   if(warmupBars <= 0 || shift < 0)
      return false;

   // shift newer bars + the evaluated bar + the warm-up depth behind it.
   int requiredBars = shift + warmupBars + 1;

   // A partially built series describes data that is still changing.
   long synchronized = 0;

   if(!SeriesInfoInteger(XAU_ScalpSymbol, timeframe, SERIES_SYNCHRONIZED,
                         synchronized) || synchronized == 0)
   {
      XAU_ScalpLogWarmup(timeframe, kind, period, 0, requiredBars,
                         "series is not synchronized");

      return false;
   }

   int seriesBars = Bars(XAU_ScalpSymbol, timeframe);
   int calculated = BarsCalculated(handle);
   int available  = seriesBars;

   if(calculated >= 0 && calculated < available)
      available = calculated;

   if(available < 0)
      available = 0;

   if(seriesBars < requiredBars)
   {
      XAU_ScalpLogWarmup(timeframe, kind, period, available, requiredBars,
                         "");

      return false;
   }

   // Depth must exist as real bars, not merely as a count.
   if(iTime(XAU_ScalpSymbol, timeframe, shift + warmupBars) <= 0)
   {
      XAU_ScalpLogWarmup(timeframe, kind, period, available, requiredBars,
                         "history is still downloading");

      return false;
   }

   if(calculated < requiredBars)
   {
      XAU_ScalpLogWarmup(timeframe, kind, period, available, requiredBars,
                         "");

      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Report a timeframe that finished warming up                      |
//+------------------------------------------------------------------+
void XAU_ScalpMarkWarm(const XAU_SCALP_WARM_GROUP group,
                       const ENUM_TIMEFRAMES timeframe)
{
   int index = (int)group;

   if(index < 0 || index >= 3)
      return;

   if(XAU_ScalpWarmReady[index])
      return;

   XAU_ScalpWarmReady[index] = true;

   Print("[SCALPING] Warm-up complete: ", EnumToString(timeframe),
         " indicators are ready.");
}

// Volatility gate: entry permission only; management is never gated.
//==================================================
// VOLATILITY REGIME
//
// The M1 Bollinger width is the only volatility measure this engine needs:
// the handle already exists for the entry logic, so the gate adds no
// indicator and no new input.
//
//   currentWidth = upper(shift 1) - lower(shift 1)
//   ratio        = currentWidth / median(width of shifts 2..101)
//
// The median excludes the evaluated candle and needs all 100 samples. An
// incomplete or invalid sample classifies as UNKNOWN. Only NORMAL may open
// a trade; position management never reads this section.
//==================================================

#define XAU_SCALP_VOL_BASELINE_BARS 100
#define XAU_SCALP_VOL_LOW_RATIO     0.60
#define XAU_SCALP_VOL_HIGH_RATIO    2.00

// Initial engineering thresholds, not performance-validated settings.
enum XAU_REGIME_VOL_STATE
{
   XAU_REGIME_VOL_LOW     = 0,
   XAU_REGIME_VOL_NORMAL  = 1,
   XAU_REGIME_VOL_HIGH    = 2,
   XAU_REGIME_VOL_UNKNOWN = 3
};

// A classification is valid only for the completed bar it measured.
XAU_REGIME_VOL_STATE XAU_ScalpVolState = XAU_REGIME_VOL_UNKNOWN;

// 04B-3H analytics only: the ratio the last volatility classification used.
// Published with the signal context; it never feeds a trading decision.
double   XAU_ScalpVolRatio = 0.0;
datetime XAU_ScalpVolBarTime = 0;
bool     XAU_ScalpVolLogged = false;

ulong XAU_ScalpVolatilityRejected = 0;

string XAU_ScalpVolatilityName(const XAU_REGIME_VOL_STATE state)
{
   switch(state)
   {
      case XAU_REGIME_VOL_LOW:
         return "LOW";

      case XAU_REGIME_VOL_NORMAL:
         return "NORMAL";

      case XAU_REGIME_VOL_HIGH:
         return "HIGH";
   }

   return "UNKNOWN";
}






















//+------------------------------------------------------------------+
//| Store one classification and log state transitions only          |
//+------------------------------------------------------------------+
void XAU_ScalpSetVolatilityState(const XAU_REGIME_VOL_STATE state,
                                 const double width, const double median,
                                 const double ratio, const string reason)
{
   bool transition = (!XAU_ScalpVolLogged || state != XAU_ScalpVolState);

   XAU_ScalpVolState = state;
   XAU_ScalpVolRatio = ratio;

   if(!transition)
      return;

   XAU_ScalpVolLogged = true;

   if(state == XAU_REGIME_VOL_UNKNOWN)
   {
      Print("[SCALPING] Volatility: UNKNOWN not ready: ", reason);

      return;
   }

   int digits = (int)SymbolInfoInteger(XAU_ScalpSymbol, SYMBOL_DIGITS);

   if(digits <= 0)
      digits = 2;

   Print("[SCALPING] Volatility: ", XAU_ScalpVolatilityName(state),
         " | Width=", DoubleToString(width, digits),
         " | Median=", DoubleToString(median, digits),
         " | Ratio=", DoubleToString(ratio, 2));
}

//+------------------------------------------------------------------+
//| Classify M1 volatility, refreshed once per completed M1 bar       |
//|                                                                  |
//| The cache is keyed on the completed bar's time, so the median is   |
//| never rebuilt inside the same bar and a previous bar's NORMAL      |
//| value can never authorise an entry on the current one.             |
//+------------------------------------------------------------------+
XAU_REGIME_VOL_STATE XAU_ScalpVolatilityState(const datetime expectedBarTime)
{
   if(expectedBarTime <= 0)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "expected signal candle time is invalid");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   datetime completedBarTime = iTime(XAU_ScalpSymbol,
                                     InpScalpEntryTimeframe, 1);

   if(completedBarTime <= 0)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "completed M1 bar time is unavailable");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // The gate must describe the candle the signal already evaluated, not a
   // newer one that appeared while the signal was being prepared.
   if(completedBarTime != expectedBarTime)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "M1 bar moved away from the expected candle");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // One evaluation per expected signal candle; the cache covers it.
   if(expectedBarTime == XAU_ScalpVolBarTime)
      return XAU_ScalpVolState;

   // The key is the expected timestamp, so a cached NORMAL always belongs
   // to the candle being evaluated and never to a neighbouring one.
   XAU_ScalpVolBarTime = expectedBarTime;

   if(XAU_ScalpBBHandle == INVALID_HANDLE)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "Bollinger handle is not valid");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   if(XAU_ScalpSymbol == "")
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "symbol is not bound");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // The baseline is read from history, so a partially built series is
   // unusable rather than a valid sample.
   long synchronized = 0;

   if(!SeriesInfoInteger(XAU_ScalpSymbol, InpScalpEntryTimeframe,
                         SERIES_SYNCHRONIZED, synchronized) ||
      synchronized == 0)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "M1 series is not synchronized");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // Forming bar + evaluated bar at shift 1 + 100 baseline bars behind it.
   // This depth is independent of the BB20 warm-up requirement.
   const int requiredBars = 2 + XAU_SCALP_VOL_BASELINE_BARS;
   int seriesBars = Bars(XAU_ScalpSymbol, InpScalpEntryTimeframe);
   int calculated = BarsCalculated(XAU_ScalpBBHandle);

   if(seriesBars < requiredBars)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "M1 history depth " +
                                  IntegerToString(seriesBars) + "/" +
                                  IntegerToString(requiredBars) + " bars");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   if(calculated < requiredBars)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "Bollinger depth " +
                                  IntegerToString(calculated) + "/" +
                                  IntegerToString(requiredBars) + " bars");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   double currentUpper[1];
   double currentLower[1];

   if(CopyBuffer(XAU_ScalpBBHandle, 1, 1, 1, currentUpper) != 1 ||
      CopyBuffer(XAU_ScalpBBHandle, 2, 1, 1, currentLower) != 1)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "current band values are unavailable");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   double currentWidth = currentUpper[0] - currentLower[0];

   if(currentUpper[0] == EMPTY_VALUE || currentLower[0] == EMPTY_VALUE ||
      !MathIsValidNumber(currentWidth) || currentWidth <= 0.0)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "current band width is not usable");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // Baseline: the 100 completed bars before the evaluated candle, so
   // start_pos 2 skips the evaluated bar at shift 1.
   double upper[];
   double lower[];

   if(CopyBuffer(XAU_ScalpBBHandle, 1, 2, XAU_SCALP_VOL_BASELINE_BARS,
                 upper) != XAU_SCALP_VOL_BASELINE_BARS)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "baseline upper bands are incomplete");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   if(CopyBuffer(XAU_ScalpBBHandle, 2, 2, XAU_SCALP_VOL_BASELINE_BARS,
                 lower) != XAU_SCALP_VOL_BASELINE_BARS)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "baseline lower bands are incomplete");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // A bar that completed while the bands were being copied would mix two
   // candles in one measurement, so the timestamp is re-checked here.
   if(iTime(XAU_ScalpSymbol, InpScalpEntryTimeframe, 1) != expectedBarTime)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "bar completed during volatility evaluation");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // Both buffers are copied with identical start_pos and count, so index i
   // always belongs to the same bar in both arrays. CopyBuffer fills a
   // non-series array oldest-first and a series array newest-first; the
   // upper/lower pairing is unaffected either way, and the median does not
   // depend on the order of the samples.
   double widths[];

   if(ArrayResize(widths, XAU_SCALP_VOL_BASELINE_BARS) !=
      XAU_SCALP_VOL_BASELINE_BARS)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "baseline buffer allocation failed");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   for(int i = 0; i < XAU_SCALP_VOL_BASELINE_BARS; i++)
   {
      double width = upper[i] - lower[i];

      if(upper[i] == EMPTY_VALUE || lower[i] == EMPTY_VALUE ||
         !MathIsValidNumber(upper[i]) || !MathIsValidNumber(lower[i]) ||
         !MathIsValidNumber(width) || width <= 0.0)
      {
         XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                     "baseline sample " + IntegerToString(i) +
                                     " is not usable");

         return XAU_REGIME_VOL_UNKNOWN;
      }

      widths[i] = width;
   }

   if(!ArraySort(widths))
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "baseline sorting failed");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   // 100 samples: the median is the mean of the two middle widths.
   int middle = XAU_SCALP_VOL_BASELINE_BARS / 2;
   double median = (widths[middle - 1] + widths[middle]) / 2.0;

   if(!MathIsValidNumber(median) || median <= 0.0)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "historical median width is not usable");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   double ratio = currentWidth / median;

   if(!MathIsValidNumber(ratio) || ratio <= 0.0)
   {
      XAU_ScalpSetVolatilityState(XAU_REGIME_VOL_UNKNOWN, 0.0, 0.0, 0.0,
                                  "volatility ratio is not usable");

      return XAU_REGIME_VOL_UNKNOWN;
   }

   XAU_REGIME_VOL_STATE state = XAU_REGIME_VOL_NORMAL;

   if(ratio < XAU_SCALP_VOL_LOW_RATIO)
      state = XAU_REGIME_VOL_LOW;
   else if(ratio > XAU_SCALP_VOL_HIGH_RATIO)
      state = XAU_REGIME_VOL_HIGH;

   XAU_ScalpSetVolatilityState(state, currentWidth, median, ratio, "");

   return state;
}

//==================================================
// TREND STRENGTH MEASUREMENT (DIAGNOSTIC ONLY)
//
// The entry filter still uses the EMA50/EMA200 alignment produced by
// XAU_ScalpGetTrend(). This section measures how strong that alignment is so
// the classification can be logged and studied before it is ever allowed to
// block a trade.
//
// Two dimensions are normalised per timeframe with that timeframe's own ATR14:
//
//   SeparationATR = (EMA50 - EMA200) / ATR14
//   SlopeATR      = (EMA200[1] - EMA200[1+N]) / (N * ATR14[1])
//
// Every value is read at shift 1, so only completed bars are used. The slope
// window spans five hours on both timeframes: 20 M15 bars and 5 H1 bars.
//
// Nothing here changes a BUY/SELL decision, and position management never
// reads this section.
//==================================================

#define XAU_TREND_ATR_PERIOD       14

#define XAU_TREND_M15_SLOPE_BARS   20
#define XAU_TREND_H1_SLOPE_BARS    5

// Experimental engineering constants. Not validated settings: each one must
// be calibrated against historical separationATR and slope distributions
// before any of them is allowed to suppress a trade.
#define XAU_TREND_M15_FLAT_SEP     0.25
#define XAU_TREND_M15_STRONG_SEP   0.60
#define XAU_TREND_H1_FLAT_SEP      0.25
#define XAU_TREND_H1_STRONG_SEP    0.80

#define XAU_TREND_STRONG_SLOPE_MIN 0.02
#define XAU_TREND_FLAT_SLOPE       0.01

enum XAU_REGIME_TREND_STATE
{
   XAU_REGIME_TREND_STRONG_BULLISH = 0,
   XAU_REGIME_TREND_STRONG_BEARISH = 1,
   XAU_REGIME_TREND_RANGING        = 2,
   XAU_REGIME_TREND_WEAK           = 3,
   XAU_REGIME_TREND_CONFLICTING    = 4,
   XAU_REGIME_TREND_UNKNOWN        = 5
};

#define XAU_TREND_STATE_COUNT 6

// Latest classification and the measurements behind it. Diagnostic only.
XAU_REGIME_TREND_STATE XAU_ScalpTrendState = XAU_REGIME_TREND_UNKNOWN;
datetime XAU_ScalpTrendBarTime = 0;

// Classification counting bookkeeping. One completed M15 bar contributes
// exactly one entry, so a bar retried on later M1 candles cannot be counted
// twice, and a later success on that bar moves the entry instead of adding.
datetime XAU_ScalpTrendEvalBarTime = 0;
datetime XAU_ScalpTrendUnknownBarTime = 0;
datetime XAU_ScalpTrendClassifiedBarTime = 0;
bool     XAU_ScalpTrendLogged = false;
int      XAU_ScalpTrendDirection = 0;

double XAU_ScalpTrendM15Sep = 0.0;
double XAU_ScalpTrendH1Sep = 0.0;
double XAU_ScalpTrendM15Slope = 0.0;
double XAU_ScalpTrendH1Slope = 0.0;

// 04B-3H analytics only: the raw trend inputs the classification measured on
// the signal bar. Published with the signal context so a recorded trade can
// be attributed to the exact values it was decided on. They never feed a
// trading decision.
double XAU_ScalpTrendM15Fast = 0.0;
double XAU_ScalpTrendM15Slow = 0.0;
double XAU_ScalpTrendH1Fast  = 0.0;
double XAU_ScalpTrendH1Slow  = 0.0;
double XAU_ScalpTrendM15Atr  = 0.0;
double XAU_ScalpTrendH1Atr   = 0.0;

// Classifications produced, signals emitted under each classification, and
// the subset a future trend gate would have suppressed.
ulong XAU_ScalpTrendClassCount[XAU_TREND_STATE_COUNT];
ulong XAU_ScalpTrendSignalCount[XAU_TREND_STATE_COUNT];
ulong XAU_ScalpTrendBuyCount[XAU_TREND_STATE_COUNT];
ulong XAU_ScalpTrendSellCount[XAU_TREND_STATE_COUNT];
ulong XAU_ScalpTrendBlockedCount[XAU_TREND_STATE_COUNT];
ulong XAU_ScalpTrendBlockedBuy[XAU_TREND_STATE_COUNT];
ulong XAU_ScalpTrendBlockedSell[XAU_TREND_STATE_COUNT];

// Signals that the alternative weak-trend policy would have allowed while the
// primary policy blocked them. Counted separately so both variants can be
// compared from the same run; neither number changes a trade decision.
ulong XAU_ScalpTrendWeakAllowedCount = 0;

// WEAK_TREND classifications that produced no usable direction. Such a state
// is never eligible under any directional policy.
ulong XAU_ScalpTrendWeakNoDirectionCount = 0;

string XAU_ScalpTrendStateName(const XAU_REGIME_TREND_STATE state)
{
   switch(state)
   {
      case XAU_REGIME_TREND_STRONG_BULLISH:
         return "STRONG_BULLISH";

      case XAU_REGIME_TREND_STRONG_BEARISH:
         return "STRONG_BEARISH";

      case XAU_REGIME_TREND_RANGING:
         return "RANGING";

      case XAU_REGIME_TREND_WEAK:
         return "WEAK_TREND";

      case XAU_REGIME_TREND_CONFLICTING:
         return "CONFLICTING";
   }

   return "UNKNOWN";
}

// A future entry gate would allow entries only on a strong trend in the
// signal's direction. This build only counts that decision; nothing blocks.
bool XAU_ScalpTrendWouldBlock(const XAU_REGIME_TREND_STATE state,
                              const int stateDirection,
                              const int signalDirection)
{
   if(state == XAU_REGIME_TREND_STRONG_BULLISH)
      return (stateDirection != 1 || signalDirection != 1);
   if(state == XAU_REGIME_TREND_STRONG_BEARISH)
      return (stateDirection != -1 || signalDirection != -1);

   // Ranging, conflicting, unknown and weak all fail the directional test.
   // A weak trend may carry +1, -1 or 0, and it is never eligible here.
   return true;
}




//+------------------------------------------------------------------+
//| Alternative weak-trend policy: comparison only                    |
//|                                                                   |
//| A weak trend that still carries a direction (+1/-1) would permit a |
//| signal in that direction. A weak trend with direction 0 carries no |
//| bias and can never pass. This function only answers "what would    |
//| the other policy have done?"; it never authorises a trade.         |
//+------------------------------------------------------------------+
bool XAU_ScalpTrendWouldBlockWeakAllowed(const XAU_REGIME_TREND_STATE state,
                                         const int stateDirection,
                                         const int signalDirection)
{
   // Anything the primary policy already permits is not a relaxation.
   if(!XAU_ScalpTrendWouldBlock(state, stateDirection, signalDirection))
      return false;

   // Only the weak state is relaxed by this variant.
   if(state != XAU_REGIME_TREND_WEAK)
      return true;

   // No direction means no side to allow, so it stays blocked.
   if(stateDirection == 0)
      return true;

   return (stateDirection != signalDirection);
}

//+------------------------------------------------------------------+
//| Classification counting helpers                                   |
//|                                                                  |
//| One completed M15 bar contributes exactly one entry no matter how  |
//| many M1 candles retry the measurement. A failed attempt is counted |
//| as UNKNOWN; a later successful retry of that same bar moves the    |
//| entry to the final state, so the bar is never counted twice.       |
//+------------------------------------------------------------------+
void XAU_ScalpCountTrendUnknown(const datetime barTime)
{
   // An unusable timestamp identifies no bar, so nothing is counted.
   if(barTime <= 0)
      return;

   // This bar already contributed an entry, either as UNKNOWN or as a
   // final classification.
   if(barTime == XAU_ScalpTrendUnknownBarTime)
      return;

   if(barTime == XAU_ScalpTrendClassifiedBarTime)
      return;

   XAU_ScalpTrendUnknownBarTime = barTime;
   XAU_ScalpTrendClassCount[XAU_REGIME_TREND_UNKNOWN]++;
}

void XAU_ScalpCountTrendClassification(const datetime barTime,
                                       const int index)
{
   if(index < 0 || index >= XAU_TREND_STATE_COUNT)
      return;

   // A successful classification is never UNKNOWN; that state has its own
   // counter and its own helper.
   if(index == (int)XAU_REGIME_TREND_UNKNOWN)
      return;

   // Same bar already counted as a final classification: a retry after a
   // cleared cache key must not add a second entry.
   if(barTime > 0 && barTime == XAU_ScalpTrendClassifiedBarTime)
      return;

   // Same bar, retried and now measurable: move the entry from UNKNOWN to
   // the final state instead of counting the bar a second time.
   if(barTime > 0 && barTime == XAU_ScalpTrendUnknownBarTime)
   {
      if(XAU_ScalpTrendClassCount[XAU_REGIME_TREND_UNKNOWN] > 0)
         XAU_ScalpTrendClassCount[XAU_REGIME_TREND_UNKNOWN]--;
   }

   if(barTime > 0)
      XAU_ScalpTrendClassifiedBarTime = barTime;

   XAU_ScalpTrendClassCount[index]++;
}

//+------------------------------------------------------------------+
//| Store one classification and log state transitions only          |
//+------------------------------------------------------------------+
void XAU_ScalpSetTrendState(const XAU_REGIME_TREND_STATE state,
                            const string reason)
{
   bool transition = (!XAU_ScalpTrendLogged ||
                      state != XAU_ScalpTrendState);

   // Count the evaluated bar independently of the transition-only logging
   // below. Repeated UNKNOWN on the same bar is not counted again, a new bar
   // is. Bar time 0 identifies no bar and is never counted.
   if(state == XAU_REGIME_TREND_UNKNOWN)
      XAU_ScalpCountTrendUnknown(XAU_ScalpTrendEvalBarTime);

   XAU_ScalpTrendState = state;

   // Analytics: publish the live classification so a trade this EA opens can
   // be attributed to the classification that was current AT ENTRY.
   // ANALYTICS ONLY: stores one integer; no decision depends on it.
   XAU_AnalyticsNoteTrendState((int)state);

   if(!transition)
      return;

   XAU_ScalpTrendLogged = true;

   if(state == XAU_REGIME_TREND_UNKNOWN)
   {
      Print("[SCALPING] Trend: UNKNOWN not ready: ", reason);

      return;
   }

   Print("[SCALPING] Trend: ", XAU_ScalpTrendStateName(state),
         " | ", EnumToString(InpScalpTrendTimeframe1),
         " sepATR=", DoubleToString(XAU_ScalpTrendM15Sep, 2),
         " slope=", DoubleToString(XAU_ScalpTrendM15Slope, 4),
         " | ", EnumToString(InpScalpTrendTimeframe2),
         " sepATR=", DoubleToString(XAU_ScalpTrendH1Sep, 2),
         " slope=", DoubleToString(XAU_ScalpTrendH1Slope, 4),
         " | Direction=", XAU_ScalpTrendDirection);
}

//+------------------------------------------------------------------+
//| Record one emitted signal against the active classification       |
//|                                                                  |
//| Diagnostic only: the signal itself is returned unchanged.         |
//+------------------------------------------------------------------+
void XAU_ScalpRecordTrendSignal(const XAU_REGIME_TREND_STATE state,
                                const int stateDirection,
                                const int signalDirection)
{
   int index = (int)state;

   if(index < 0 || index >= XAU_TREND_STATE_COUNT)
      return;

   XAU_ScalpTrendSignalCount[index]++;

   // One signal is counted exactly once in the totals and once on its own
   // side, so BUY and SELL can be reported separately without double counting.
   if(signalDirection > 0)
      XAU_ScalpTrendBuyCount[index]++;
   else
      XAU_ScalpTrendSellCount[index]++;

   if(!XAU_ScalpTrendWouldBlock(state, stateDirection, signalDirection))
      return;

   XAU_ScalpTrendBlockedCount[index]++;

   if(signalDirection > 0)
      XAU_ScalpTrendBlockedBuy[index]++;
   else
      XAU_ScalpTrendBlockedSell[index]++;

   // Separately count what the weak-trend variant would have allowed, so the
   // two policies can be compared from the same run.
   if(!XAU_ScalpTrendWouldBlockWeakAllowed(state, stateDirection, signalDirection))
      XAU_ScalpTrendWeakAllowedCount++;

   Print("[SCALPING] Trend diagnostic: ",
         (signalDirection > 0 ? "BUY" : "SELL"),
         " was emitted while classification was ",
         XAU_ScalpTrendStateName(state),
         " direction=", stateDirection,
         " (a directional trend gate would have suppressed it)");
}

//+------------------------------------------------------------------+
//| Trend measurements and classification counts                      |
//+------------------------------------------------------------------+
void XAU_ScalpPrintTrendDiagnostics()
{
   Print("Trend classification: ",
         XAU_ScalpTrendStateName(XAU_ScalpTrendState),
         " | Direction=", XAU_ScalpTrendDirection);

   Print("Trend measurements: ",
         EnumToString(InpScalpTrendTimeframe1),
         " sepATR=", DoubleToString(XAU_ScalpTrendM15Sep, 2),
         " slope=", DoubleToString(XAU_ScalpTrendM15Slope, 4),
         " | ", EnumToString(InpScalpTrendTimeframe2),
         " sepATR=", DoubleToString(XAU_ScalpTrendH1Sep, 2),
         " slope=", DoubleToString(XAU_ScalpTrendH1Slope, 4));

   Print("Trend counts: STRONG_BULLISH=",
         (long)XAU_ScalpTrendClassCount[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendClassCount[1],
         " RANGING=", (long)XAU_ScalpTrendClassCount[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendClassCount[3],
         " CONFLICTING=", (long)XAU_ScalpTrendClassCount[4],
         " UNKNOWN=", (long)XAU_ScalpTrendClassCount[5]);

   ulong blockedBuy = 0;
   ulong blockedSell = 0;
   ulong blockedTotal = 0;

   for(int i = 0; i < XAU_TREND_STATE_COUNT; i++)
   {
      blockedBuy += XAU_ScalpTrendBlockedBuy[i];
      blockedSell += XAU_ScalpTrendBlockedSell[i];
      blockedTotal += XAU_ScalpTrendBlockedCount[i];
   }

   Print("Signals by classification: STRONG_BULLISH=",
         (long)XAU_ScalpTrendSignalCount[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendSignalCount[1],
         " RANGING=", (long)XAU_ScalpTrendSignalCount[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendSignalCount[3],
         " CONFLICTING=", (long)XAU_ScalpTrendSignalCount[4],
         " UNKNOWN=", (long)XAU_ScalpTrendSignalCount[5],
         " | blocked=", (long)(blockedBuy + blockedSell));

   Print("WEAK_TREND classifications with direction 0: ",
         (long)XAU_ScalpTrendWeakNoDirectionCount,
         " (never eligible under a directional policy)");

   Print("BUY signals by classification: STRONG_BULLISH=",
         (long)XAU_ScalpTrendBuyCount[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendBuyCount[1],
         " RANGING=", (long)XAU_ScalpTrendBuyCount[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendBuyCount[3],
         " CONFLICTING=", (long)XAU_ScalpTrendBuyCount[4],
         " UNKNOWN=", (long)XAU_ScalpTrendBuyCount[5]);

   Print("SELL signals by classification: STRONG_BULLISH=",
         (long)XAU_ScalpTrendSellCount[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendSellCount[1],
         " RANGING=", (long)XAU_ScalpTrendSellCount[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendSellCount[3],
         " CONFLICTING=", (long)XAU_ScalpTrendSellCount[4],
         " UNKNOWN=", (long)XAU_ScalpTrendSellCount[5]);

   Print("Hypothetically blocked: BUY=", (long)blockedBuy,
         " SELL=", (long)blockedSell,
         " total=", (long)(blockedBuy + blockedSell),
         " | weak-trend policy would have allowed ",
         (long)XAU_ScalpTrendWeakAllowedCount);

   // Per-classification blocked counts. Their total must equal the BUY+SELL
   // figure printed on the previous line, so any drift between the aggregate
   // counter and the per-side counters is visible inside the same log block.
   Print("Blocked by classification: STRONG_BULLISH=",
         (long)XAU_ScalpTrendBlockedCount[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendBlockedCount[1],
         " RANGING=", (long)XAU_ScalpTrendBlockedCount[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendBlockedCount[3],
         " CONFLICTING=", (long)XAU_ScalpTrendBlockedCount[4],
         " UNKNOWN=", (long)XAU_ScalpTrendBlockedCount[5],
         " | total=", (long)blockedTotal,
         " | per-side=", (long)(blockedBuy + blockedSell));

   // Per-classification split of the same blocked signals. Every blocked
   // signal increments exactly one side, so BlockedCount[i] must equal
   // BlockedBuy[i] + BlockedSell[i] for all six classifications.
   Print("Blocked BUY by classification: STRONG_BULLISH=",
         (long)XAU_ScalpTrendBlockedBuy[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendBlockedBuy[1],
         " RANGING=", (long)XAU_ScalpTrendBlockedBuy[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendBlockedBuy[3],
         " CONFLICTING=", (long)XAU_ScalpTrendBlockedBuy[4],
         " UNKNOWN=", (long)XAU_ScalpTrendBlockedBuy[5],
         " | total=", (long)blockedBuy);

   Print("Blocked SELL by classification: STRONG_BULLISH=",
         (long)XAU_ScalpTrendBlockedSell[0],
         " STRONG_BEARISH=", (long)XAU_ScalpTrendBlockedSell[1],
         " RANGING=", (long)XAU_ScalpTrendBlockedSell[2],
         " WEAK_TREND=", (long)XAU_ScalpTrendBlockedSell[3],
         " CONFLICTING=", (long)XAU_ScalpTrendBlockedSell[4],
         " UNKNOWN=", (long)XAU_ScalpTrendBlockedSell[5],
         " | total=", (long)blockedSell);
}

//==================================================
// INITIALIZE SCALPING ENGINE
//==================================================

bool XAU_ScalpingInitialize(const string symbol)
{
   // The readiness gate needs the traded symbol and always starts cold.
   XAU_ScalpSymbol = symbol;

   XAU_ScalpWarmReady[XAU_SCALP_GROUP_M1]  = false;
   XAU_ScalpWarmReady[XAU_SCALP_GROUP_M15] = false;
   XAU_ScalpWarmReady[XAU_SCALP_GROUP_H1]  = false;

   XAU_ScalpLastBarTime = 0;

   // The volatility gate always starts cold: UNKNOWN suppresses entries
   // until the first baseline can be measured from completed M1 bars.
   XAU_ScalpVolState = XAU_REGIME_VOL_UNKNOWN;
   XAU_ScalpVolBarTime = 0;
   XAU_ScalpVolLogged = false;
   XAU_ScalpVolatilityRejected = 0;

   // The trend measurement engine also starts cold: no previous session's
   // classification or measurement may survive into this run.
   XAU_ScalpTrendState = XAU_REGIME_TREND_UNKNOWN;
   XAU_ScalpTrendBarTime = 0;

   // Counting bookkeeping starts cold too, otherwise a timestamp left over
   // from a previous run would suppress the first UNKNOWN or classification
   // count of this run.
   XAU_ScalpTrendEvalBarTime = 0;
   XAU_ScalpTrendUnknownBarTime = 0;
   XAU_ScalpTrendClassifiedBarTime = 0;
   XAU_ScalpTrendLogged = false;
   XAU_ScalpTrendDirection = 0;

   XAU_ScalpTrendM15Sep = 0.0;
   XAU_ScalpTrendH1Sep = 0.0;
   XAU_ScalpTrendM15Slope = 0.0;
   XAU_ScalpTrendH1Slope = 0.0;

   for(int i = 0; i < XAU_TREND_STATE_COUNT; i++)
   {
      XAU_ScalpTrendClassCount[i] = 0;
      XAU_ScalpTrendSignalCount[i] = 0;
      XAU_ScalpTrendBuyCount[i] = 0;
      XAU_ScalpTrendSellCount[i] = 0;
      XAU_ScalpTrendBlockedCount[i] = 0;
      XAU_ScalpTrendBlockedBuy[i] = 0;
      XAU_ScalpTrendBlockedSell[i] = 0;
   }

   XAU_ScalpTrendWeakAllowedCount = 0;
   XAU_ScalpTrendWeakNoDirectionCount = 0;

   XAU_ScalpEvaluatedCandles = 0;
   XAU_ScalpTrendRejected = 0;
   XAU_ScalpBBRejected = 0;
   XAU_ScalpRSIRejected = 0;

   XAU_ScalpBuyBBRejected = 0;
   XAU_ScalpSellBBRejected = 0;
   XAU_ScalpBuyRSIRejected = 0;
   XAU_ScalpSellRSIRejected = 0;
   XAU_ScalpLastLiveStatsAt = 0;

   XAU_ScalpBuySignals = 0;
   XAU_ScalpSellSignals = 0;

   XAU_ScalpStatsPrinted = false;

   if(!SymbolSelect(symbol, true))
   {
      Print("[SCALPING] Cannot select symbol: ", symbol);
      return false;
   }

   // Bollinger Bands
   XAU_ScalpBBHandle = iBands(
      symbol,
      InpScalpEntryTimeframe,
      InpScalpBBPeriod,
      0,
      InpScalpBBDeviation,
      PRICE_CLOSE
   );

   // RSI
   XAU_ScalpRSIHandle = iRSI(
      symbol,
      InpScalpEntryTimeframe,
      InpScalpRSIPeriod,
      PRICE_CLOSE
   );

   // M15 EMA
   XAU_ScalpM15FastEMA = iMA(
      symbol,
      InpScalpTrendTimeframe1,
      InpScalpFastEMA,
      0,
      MODE_EMA,
      PRICE_CLOSE
   );

   XAU_ScalpM15SlowEMA = iMA(
      symbol,
      InpScalpTrendTimeframe1,
      InpScalpSlowEMA,
      0,
      MODE_EMA,
      PRICE_CLOSE
   );

   // H1 EMA
   XAU_ScalpH1FastEMA = iMA(
      symbol,
      InpScalpTrendTimeframe2,
      InpScalpFastEMA,
      0,
      MODE_EMA,
      PRICE_CLOSE
   );

   XAU_ScalpH1SlowEMA = iMA(
      symbol,
      InpScalpTrendTimeframe2,
      InpScalpSlowEMA,
      0,
      MODE_EMA,
      PRICE_CLOSE
   );

   // ATR14 on the trend timeframes, used only by the trend measurement
   // engine. These handles never influence a BUY or SELL decision.
   XAU_ScalpM15ATR = iATR(
      symbol,
      InpScalpTrendTimeframe1,
      XAU_TREND_ATR_PERIOD
   );

   XAU_ScalpH1ATR = iATR(
      symbol,
      InpScalpTrendTimeframe2,
      XAU_TREND_ATR_PERIOD
   );

   // Validate handles
   if(
      XAU_ScalpBBHandle == INVALID_HANDLE ||
      XAU_ScalpRSIHandle == INVALID_HANDLE ||
      XAU_ScalpM15FastEMA == INVALID_HANDLE ||
      XAU_ScalpM15SlowEMA == INVALID_HANDLE ||
      XAU_ScalpH1FastEMA == INVALID_HANDLE ||
      XAU_ScalpH1SlowEMA == INVALID_HANDLE
      // ATR handles are diagnostic only and are not validated here:
      // a missing ATR must never fail initialization.
   )
   {
      Print(
         "[SCALPING] Indicator initialization failed. Error: ",
         GetLastError()
      );

      XAU_ScalpingShutdown();
      return false;
   }

   // A missing ATR disables the trend measurement only: the strategy does
   // not read ATR, so initialization must still succeed.
   if(XAU_ScalpM15ATR == INVALID_HANDLE || XAU_ScalpH1ATR == INVALID_HANDLE)
   {
      Print("[SCALPING] Trend engine: ATR handle unavailable; ",
            "classification will report UNKNOWN. Entries are unaffected.");
   }

   Print("[SCALPING] Engine initialized successfully.");
   Print("[SCALPING] Symbol: ", symbol);
   Print("[SCALPING] Entry timeframe: M1");
   Print("[SCALPING] Trend timeframes: M15 and H1");
   Print("[SCALPING] EMA: 50 / 200");
   Print("[SCALPING] Bollinger Bands: 20 / 2.0");
   Print("[SCALPING] RSI: 14");

   // Depth actually available at start. Insufficient history does not stop
   // the EA: it only withholds new entries until the series catches up.
   Print("[SCALPING] History depth: ",
         EnumToString(InpScalpEntryTimeframe), "=",
         Bars(symbol, InpScalpEntryTimeframe),
         " | ", EnumToString(InpScalpTrendTimeframe1), "=",
         Bars(symbol, InpScalpTrendTimeframe1),
         " | ", EnumToString(InpScalpTrendTimeframe2), "=",
         Bars(symbol, InpScalpTrendTimeframe2),
         " bars");

   Print("[SCALPING] Volatility filter: M1 median of ",
         XAU_SCALP_VOL_BASELINE_BARS,
         " completed band widths | LOW below ",
         DoubleToString(XAU_SCALP_VOL_LOW_RATIO, 2),
         " | HIGH above ",
         DoubleToString(XAU_SCALP_VOL_HIGH_RATIO, 2));

   Print("[SCALPING] Trend engine (diagnostic only): separation/ATR",
         XAU_TREND_ATR_PERIOD, " on ",
         EnumToString(InpScalpTrendTimeframe1), " and ",
         EnumToString(InpScalpTrendTimeframe2),
         " | slope windows ", XAU_TREND_M15_SLOPE_BARS, "/",
         XAU_TREND_H1_SLOPE_BARS,
         " bars | entries are NOT gated by this classification");

   Print("[SCALPING] Warm-up required: ",
         EnumToString(InpScalpEntryTimeframe), " BB",
         XAU_ScalpWarmupBars(InpScalpBBPeriod), "/RSI",
         XAU_ScalpWarmupBars(InpScalpRSIPeriod),
         " | ", EnumToString(InpScalpTrendTimeframe1), " EMA",
         XAU_ScalpWarmupBars(InpScalpFastEMA), "/",
         XAU_ScalpWarmupBars(InpScalpSlowEMA),
         " | ", EnumToString(InpScalpTrendTimeframe2), " EMA",
         XAU_ScalpWarmupBars(InpScalpFastEMA), "/",
         XAU_ScalpWarmupBars(InpScalpSlowEMA),
         " bars");

   return true;
}

//==================================================
// READ INDICATOR VALUE
//==================================================

bool XAU_ScalpReadValue(
   const int handle,
   const int buffer,
   const int shift,
   const int period,
   const ENUM_TIMEFRAMES timeframe,
   const string kind,
   double &value
)
{
   // A created handle proves nothing about data: the warm-up gate must pass
   // before a value may be read or traded on.
   if(!XAU_ScalpDataReady(handle, timeframe, period, shift, kind))
      return false;

   if(BarsCalculated(handle) <= shift)
      return false;

   double data[1];

   if(CopyBuffer(
      handle,
      buffer,
      shift,
      1,
      data
   ) != 1)
   {
      return false;
   }

   if(
      data[0] == EMPTY_VALUE ||
      !MathIsValidNumber(data[0])
   )
   {
      return false;
   }

   value = data[0];

   return true;
}

//==================================================
// TREND MEASUREMENT
//
// Slope of EMA200 across N completed bars, expressed in same-timeframe ATR
// units per bar. CopyBuffer starts at shift 1 so the forming bar is never
// read, and the destination is explicitly a series array: index 0 is the
// newest copied bar (shift 1) and index N is the oldest (shift 1 + N).
// A wrong assumption here would invert every slope silently, so both the
// ordering and the exact count are asserted.
//==================================================
bool XAU_ScalpEmaSlope(const int handle, const ENUM_TIMEFRAMES timeframe,
                       const int period, const int bars, const double atr,
                       double &slope)
{
   slope = 0.0;

   if(handle == INVALID_HANDLE || bars <= 0)
      return false;

   if(!MathIsValidNumber(atr) || atr <= 0.0)
      return false;

   // The read touches shift 1 + bars, so readiness must cover that depth.
   if(!XAU_ScalpDataReady(handle, timeframe, period, 1 + bars, "EMA slope"))
      return false;

   double values[];

   // Ordering is load-bearing: without the series flag the copied values are
   // oldest-first and the slope sign would invert. Fail closed if it cannot
   // be set, and let the classifier report UNKNOWN.
   if(!ArraySetAsSeries(values, true))
      return false;

   int copied = CopyBuffer(handle, 0, 1, bars + 1, values);

   if(copied != bars + 1)
      return false;

   // Series ordering: values[0] = shift 1, values[bars] = shift 1 + bars.
   double delta = values[0] - values[bars];

   if(!MathIsValidNumber(delta))
      return false;

   slope = delta / (bars * atr);

   return MathIsValidNumber(slope);
}

//+------------------------------------------------------------------+
//| Classify trend strength on the last completed M15 bar             |
//|                                                                  |
//| Diagnostic only: the caller records the result and never uses it   |
//| to allow or block a trade in this build.                           |
//|                                                                  |
//| Rule order matters. A timeframe conflict is decided before any     |
//| strength test, and a range before a strong trend, so a             |
//| micro-separation can never rescue either state.                    |
//+------------------------------------------------------------------+
XAU_REGIME_TREND_STATE XAU_ScalpTrendClassify(int &direction)
{
   direction = 0;

   datetime completedM15 = iTime(XAU_ScalpSymbol,
                                 InpScalpTrendTimeframe1, 1);

   // One evaluation per completed M15 bar. The cache key is stamped only
   // after a fully successful measurement, so a failed calculation is
   // retried on the next M1 candle and can never leave a stale strong
   // classification in place for a different bar.
   if(completedM15 > 0 && completedM15 == XAU_ScalpTrendBarTime)
   {
      direction = XAU_ScalpTrendDirection;

      return XAU_ScalpTrendState;
   }

   XAU_ScalpTrendDirection = 0;
   XAU_ScalpTrendM15Sep = 0.0;
   XAU_ScalpTrendH1Sep = 0.0;
   XAU_ScalpTrendM15Slope = 0.0;
   XAU_ScalpTrendH1Slope = 0.0;

   // Attribute every failure below to the bar being measured, so one bar
   // contributes one count however many M1 candles retry it. An unusable bar
   // time leaves 0, which the counter treats as "no identifiable bar".
   XAU_ScalpTrendEvalBarTime = completedM15;

   if(completedM15 <= 0)
   {
      // An unusable bar time proves nothing about the bar the previous
      // classification measured, so the cache key is dropped as well: the
      // next M1 evaluation must measure the bar again instead of reusing
      // a state that may belong to an older one.
      XAU_ScalpTrendBarTime = 0;

      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "completed M15 bar time is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   double m15Fast;
   double m15Slow;
   double h1Fast;
   double h1Slow;
   double m15Atr;
   double h1Atr;

   if(!XAU_ScalpReadValue(
      XAU_ScalpM15FastEMA, 0, 1, InpScalpFastEMA,
      InpScalpTrendTimeframe1, "EMA", m15Fast))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "M15 fast EMA is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   if(!XAU_ScalpReadValue(
      XAU_ScalpM15SlowEMA, 0, 1, InpScalpSlowEMA,
      InpScalpTrendTimeframe1, "EMA", m15Slow))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "M15 slow EMA is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   if(!XAU_ScalpReadValue(
      XAU_ScalpH1FastEMA, 0, 1, InpScalpFastEMA,
      InpScalpTrendTimeframe2, "EMA", h1Fast))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "H1 fast EMA is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   if(!XAU_ScalpReadValue(
      XAU_ScalpH1SlowEMA, 0, 1, InpScalpSlowEMA,
      InpScalpTrendTimeframe2, "EMA", h1Slow))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "H1 slow EMA is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   if(!XAU_ScalpReadValue(
      XAU_ScalpM15ATR, 0, 1, XAU_TREND_ATR_PERIOD,
      InpScalpTrendTimeframe1, "ATR", m15Atr))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "M15 ATR is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   if(!XAU_ScalpReadValue(
      XAU_ScalpH1ATR, 0, 1, XAU_TREND_ATR_PERIOD,
      InpScalpTrendTimeframe2, "ATR", h1Atr))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "H1 ATR is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   // A flat or dead market can report a zero ATR; dividing by it would
   // fabricate an infinite separation.
   if(m15Atr <= 0.0 || h1Atr <= 0.0)
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "ATR is not positive");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   double sepM15 = (m15Fast - m15Slow) / m15Atr;
   double sepH1 = (h1Fast - h1Slow) / h1Atr;

   if(!MathIsValidNumber(sepM15) || !MathIsValidNumber(sepH1))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "separation is not usable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   double slopeM15 = 0.0;
   double slopeH1 = 0.0;

   if(!XAU_ScalpEmaSlope(
      XAU_ScalpM15SlowEMA, InpScalpTrendTimeframe1, InpScalpSlowEMA,
      XAU_TREND_M15_SLOPE_BARS, m15Atr, slopeM15))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "M15 EMA200 slope is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   if(!XAU_ScalpEmaSlope(
      XAU_ScalpH1SlowEMA, InpScalpTrendTimeframe2, InpScalpSlowEMA,
      XAU_TREND_H1_SLOPE_BARS, h1Atr, slopeH1))
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "H1 EMA200 slope is unavailable");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   // Task 04A consistency rule: the measurements above must describe the
   // completed M15 bar captured before the first read. If the series rolled
   // over while measuring, the mixture is discarded, the state fails closed
   // and the cache key is not stamped, so the next M1 evaluation measures
   // the new bar from scratch instead of reusing a mixed result.
   datetime verifyM15 = iTime(XAU_ScalpSymbol,
                              InpScalpTrendTimeframe1, 1);

   if(verifyM15 <= 0 || verifyM15 != completedM15)
   {
      XAU_ScalpSetTrendState(XAU_REGIME_TREND_UNKNOWN,
                             "M15 bar moved away from the measured bar");

      return XAU_REGIME_TREND_UNKNOWN;
   }

   XAU_ScalpTrendM15Sep = sepM15;
   XAU_ScalpTrendH1Sep = sepH1;
   XAU_ScalpTrendM15Slope = slopeM15;
   XAU_ScalpTrendH1Slope = slopeH1;

   // Analytics only: keep the measured inputs next to the published ratios.
   XAU_ScalpTrendM15Fast = m15Fast;
   XAU_ScalpTrendM15Slow = m15Slow;
   XAU_ScalpTrendH1Fast  = h1Fast;
   XAU_ScalpTrendH1Slow  = h1Slow;
   XAU_ScalpTrendM15Atr  = m15Atr;
   XAU_ScalpTrendH1Atr   = h1Atr;

   int dirM15 = (sepM15 > 0.0) ? 1 : ((sepM15 < 0.0) ? -1 : 0);
   int dirH1 = (sepH1 > 0.0) ? 1 : ((sepH1 < 0.0) ? -1 : 0);

   int slopeDirM15 = (slopeM15 > 0.0) ? 1 : ((slopeM15 < 0.0) ? -1 : 0);
   int slopeDirH1 = (slopeH1 > 0.0) ? 1 : ((slopeH1 < 0.0) ? -1 : 0);

   bool flatM15 = (MathAbs(sepM15) < XAU_TREND_M15_FLAT_SEP) &&
                  (MathAbs(slopeM15) < XAU_TREND_FLAT_SLOPE);

   bool flatH1 = (MathAbs(sepH1) < XAU_TREND_H1_FLAT_SEP) &&
                 (MathAbs(slopeH1) < XAU_TREND_FLAT_SLOPE);

   bool strongM15 = (MathAbs(sepM15) >= XAU_TREND_M15_STRONG_SEP) &&
                    (slopeDirM15 == dirM15) &&
                    (MathAbs(slopeM15) >= XAU_TREND_STRONG_SLOPE_MIN);

   bool strongH1 = (MathAbs(sepH1) >= XAU_TREND_H1_STRONG_SEP) &&
                   (slopeDirH1 == dirH1) &&
                   (MathAbs(slopeH1) >= XAU_TREND_STRONG_SLOPE_MIN);

   // Priority. Invalid data has already returned UNKNOWN above, so every
   // branch below sees usable numbers:
   //   1. both timeframes flat      -> RANGING
   //   2. non-zero and opposite     -> CONFLICTING
   //   3. both bullish and strong   -> STRONG_BULLISH
   //   4. both bearish and strong   -> STRONG_BEARISH
   //   5. any other valid mix       -> WEAK_TREND
   // RANGING is tested first on purpose: "flat" does not require a zero
   // separation sign, so a quiet range with a tiny opposite micro-sign must
   // still be reported as a range rather than as a timeframe conflict.
   XAU_REGIME_TREND_STATE state;

   if(flatM15 && flatH1)
   {
      state = XAU_REGIME_TREND_RANGING;
   }
   else if(dirM15 != 0 && dirH1 != 0 && dirM15 != dirH1)
   {
      state = XAU_REGIME_TREND_CONFLICTING;
   }
   else if(dirM15 == 1 && dirH1 == 1 && strongM15 && strongH1)
   {
      state = XAU_REGIME_TREND_STRONG_BULLISH;
   }
   else if(dirM15 == -1 && dirH1 == -1 && strongM15 && strongH1)
   {
      state = XAU_REGIME_TREND_STRONG_BEARISH;
   }
   else
   {
      state = XAU_REGIME_TREND_WEAK;
   }

   // Direction stays separate from the classification, so a weak trend keeps
   // its bias and a later gate can decide what to do with it. Only a
   // directional state may report a direction: ranging, conflicting and
   // unknown always report zero.
   int resolvedDirection = 0;

   if(state == XAU_REGIME_TREND_STRONG_BULLISH)
   {
      resolvedDirection = 1;
   }
   else if(state == XAU_REGIME_TREND_STRONG_BEARISH)
   {
      resolvedDirection = -1;
   }
   else if(state == XAU_REGIME_TREND_WEAK)
   {
      if(dirM15 != 0 && dirH1 != 0 && dirM15 == dirH1)
         resolvedDirection = dirM15;
      else if(dirM15 != 0 && dirH1 == 0)
         resolvedDirection = dirM15;
      else if(dirH1 != 0 && dirM15 == 0)
         resolvedDirection = dirH1;
   }

   direction = resolvedDirection;
   XAU_ScalpTrendDirection = resolvedDirection;

   // Successful measurement: stamp the cache key, publish the state and
   // count it.
   XAU_ScalpTrendBarTime = completedM15;

   int index = (int)state;

   if(index >= 0 && index < XAU_TREND_STATE_COUNT)
      XAU_ScalpCountTrendClassification(completedM15, index);

   // WEAK_TREND may legally carry +1, -1 or 0. A zero direction is recorded
   // so the diagnostics make it visible that the state exists but is never
   // eligible for a directional entry.
   if(state == XAU_REGIME_TREND_WEAK && resolvedDirection == 0)
      XAU_ScalpTrendWeakNoDirectionCount++;

   XAU_ScalpSetTrendState(state, "");

   return state;
}

//==================================================
// CHECK M15 AND H1 TREND
//
// trend =  1 : Bullish
// trend = -1 : Bearish
// trend =  0 : No agreement
//
// Returns false only when indicator data is
// unavailable or invalid.
//==================================================

bool XAU_ScalpGetTrend(int &trend)
{
   trend = 0;

   double m15Fast;
   double m15Slow;

   double h1Fast;
   double h1Slow;

   // M15 EMA values
   if(!XAU_ScalpReadValue(
      XAU_ScalpM15FastEMA, 0, 1, InpScalpFastEMA,
      InpScalpTrendTimeframe1, "EMA", m15Fast))
      return false;

   if(!XAU_ScalpReadValue(
      XAU_ScalpM15SlowEMA, 0, 1, InpScalpSlowEMA,
      InpScalpTrendTimeframe1, "EMA", m15Slow))
      return false;

   XAU_ScalpMarkWarm(XAU_SCALP_GROUP_M15, InpScalpTrendTimeframe1);

   // H1 EMA values
   if(!XAU_ScalpReadValue(
      XAU_ScalpH1FastEMA, 0, 1, InpScalpFastEMA,
      InpScalpTrendTimeframe2, "EMA", h1Fast))
      return false;

   if(!XAU_ScalpReadValue(
      XAU_ScalpH1SlowEMA, 0, 1, InpScalpSlowEMA,
      InpScalpTrendTimeframe2, "EMA", h1Slow))
      return false;

   XAU_ScalpMarkWarm(XAU_SCALP_GROUP_H1, InpScalpTrendTimeframe2);

   bool bullish =
      m15Fast > m15Slow &&
      h1Fast > h1Slow;

   bool bearish =
      m15Fast < m15Slow &&
      h1Fast < h1Slow;

   if(bullish)
   {
      trend = 1;
      return true;
   }

   if(bearish)
   {
      trend = -1;
      return true;
   }

   // Both timeframes do not agree
   trend = 0;

   return true;
}

//==================================================
// GENERATE SCALPING SIGNAL
// Evaluates only the last completed M1 candle.
//==================================================

XAU_SCALP_SIGNAL XAU_ScalpingGetSignal(
   const string symbol
)
{

   // Current M1 candle opening time
   datetime currentBarTime = iTime(
      symbol,
      InpScalpEntryTimeframe,
      0
   );

   if(currentBarTime <= 0)
      return XAU_SIGNAL_NONE;

   // Already evaluated this candle?
   if(currentBarTime == XAU_ScalpLastBarTime)
      return XAU_SIGNAL_NONE;

   // Read last completed candle
   MqlRates candle[1];

   if(CopyRates(
      symbol,
      InpScalpEntryTimeframe,
      1,
      1,
      candle
   ) != 1)
   {
      Print("[SCALPING] Unable to read completed candle.");
      return XAU_SIGNAL_NONE;
   }

   // Last two completed M1 bars. Index 0 is shift 1 (the signal candle) and
   // index 1 is shift 2 (the bar before it). Only the optional v1.31
   // momentum confirmation reads these, but the read is unconditional so a
   // missing bar fails fast instead of changing behaviour mid-run.
   MqlRates candles[];

   if(CopyRates(
      symbol,
      InpScalpEntryTimeframe,
      1,
      2,
      candles
   ) != 2)
   {
      Print("[SCALPING] Unable to read the last two completed M1 candles.");
      return XAU_SIGNAL_NONE;
   }

   ArraySetAsSeries(candles, true);

   if(
      !MathIsValidNumber(candles[0].open) ||
      !MathIsValidNumber(candles[0].close) ||
      !MathIsValidNumber(candles[1].close)
   )
   {
      Print("[SCALPING] Invalid OHLC values on the last two M1 candles.");
      return XAU_SIGNAL_NONE;
   }

   // Indicator values
   double upperBand;
   double lowerBand;
   double rsi;

   // iBands buffers:
   // 0 = Middle
   // 1 = Upper
   // 2 = Lower

   if(!XAU_ScalpReadValue(
      XAU_ScalpBBHandle,
      1,
      1,
      InpScalpBBPeriod,
      InpScalpEntryTimeframe,
      "BB",
      upperBand
   ))
      return XAU_SIGNAL_NONE;

   if(!XAU_ScalpReadValue(
      XAU_ScalpBBHandle,
      2,
      1,
      InpScalpBBPeriod,
      InpScalpEntryTimeframe,
      "BB",
      lowerBand
   ))
      return XAU_SIGNAL_NONE;

   if(!XAU_ScalpReadValue(
      XAU_ScalpRSIHandle,
      0,
      1,
      InpScalpRSIPeriod,
      InpScalpEntryTimeframe,
      "RSI",
      rsi
   ))
      return XAU_SIGNAL_NONE;

   // 04B-3H analytics only: the middle band is published with the signal
   // context. A failed read never blocks the signal; the capture then
   // records the middle band as unavailable instead of inventing a value.
   double midBand = 0.0;

   if(!XAU_ScalpReadValue(
      XAU_ScalpBBHandle,
      0,
      1,
      InpScalpBBPeriod,
      InpScalpEntryTimeframe,
      "BB",
      midBand
   ))
      midBand = 0.0;

   XAU_ScalpMarkWarm(XAU_SCALP_GROUP_M1, InpScalpEntryTimeframe);

   // Validate candle data
   if(
      !MathIsValidNumber(candle[0].close) ||
      !MathIsValidNumber(candle[0].high) ||
      !MathIsValidNumber(candle[0].low)
   )
   {
      return XAU_SIGNAL_NONE;
   }

   // Check M15 and H1 trend
   int trend = 0;

   if(!XAU_ScalpGetTrend(trend))
      return XAU_SIGNAL_NONE;

   // All necessary data is available.
   // Mark this candle as evaluated.
   XAU_ScalpLastBarTime = currentBarTime;

   XAU_ScalpEvaluatedCandles++;





   //================================================
   // TREND MEASUREMENT (DIAGNOSTIC ONLY)
   //
   // The classification is recorded and counted here. It does not gate the
   // entry: the trend filter below, the volatility gate and the BUY/SELL
   // conditions all behave exactly as before.
   //================================================

   XAU_REGIME_TREND_STATE trendState = XAU_REGIME_TREND_UNKNOWN;
   int trendDirection = 0;

   trendState = XAU_ScalpTrendClassify(trendDirection);

   if(InpV1UseStrongTrendGate &&
      trendState != XAU_REGIME_TREND_STRONG_BULLISH &&
      trendState != XAU_REGIME_TREND_STRONG_BEARISH)
   {
      XAU_ScalpTrendRejected++;
      XAU_ScalpingPrintLiveStatistics();
      return XAU_SIGNAL_NONE;
   }

   if(trend == 0)
   {
      XAU_ScalpTrendRejected++;
      XAU_ScalpingPrintLiveStatistics();
      return XAU_SIGNAL_NONE;
   }

   // v1.32 active trading hours gate (server time).
   if(InpV1UseTradingHours)
   {
      MqlDateTime dt;
      TimeToStruct(candle[0].time, dt);

      const bool outsideHours = (InpV1StartHour <= InpV1EndHour)
                                ? (dt.hour < InpV1StartHour || dt.hour >= InpV1EndHour)
                                : (dt.hour < InpV1StartHour && dt.hour >= InpV1EndHour);

      if(outsideHours)
      {
         XAU_ScalpingPrintLiveStatistics();
         return XAU_SIGNAL_NONE;
      }
   }

   // v1.32 dead-market volatility floor: M15 ATR as % of price.
   if(InpV1MinM15AtrPercent > 0.0)
   {
      double atrM15Value = (trendState != XAU_REGIME_TREND_UNKNOWN) ? XAU_ScalpTrendM15Atr : 0.0;

      if(atrM15Value <= 0.0 &&
         !XAU_ScalpReadValue(XAU_ScalpM15ATR, 0, 1, XAU_TREND_ATR_PERIOD,
                             InpScalpTrendTimeframe1, "ATR", atrM15Value))
      {
         XAU_ScalpVolatilityRejected++;
         XAU_ScalpingPrintLiveStatistics();
         return XAU_SIGNAL_NONE;
      }

      if(candle[0].close <= 0.0 || atrM15Value <= 0.0 ||
         ((atrM15Value / candle[0].close) * 100.0) < InpV1MinM15AtrPercent)
      {
         XAU_ScalpVolatilityRejected++;
         XAU_ScalpingPrintLiveStatistics();
         return XAU_SIGNAL_NONE;
      }
   }

   // Entry permission only; the BUY/SELL logic below is unchanged.
   //================================================
   // VOLATILITY FILTER
   //
   // Only NORMAL volatility may reach a BUY or SELL. LOW, HIGH and UNKNOWN
   // suppress new entries; the BUY/SELL conditions themselves are unchanged.
   //================================================

   XAU_REGIME_VOL_STATE volatility = XAU_ScalpVolatilityState(candle[0].time);

   if(volatility != XAU_REGIME_VOL_NORMAL)
   {
      XAU_ScalpVolatilityRejected++;
      XAU_ScalpingPrintLiveStatistics();

      return XAU_SIGNAL_NONE;
   }

   //================================================
   // ---- 04B-3H signal-time context (analytics only) ------------------
   // Built from the values this evaluation produced. The trade decision
   // below is unchanged; the publish call only stores these values in the
   // analytics module and is consumed by the entry capture.
   XAU_AnSignalCtx signalContext;
   signalContext.valid      = 0;
   signalContext.signal     = 0;
   signalContext.barTime    = candle[0].time;
   signalContext.bbUpper    = upperBand;
   signalContext.bbLower    = lowerBand;
   signalContext.bbMid      = midBand;
   signalContext.rsi        = rsi;
   signalContext.emaM15Fast = XAU_ScalpTrendM15Fast;
   signalContext.emaM15Slow = XAU_ScalpTrendM15Slow;
   signalContext.emaH1Fast  = XAU_ScalpTrendH1Fast;
   signalContext.emaH1Slow  = XAU_ScalpTrendH1Slow;
   signalContext.trendDir   = trendDirection;
   signalContext.m15Sep     = XAU_ScalpTrendM15Sep;
   signalContext.h1Sep      = XAU_ScalpTrendH1Sep;
   signalContext.m15Slope   = XAU_ScalpTrendM15Slope;
   signalContext.h1Slope    = XAU_ScalpTrendH1Slope;
   signalContext.m15Atr     = XAU_ScalpTrendM15Atr;
   signalContext.h1Atr      = XAU_ScalpTrendH1Atr;
   signalContext.volState   = (int)volatility;
   signalContext.volRatio   = XAU_ScalpVolRatio;

   // BUY CONDITION
   // Bullish M15 + H1 trend
   // Price touches lower Bollinger Band
   // Candle closes back above lower band
   // RSI below buy level
   //================================================

   if(trend == 1)
   {
      bool bbCondition =
         candle[0].low <= lowerBand &&
         candle[0].close > lowerBand;

      if(!bbCondition)
      {
         XAU_ScalpBBRejected++;
         XAU_ScalpBuyBBRejected++;

         // Per-bar rejection detail is intentionally not printed: the
         // counters above feed the periodic statistics block. Logging every
         // rejected M1 candle produced tens of thousands of lines per run.
         XAU_ScalpingPrintLiveStatistics();

         return XAU_SIGNAL_NONE;
      }

      // v1.31 optional momentum confirmation: a bullish reversal candle that
      // also closes above the previous close. Off by default (exact v1.30).
      if(InpV1RequireMomentumConfirm &&
         !(candles[0].close > candles[0].open &&
           candles[0].close > candles[1].close))
      {
         return XAU_SIGNAL_NONE;
      }

      if(rsi >= InpScalpRSIBuyLevel)
      {
         XAU_ScalpRSIRejected++;
         XAU_ScalpBuyRSIRejected++;
         XAU_ScalpingPrintLiveStatistics();
         return XAU_SIGNAL_NONE;
      }

      XAU_ScalpBuySignals++;

      // Diagnostic only: record which classification accompanied this BUY.
      XAU_ScalpRecordTrendSignal(trendState, trendDirection, 1);
      XAU_ScalpingPrintLiveStatistics();

      Print(
         "[SCALPING] BUY signal | RSI=",
         DoubleToString(rsi, 2),
         " | Close=",
         DoubleToString(candle[0].close, _Digits)
      );

      // Analytics only: publish the context of the bar that produced this
      // BUY. The decision above is already final and is not affected.
      signalContext.signal = 1;
      XAU_AnalyticsNoteSignalContext(signalContext);

      return XAU_SIGNAL_BUY;
   }

   //================================================
   // SELL CONDITION
   // Bearish M15 + H1 trend
   // Price touches upper Bollinger Band
   // Candle closes back below upper band
   // RSI above sell level
   //================================================

   if(trend == -1)
   {
      bool bbCondition =
         candle[0].high >= upperBand &&
         candle[0].close < upperBand;

      if(!bbCondition)
      {
         XAU_ScalpBBRejected++;
         XAU_ScalpSellBBRejected++;

         // Per-bar rejection detail is intentionally not printed (see above).
         XAU_ScalpingPrintLiveStatistics();

         return XAU_SIGNAL_NONE;
      }

      // v1.31 optional momentum confirmation: a bearish reversal candle that
      // also closes below the previous close. Off by default (exact v1.30).
      if(InpV1RequireMomentumConfirm &&
         !(candles[0].close < candles[0].open &&
           candles[0].close < candles[1].close))
      {
         return XAU_SIGNAL_NONE;
      }

      if(rsi <= InpScalpRSISellLevel)
      {
         XAU_ScalpRSIRejected++;
         XAU_ScalpSellRSIRejected++;
         XAU_ScalpingPrintLiveStatistics();
         return XAU_SIGNAL_NONE;
      }

      XAU_ScalpSellSignals++;

      // Diagnostic only: record which classification accompanied this SELL.
      XAU_ScalpRecordTrendSignal(trendState, trendDirection, -1);
      XAU_ScalpingPrintLiveStatistics();

      Print(
         "[SCALPING] SELL signal | RSI=",
         DoubleToString(rsi, 2),
         " | Close=",
         DoubleToString(candle[0].close, _Digits)
      );

      // Analytics only: publish the context of the bar that produced this
      // SELL. The decision above is already final and is not affected.
      signalContext.signal = -1;
      XAU_AnalyticsNoteSignalContext(signalContext);

      return XAU_SIGNAL_SELL;
   }

   return XAU_SIGNAL_NONE;
}

//==================================================
// PERIODIC LIVE SCALPING STATISTICS
// Prints every 30 evaluated M1 candles.
// Does not change entry conditions or trading decisions.
//==================================================

void XAU_ScalpingPrintLiveStatistics()
{
   if(XAU_ScalpEvaluatedCandles == 0)
      return;

   if(XAU_ScalpEvaluatedCandles - XAU_ScalpLastLiveStatsAt < 30)
      return;

   XAU_ScalpLastLiveStatsAt = XAU_ScalpEvaluatedCandles;

   Print("========== LIVE SCALPING DIAGNOSTICS ==========");
   Print("Evaluated candles: ", (long)XAU_ScalpEvaluatedCandles);
   Print("Trend rejected (M15/H1 disagreement): ",
         (long)XAU_ScalpTrendRejected);

   Print("Volatility rejected (LOW/HIGH/UNKNOWN): ",
         (long)XAU_ScalpVolatilityRejected);
   Print("BUY BB rejected: ", (long)XAU_ScalpBuyBBRejected);
   Print("SELL BB rejected: ", (long)XAU_ScalpSellBBRejected);
   Print("BUY RSI rejected: ", (long)XAU_ScalpBuyRSIRejected);
   Print("SELL RSI rejected: ", (long)XAU_ScalpSellRSIRejected);
   Print("Valid BUY signals: ", (long)XAU_ScalpBuySignals);
   Print("Valid SELL signals: ", (long)XAU_ScalpSellSignals);
   XAU_ScalpPrintTrendDiagnostics();

   Print("================================================");
}

//==================================================
// PRINT SCALPING STATISTICS
//==================================================

void XAU_ScalpingPrintStatistics()
{
   if(XAU_ScalpStatsPrinted)
      return;

   XAU_ScalpStatsPrinted = true;

   Print("========== SCALPING STATISTICS ==========");

   Print(
      "Evaluated candles: ",
      (long)XAU_ScalpEvaluatedCandles
   );

   Print(
      "Trend rejected: ",
      (long)XAU_ScalpTrendRejected
   );

   Print(
      "Bollinger Band rejected: ",
      (long)XAU_ScalpBBRejected
   );

   Print(
      "RSI rejected (total): ",
      (long)XAU_ScalpRSIRejected
   );

   Print("BUY BB rejected: ", (long)XAU_ScalpBuyBBRejected);
   Print("SELL BB rejected: ", (long)XAU_ScalpSellBBRejected);
   Print("BUY RSI rejected: ", (long)XAU_ScalpBuyRSIRejected);
   Print("SELL RSI rejected: ", (long)XAU_ScalpSellRSIRejected);

   Print(
      "BUY signals: ",
      (long)XAU_ScalpBuySignals
   );

   Print(
      "SELL signals: ",
      (long)XAU_ScalpSellSignals
   );

   Print(
      "Total signals: ",
      (long)(
         XAU_ScalpBuySignals +
         XAU_ScalpSellSignals
      )
   );

   XAU_ScalpPrintTrendDiagnostics();

   Print("==========================================");
}

//==================================================
// SHUTDOWN SCALPING ENGINE
//==================================================

void XAU_ScalpingShutdown()
{
   // Print statistics before releasing indicators
   XAU_ScalpingPrintStatistics();

   if(XAU_ScalpBBHandle != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpBBHandle);

   if(XAU_ScalpRSIHandle != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpRSIHandle);

   if(XAU_ScalpM15FastEMA != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpM15FastEMA);

   if(XAU_ScalpM15SlowEMA != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpM15SlowEMA);

   if(XAU_ScalpH1FastEMA != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpH1FastEMA);

   if(XAU_ScalpH1SlowEMA != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpH1SlowEMA);

   if(XAU_ScalpM15ATR != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpM15ATR);

   if(XAU_ScalpH1ATR != INVALID_HANDLE)
      IndicatorRelease(XAU_ScalpH1ATR);

   // Reset handles
   XAU_ScalpBBHandle = INVALID_HANDLE;
   XAU_ScalpRSIHandle = INVALID_HANDLE;

   XAU_ScalpM15FastEMA = INVALID_HANDLE;
   XAU_ScalpM15SlowEMA = INVALID_HANDLE;

   XAU_ScalpH1FastEMA = INVALID_HANDLE;
   XAU_ScalpH1SlowEMA = INVALID_HANDLE;

   XAU_ScalpM15ATR = INVALID_HANDLE;
   XAU_ScalpH1ATR = INVALID_HANDLE;

   Print("[SCALPING] Engine shutdown completed.");
}

#endif
