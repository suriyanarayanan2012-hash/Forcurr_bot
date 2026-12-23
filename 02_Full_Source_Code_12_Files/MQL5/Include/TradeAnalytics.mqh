//+------------------------------------------------------------------+
//| TradeAnalytics.mqh                                               |
//|                                                                  |
//| Trade-level, exit-reason and daily performance analytics for the |
//| Phase 1 XAUUSD scalper.                                          |
//|                                                                  |
//| ANALYTICS ONLY.                                                  |
//| This module never opens, modifies or closes a position, never     |
//| produces or alters a trading decision, and never touches the      |
//| risk-controller, recovery-manager or production Global Variables. |
//| It reads deal history and open-position state and it reports.     |
//|                                                                  |
//| Accounting rules implemented here:                               |
//|  * One completed trade = one MT5 position (DEAL_POSITION_ID).    |
//|  * A position is complete only when its closed volume covers its  |
//|    opened volume. Partial closes are aggregated into that single  |
//|    position and never become separate completed trades.           |
//|  * Net P/L = profit + commission + swap + fee of every deal that  |
//|    belongs to the position, so the entry commission and any       |
//|    separately posted charge are included.                         |
//|  * Only positions whose ENTRY deal carries the EA magic number    |
//|    and the configured trading symbol are counted, so manual       |
//|    trades and other EAs are excluded.                             |
//|  * Records are keyed by position identifier and written to a      |
//|    ledger file, so a restart cannot report the same trade twice.  |
//|  * The market classification is captured when the EA itself opens |
//|    the position. A position that was never captured reports        |
//|    UNKNOWN; the exit-time market state is never substituted.      |
//|                                                                  |
//| Known limitations and measurement-quality rules follow.              |
//|
//| Measurement layer (04B-3H, ledger schema 2):
//|  * Columns 0-19 keep their exact meaning and order. Schema-2
//|    columns are appended, and every new row carries the full
//|    schema plus its schema number. A pre-04B-3H row loads as
//|    schema 1 with XAU_AN_FLAG_LEGACY_ROW, holds no invented
//|    values, and is excluded from every R-multiple statistic.
//|  * Initial SL/TP are recorded only after broker confirmation
//|    (XAU_AnalyticsFinaliseEntryStops). The requested stop pair
//|    is stored separately and never shown as a confirmed stop.
//|    stopsFinalised blocks any later overwrite, so a duplicate
//|    capture cannot rewrite the confirmed stop pair.
//|  * Closed volume, deal counts and the volume-weighted exit
//|    price come from every closing deal, partial closes included,
//|    so net P/L stays position-level.
//|  * Slippage: positive = adverse, negative = favourable. Exit
//|    slippage is computed only for a stop exit with an observed
//|    stop level.
//|  * MFE/MAE come from M1 bars inside the holding period: bar
//|    extremes, not tick extremes, flagged unavailable when the
//|    bars do not cover it. A stop-fill difference alone is a
//|    measurement, never evidence of a broker fault.
//|  * Signal context comes from the live signal calculation and
//|    is accepted only when it is 0..300 s older than the open
//|    time and matches the direction; otherwise it is flagged
//|    unavailable and exit-time values are never substituted.
//|  * Every missing measurement carries its own flag, so an
//|    absent value is never read as a valid zero.  |
//| See the task delivery notes for the exit-reason notes.          |            |
//|
//| Persistence hardening (04B-3L):
//|  * The MQL5 file API has no atomic rename. FileMove() is documented
//|    to copy and delete, and FileOpen(FILE_WRITE) truncates the target
//|    before the first byte is written. Both can destroy the previous
//|    contents if the terminal stops mid-operation, so the state file
//|    is never rewritten in place.
//|  * State save order: write "<state>.tmp" -> verify every write ->
//|    flush/close checked -> reopen and count the rows -> move the
//|    previous primary to "<state>.bak" -> promote the temporary file ->
//|    reopen the promoted primary and count the rows again. The
//|    temporary file is deleted only after the promoted file verified.
//|    A failure at any step keeps the previous valid generation.
//|  * State load order: primary -> temporary -> previous generation ->
//|    account-history reconstruction. Only a file with the state header
//|    and every row parseable is accepted; a partial file is reported
//|    and never loaded as valid.
//|  * Every write, seek, flush and close is checked. A completed trade
//|    whose ledger row could not be written stays pending, is retried,
//|    and is de-duplicated by position id so a retry cannot duplicate it.
//|  * Because the ledger and the state file are shared by the account
//|    login and magic number, two EA instances on one account can write
//|    the same files. No lock is used (a crashed lock would be
//|    permanent). Instead the ledger tail is re-read before a record is
//|    written, and state rows that belong to a still-open position but
//|    are not held in memory are carried forward instead of being
//|    overwritten. This is best-effort only: it is not a mutex, and
//|    running two instances on one account and magic is not supported.
//|  * Stop-reason exits are reported per stop origin (initial stop,
//|    break-even, trailing, other, unavailable). The combined average is
//|    labelled as combined and is never presented as pure stop-loss
//|    slippage, because DEAL_REASON_SL covers every stop type.
//+------------------------------------------------------------------+
#ifndef XAUUSD_TRADE_ANALYTICS_MQH
#define XAUUSD_TRADE_ANALYTICS_MQH

//+------------------------------------------------------------------+
//| Fixed capacities                                                 |
//|                                                                  |
//| The EA trades one position at a time, so these ceilings are far    |
//| above any realistic usage. They exist only to bound memory.        |
//+------------------------------------------------------------------+
#define XAU_ANALYTICS_CLASS_COUNT        6
#define XAU_ANALYTICS_EXIT_COUNT         5
#define XAU_ANALYTICS_MAX_TRADES         5000
#define XAU_ANALYTICS_MAX_STATES         64
#define XAU_ANALYTICS_MAX_DAYS           1000
#define XAU_ANALYTICS_MAX_AGGS           2048
#define XAU_ANALYTICS_MAX_DEALS          20000
#define XAU_ANALYTICS_SCAN_SECONDS       60
#define XAU_ANALYTICS_STATE_SAVE_SECONDS 600

//+------------------------------------------------------------------+
//| Exit categories (stable codes used in the ledger and the report)  |
//+------------------------------------------------------------------+
#define XAU_AN_EXIT_TP       0
#define XAU_AN_EXIT_SL       1
#define XAU_AN_EXIT_BE       2
#define XAU_AN_EXIT_TRAIL    3
#define XAU_AN_EXIT_OTHER    4

//+------------------------------------------------------------------+
//| Stop-origin codes: which stop closed a stop-loss exit            |
//+------------------------------------------------------------------+
#define XAU_AN_SL_ORIGIN_UNKNOWN   0
#define XAU_AN_SL_ORIGIN_ENTRY     1
#define XAU_AN_SL_ORIGIN_BREAKEVEN 2
#define XAU_AN_SL_ORIGIN_TRAILING  3
#define XAU_AN_SL_ORIGIN_OTHER     4

//+------------------------------------------------------------------+
//| Record flags                                                     |
//+------------------------------------------------------------------+
#define XAU_AN_FLAG_SL_FROM_PRICE  2
#define XAU_AN_FLAG_STOPOUT        4
#define XAU_AN_FLAG_CLASS_UNKNOWN  8
// Measurement-quality flags. A measurement that could not be taken is always
// flagged, so it can never be read as a valid zero by a later analysis.
#define XAU_AN_FLAG_ENTRY_CTX_MISSING     16
#define XAU_AN_FLAG_INITIAL_STOPS_MISSING 32
#define XAU_AN_FLAG_MFE_UNAVAILABLE       64
#define XAU_AN_FLAG_SLIP_UNAVAILABLE      128
#define XAU_AN_FLAG_LEGACY_ROW            256
#define XAU_AN_FLAG_PARTIAL_CLOSED        512
#define XAU_AN_FLAG_RISK_UNKNOWN          1024
// The observed stop trajectory contradicts the EA stop-management rules
// (a stop that only ever moves in the profit direction). The exit is then
// reported with an unproven stop origin instead of a guess.
#define XAU_AN_FLAG_STOP_TRAJECTORY_ODD   2048

// Number of buckets used by the stop-origin slippage report: unknown, entry
// stop, break-even, trailing, protective-other. The bucket index equals the
// XAU_AN_SL_ORIGIN_* code, so the report can never mix two origins.
#define XAU_AN_SLIP_CATEGORY_COUNT 5

// Ledger schema written by this build. Rows restored from an older ledger keep
// schema 1 and are excluded from every statistic that needs the new fields.
#define XAU_AN_SCHEMA_VERSION 2
#define XAU_AN_LEDGER_FIELDS  63
#define XAU_AN_LEDGER_SCHEMA_INDEX 62

// Oldest signal bar that may still be attributed to an entry. The signal is
// produced on a completed M1 bar and the position opens seconds later, so a
// wider gap means the context does not describe this entry.
#define XAU_AN_SIGNAL_CONTEXT_MAX_AGE 300

// State-file name suffixes. The verified write target and the previous valid
// generation live next to the primary state file, so a save never has to
// truncate the file it is replacing and no extra ledger is created.
#define XAU_AN_STATE_SUFFIX_TMP ".tmp"
#define XAU_AN_STATE_SUFFIX_BAK ".bak"

//+------------------------------------------------------------------+
//| Analytics inputs                                                 |
//|                                                                  |
//| These inputs only control reporting. They cannot enable, disable |
//| or change any trading, risk or exit rule of the EA.              |
//+------------------------------------------------------------------+
input bool   InpAnalyticsEnabled            = true;
input bool   InpAnalyticsWriteCsv           = true;
input bool   InpAnalyticsLogEachTrade       = true;
input int    InpAnalyticsLookbackDays       = 90;
input double InpAnalyticsBreakevenTolerance = 0.01;

//+------------------------------------------------------------------+
//| Module state                                                     |
//+------------------------------------------------------------------+
bool     XAU_AnInitialized       = false;
string   XAU_AnSymbol            = "";
ulong    XAU_AnMagic             = 0;
double   XAU_AnBreakEvenOffset   = 0.0;
double   XAU_AnInitialStopPoints = 0.0;
int      XAU_AnBahrainHours      = 3;
int      XAU_AnServerGmtSeconds  = 0;
int      XAU_AnTrendState        = 5;
bool     XAU_AnHistoryComplete   = true;
int      XAU_AnPartialSkipped    = 0;
// No extra scan cursor is needed: the ledger itself is the cursor, because a
// position that is already recorded is skipped by identifier.
// Scan pacing is defined by XAU_ANALYTICS_SCAN_SECONDS above.
int      XAU_AnLastOpenCount     = 0;
datetime XAU_AnLastScan          = 0;
datetime XAU_AnLastObserve       = 0;
datetime XAU_AnLastStateSave     = 0;
datetime XAU_AnLastReportDay     = 0;
bool     XAU_AnStateDirty        = false;
bool     XAU_AnLedgerWritable    = true;
bool     XAU_AnDedupeUnavailable = false;
bool     XAU_AnDedupeNotDurable  = false;
string   XAU_AnTradesFile        = "";
string   XAU_AnStateFile         = "";
// --- Storage isolation (R4 Step 1b) --------------------------------
// A Strategy Tester run stores its ledger in the shared Common folder under a
// run-specific file name, so monthly runs cannot truncate each other and a
// tester run can never touch the live ledger. The live ledger keeps its
// historical name inside the terminal's own MQL5\Files folder.
// XAU_AnTesterMode and XAU_AnCommonStorage are set once in
// XAU_AnalyticsInitialize() and never change during the session.
// XAU_AnOptimizationMode refuses every analytics file write: an optimisation
// pass has no meaningful ledger and must not spend time on file I/O.
bool     XAU_AnTesterMode        = false;
bool     XAU_AnCommonStorage     = false;
bool     XAU_AnOptimizationMode  = false;

// --- Persistence state (04B-3L) ------------------------------------
// XAU_AnStateFileTmp is the verified write target and XAU_AnStateFileBak
// keeps the previous valid generation. XAU_AnStatePrimaryValid is true only
// after the primary file was either loaded successfully or replaced and
// read back successfully, so a corrupt primary is never promoted over the
// backup generation.
string   XAU_AnStateFileTmp      = "";
string   XAU_AnStateFileBak      = "";
bool     XAU_AnStatePrimaryValid = false;
long     XAU_AnLedgerKnownSize   = -1;

// Persistence counters. They only feed the report and never influence a
// trading, risk or exit decision.
int      XAU_AnStateSaveOk       = 0;
// Set when any chunk of the temporary state file could not be written.
bool     XAU_AnStateWriteFailed  = false;
int      XAU_AnStateSaveFail     = 0;
int      XAU_AnLedgerWriteOk     = 0;
int      XAU_AnLedgerWriteFail   = 0;
int      XAU_AnLedgerPending     = 0;
int      XAU_AnDuplicateBlocked  = 0;
// Result of the last XAU_AnAppendLedgerFile() call. The append helper keeps
// its original void signature; durability is published through this flag.
bool     XAU_AnLastAppendOk      = false;
int      XAU_AnRecoveryCount     = 0;
int      XAU_AnForeignRowsKept   = 0;

//+------------------------------------------------------------------+
//| Completed-trade record (simple structure: numeric fields only)   |
//+------------------------------------------------------------------+
struct XAU_AnTradeRec
{
   long     posId;        // DEAL_POSITION_ID / POSITION_IDENTIFIER
   datetime openTime;     // server time of the entry deal
   datetime closeTime;    // server time of the last closing deal
   int      dir;           // +1 = BUY, -1 = SELL
   double   volume;        // total opened volume
   double   openPrice;
   double   closePrice;
   double   profit;        // sum of DEAL_PROFIT
   double   commission;    // sum of DEAL_COMMISSION
   double   swap;          // sum of DEAL_SWAP
   double   fee;           // sum of DEAL_FEE
   double   net;           // profit + commission + swap + fee
   int      exitCode;      // XAU_AN_EXIT_*
   int      slOrigin;      // XAU_AN_SL_ORIGIN_*
   int      dealReason;    // raw ENUM_DEAL_REASON of the last closing deal
   int      klass;         // XAU_REGIME_TREND_STATE value captured at entry
   datetime bahrainDay;    // Bahrain trading day (day start) of completion
   int      flags;         // XAU_AN_FLAG_*

   // --- 04B-3H measurements (ledger schema 2) ------------------------
   // Measured at entry, at exit, or derived from the position's own deals.
   // A zero in any of these fields is only valid when the matching flag in
   // "flags" does not report the measurement as unavailable.
   long     ticket;          // MT5 position ticket (equals posId on this build)
   double   initialSL;       // broker-confirmed initial stop loss
   double   initialTP;       // broker-confirmed initial take profit
   double   requestedSL;     // stop loss sent with the entry request
   double   requestedTP;     // take profit sent with the entry request
   double   firstSL;         // first stop level observed after finalisation
   double   lastSL;          // last observed stop level
   int      stopMods;        // observed stop-level changes after finalisation
   double   outVolume;       // total closed volume
   int      outDeals;        // closing deals: partial closes + final exit
   int      partialCount;    // closing deals before the final exit
   int      deals;           // every deal of the position
   double   vwapExit;        // volume-weighted average exit price
   double   entrySlipPts;    // + adverse / - favourable
   double   exitSlipPts;     // stop-loss exits only, + adverse / - favourable
   double   spreadEntryPts;  // spread at execution time
   double   mfePts;          // maximum favourable excursion (M1 bars)
   double   maePts;          // maximum adverse excursion (M1 bars)
   double   mfeR;            // MFE / initial risk, needs initialSL
   double   maeR;            // MAE / initial risk, needs initialSL
   int      timeInTradeSec;  // closeTime - openTime
   double   riskMoney;       // risk at the requested stop, account currency
   int      entryRetcode;    // return code of the entry request
   int      entryLatencyMs;  // signal-to-accept latency, -1 = not measured
   datetime signalBarTime;   // completed M1 bar the context belongs to
   double   bbUpper;         // ---- signal-time context ----
   double   bbLower;
   double   bbMid;
   double   rsi;
   double   emaM15Fast;
   double   emaM15Slow;
   double   emaH1Fast;
   double   emaH1Slow;
   int      trendDir;        // +1 / -1 / 0 from the trend classification
   double   m15Sep;          // EMA separation / M15 ATR14
   double   h1Sep;           // EMA separation / H1 ATR14
   double   m15Slope;        // EMA200 slope / M15 ATR14
   double   h1Slope;         // EMA200 slope / H1 ATR14
   double   m15Atr;
   double   h1Atr;
   int      volState;        // XAU_REGIME_VOL_STATE at entry
   double   volRatio;        // BB width / 100-bar median width
   // Runtime-only flag, never written to the ledger: false while a
   // completed trade is held in memory but its ledger row could not be
   // written yet.
   bool     persisted;

   int      schema;          // ledger schema version of this row
};

//+------------------------------------------------------------------+
//| Deal aggregation per position during one history scan            |
//+------------------------------------------------------------------+
struct XAU_AnAgg
{
   long     posId;
   double   volIn;
   double   volOut;
   double   profit;
   double   commission;
   double   swap;
   double   fee;
   datetime firstIn;
   datetime lastOut;
   double   openPrice;
   double   closePrice;
   int      dir;
   int      lastOutReason;
   ulong    lastOutDeal;
   double   outValue;      // sum of price * volume over closing deals
   int      outDeals;      // number of closing deals (partials + final exit)
   int      entryOwned;    // entry deal carried EA magic + configured symbol
   int      deals;
};

//+------------------------------------------------------------------+
//| Per-position state used for exit attribution and restart safety  |
//+------------------------------------------------------------------+
struct XAU_AnPosState
{
   long     posId;
   datetime openTime;
   int      dir;
   double   openPrice;
   double   lastSL;
   int      klass;
   int      captured;      // 1 = classification captured when the EA opened it

   // --- 04B-3H entry snapshot (persisted in the state file) -----------
   // stopsFinalised is the guard that separates a provisional request from
   // the stops the broker actually confirmed.
   double   initialSL;
   double   initialTP;
   int      stopsFinalised;
   double   firstSL;
   int      stopMods;        // observed stop changes after finalisation
   double   requestedSL;
   double   requestedTP;
   double   expectedEntry;
   double   spreadPoints;
   double   volume;
   double   riskMoney;
   int      entryRetcode;
   int      entryLatencyMs;  // -1 = not measured
   int      ctxValid;        // 1 = signal context belongs to this entry
   datetime signalBarTime;
   double   bbUpper;
   double   bbLower;
   double   bbMid;
   double   rsi;
   double   emaM15Fast;
   double   emaM15Slow;
   double   emaH1Fast;
   double   emaH1Slow;
   int      trendDir;
   double   m15Sep;
   double   h1Sep;
   double   m15Slope;
   double   h1Slope;
   double   m15Atr;
   double   h1Atr;
   int      volState;
   double   volRatio;
};

//+------------------------------------------------------------------+
//| Daily aggregation bucket                                         |
//+------------------------------------------------------------------+
struct XAU_AnDayAgg
{
   datetime day;
   int      total;
   int      buys;
   int      sells;
   int      wins;
   int      losses;
   int      breakeven;
   int      exitTp;
   int      exitSl;
   int      exitBe;
   int      exitTrail;
   int      exitOther;
   double   net;
};

XAU_AnTradeRec  XAU_AnTrades[];
XAU_AnAgg       XAU_AnAggs[];
XAU_AnPosState  XAU_AnStates[];
XAU_AnDayAgg    XAU_AnDays[];

//+------------------------------------------------------------------+
//| Signal-time context published by the scalping engine             |
//|                                                                  |
//| The values are the ones the signal calculation actually used for  |
//| the completed M1 bar. Nothing is recalculated here, so a stored    |
//| snapshot can never become a different bar's measurement.          |
//+------------------------------------------------------------------+
struct XAU_AnSignalCtx
{
   int      valid;         // 1 = a context is available for consumption
   int      signal;        // +1 = BUY, -1 = SELL
   datetime barTime;       // completed M1 bar the values belong to
   double   bbUpper;
   double   bbLower;
   double   bbMid;
   double   rsi;
   double   emaM15Fast;
   double   emaM15Slow;
   double   emaH1Fast;
   double   emaH1Slow;
   int      trendDir;
   double   m15Sep;
   double   h1Sep;
   double   m15Slope;
   double   h1Slope;
   double   m15Atr;
   double   h1Atr;
   int      volState;
   double   volRatio;
};

//+------------------------------------------------------------------+
//| Execution facts of the entry request                             |
//|                                                                  |
//| Published by the trade manager immediately after the broker       |
//| accepts the order and consumed once by the entry capture, so an   |
//| execution can never be attached to a different position.          |
//+------------------------------------------------------------------+
struct XAU_AnEntryExec
{
   int      valid;         // 1 = facts available for consumption
   datetime noteTime;
   int      signal;
   double   expectedEntry;
   double   requestedSL;
   double   requestedTP;
   double   spreadPoints;
   double   volume;
   double   riskMoney;
   int      retcode;
   int      latencyMs;     // -1 = not measured
};

XAU_AnSignalCtx XAU_AnSignalContext;
XAU_AnEntryExec XAU_AnEntryExecution;

//+------------------------------------------------------------------+
//| Text helpers                                                     |
//+------------------------------------------------------------------+
string XAU_AnClassName(const int state)
{
   switch(state)
   {
      case 0:
         return "STRONG_BULLISH";
      case 1:
         return "STRONG_BEARISH";
      case 2:
         return "RANGING";
      case 3:
         return "WEAK_TREND";
      case 4:
         return "CONFLICTING";
   }

   return "UNKNOWN";
}

string XAU_AnExitName(const int exitCode)
{
   switch(exitCode)
   {
      case XAU_AN_EXIT_TP:
         return "TAKE_PROFIT";
      case XAU_AN_EXIT_SL:
         return "STOP_LOSS";
      case XAU_AN_EXIT_BE:
         return "BREAK_EVEN";
      case XAU_AN_EXIT_TRAIL:
         return "TRAILING_STOP";
   }

   return "OTHER";
}

string XAU_AnStopOriginName(const int origin)
{
   switch(origin)
   {
      case XAU_AN_SL_ORIGIN_ENTRY:
         return "ENTRY_STOP";
      case XAU_AN_SL_ORIGIN_BREAKEVEN:
         return "BREAK_EVEN";
      case XAU_AN_SL_ORIGIN_TRAILING:
         return "TRAILING";
      case XAU_AN_SL_ORIGIN_OTHER:
         return "PROTECTIVE_OTHER";
   }

   return "UNKNOWN";
}

string XAU_AnPercentText(const int part, const int total)
{
   if(total <= 0)
      return "n/a";

   return DoubleToString((100.0 * (double)part) / (double)total, 2) + "%";
}

// A percentage that depends on a complete history is never presented as a
// confirmed result when the history read was incomplete.
string XAU_AnRateText(const int part, const int total)
{
   if(!XAU_AnHistoryComplete)
      return "n/a (history incomplete)";

   return XAU_AnPercentText(part, total);
}

string XAU_AnMoney(const double value)
{
   return DoubleToString(value, 2);
}

int XAU_AnPriceDigits()
{
   int digits = (int)SymbolInfoInteger(XAU_AnSymbol, SYMBOL_DIGITS);

   if(digits <= 0)
      digits = 5;

   return digits;
}

//+------------------------------------------------------------------+
//| Bahrain trading day of a server-time instant                     |
//|                                                                  |
//| The day boundary mirrors the existing risk controller: the        |
//| Bahrain clock is GMT + InpBahrainUtcOffsetHours and the day key   |
//| is the calendar date of that clock (XAU_BahrainNow /             |
//| XAU_BahrainDayKey). Deal times are server time, so the derived    |
//| server-to-GMT offset is removed first.                            |
//+------------------------------------------------------------------+
datetime XAU_AnBahrainDayStart(const datetime serverTime)
{
   long shifted = (long)serverTime;

   shifted -= (long)XAU_AnServerGmtSeconds;
   shifted += (long)XAU_AnBahrainHours * 3600;

   MqlDateTime dt;

   if(!TimeToStruct((datetime)shifted, dt))
      return 0;

   dt.hour = 0;
   dt.min  = 0;
   dt.sec  = 0;

   return StructToTime(dt);
}

//+------------------------------------------------------------------+
//| Symbol matching with broker-suffix tolerance                     |
//|                                                                  |
//| Only an exact match, or the configured symbol followed by a       |
//| broker suffix separator, is accepted. A different instrument      |
//| that merely contains the configured name is rejected.             |
//+------------------------------------------------------------------+
bool XAU_AnSymbolMatches(const string otherSymbol)
{
   if(otherSymbol == XAU_AnSymbol)
      return true;

   int configuredLength = StringLen(XAU_AnSymbol);

   if(configuredLength <= 0 || StringLen(otherSymbol) <= configuredLength)
      return false;

   if(StringFind(otherSymbol, XAU_AnSymbol) != 0)
      return false;

   ushort separator = StringGetCharacter(otherSymbol, configuredLength);

   if(separator != '.' && separator != '_' && separator != '-')
      return false;

   static bool aliasLogged = false;

   if(!aliasLogged)
   {
      aliasLogged = true;

      Print("[ANALYTICS] NOTE: broker symbol suffix detected.",
            " ConfiguredSymbol=", XAU_AnSymbol,
            " HistorySymbol=", otherSymbol,
            " is treated as the configured trading symbol.");
   }

   return true;
}

//+------------------------------------------------------------------+
//| Position-state array helpers                                     |
//+------------------------------------------------------------------+
int XAU_AnFindState(const long posId)
{
   for(int i = ArraySize(XAU_AnStates) - 1; i >= 0; i--)
   {
      if(XAU_AnStates[i].posId == posId)
         return i;
   }

   return -1;
}

int XAU_AnCreateState(const long posId)
{
   int size = ArraySize(XAU_AnStates);

   if(size >= XAU_ANALYTICS_MAX_STATES)
      return -1;

   if(ArrayResize(XAU_AnStates, size + 1) != size + 1)
      return -1;

   XAU_AnStates[size].posId     = posId;
   XAU_AnStates[size].openTime  = 0;
   XAU_AnStates[size].dir       = 0;
   XAU_AnStates[size].openPrice = 0.0;
   XAU_AnStates[size].lastSL    = 0.0;
   XAU_AnStates[size].klass     = 5;
   XAU_AnStates[size].captured  = 0;
   XAU_AnStates[size].initialSL      = 0.0;
   XAU_AnStates[size].initialTP      = 0.0;
   XAU_AnStates[size].stopsFinalised = 0;
   XAU_AnStates[size].firstSL        = 0.0;
   XAU_AnStates[size].stopMods       = 0;
   XAU_AnStates[size].requestedSL    = 0.0;
   XAU_AnStates[size].requestedTP    = 0.0;
   XAU_AnStates[size].expectedEntry  = 0.0;
   XAU_AnStates[size].spreadPoints   = 0.0;
   XAU_AnStates[size].volume         = 0.0;
   XAU_AnStates[size].riskMoney      = 0.0;
   XAU_AnStates[size].entryRetcode   = 0;
   XAU_AnStates[size].entryLatencyMs = -1;
   XAU_AnStates[size].ctxValid       = 0;
   XAU_AnStates[size].signalBarTime  = 0;
   XAU_AnStates[size].bbUpper        = 0.0;
   XAU_AnStates[size].bbLower        = 0.0;
   XAU_AnStates[size].bbMid          = 0.0;
   XAU_AnStates[size].rsi            = 0.0;
   XAU_AnStates[size].emaM15Fast     = 0.0;
   XAU_AnStates[size].emaM15Slow     = 0.0;
   XAU_AnStates[size].emaH1Fast      = 0.0;
   XAU_AnStates[size].emaH1Slow      = 0.0;
   XAU_AnStates[size].trendDir       = 0;
   XAU_AnStates[size].m15Sep         = 0.0;
   XAU_AnStates[size].h1Sep          = 0.0;
   XAU_AnStates[size].m15Slope       = 0.0;
   XAU_AnStates[size].h1Slope        = 0.0;
   XAU_AnStates[size].m15Atr         = 0.0;
   XAU_AnStates[size].h1Atr          = 0.0;
   XAU_AnStates[size].volState       = 3;
   XAU_AnStates[size].volRatio       = 0.0;

   return size;
}

void XAU_AnRemoveState(const long posId)
{
   int index = XAU_AnFindState(posId);

   if(index < 0)
      return;

   int last = ArraySize(XAU_AnStates) - 1;

   if(index != last)
      XAU_AnStates[index] = XAU_AnStates[last];

   ArrayResize(XAU_AnStates, last);

   XAU_AnStateDirty = true;
}

//+------------------------------------------------------------------+
//| Ledger file naming and header                                    |
//+------------------------------------------------------------------+
string XAU_AnAccountKey()
{
   return IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)) +
          "_" + IntegerToString((long)XAU_AnMagic);
}

//+------------------------------------------------------------------+
//| Ledger storage isolation (R4 Step 1b)                            |
//|                                                                  |
//| Tester runs write their ledger into the shared Common folder      |
//| under a run-specific name. The live ledger keeps MQL5\Files.      |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Folder flag for analytics files (tester ledger only)           |
//|                                                                  |
//| FILE_COMMON is applied to the ledger of a Strategy Tester run     |
//| only. The live ledger, the live state file and every state-file    |
//| operation keep the historical MQL5\Files location, so production   |
//| analytics are never redirected into the shared folder.            |
//+------------------------------------------------------------------+
int XAU_AnStorageFlag()
{
   return (XAU_AnCommonStorage ? (int)FILE_COMMON : 0);
}

//+------------------------------------------------------------------+
//| File-open flags with the intended storage folder applied          |
//+------------------------------------------------------------------+
int XAU_AnOpenFlags(const int flags)
{
   return flags | XAU_AnStorageFlag();
}

//+------------------------------------------------------------------+
//| Unique, reproducible identifier for one Strategy Tester run       |
//|                                                                  |
//| The model start time is what the tester supplies to OnInit, so the |
//| first part identifies the tested period: two monthly runs never    |
//| produce the same key even when they are started on the same day.   |
//| The real computer clock is appended so a repeated run of the same  |
//| period becomes its own file instead of truncating the previous     |
//| one. Only a tester run ever uses this key; the live file name has  |
//| no suffix and therefore cannot be reached by this code path.       |
//+------------------------------------------------------------------+
string XAU_AnRunStamp()
{
   datetime modelStart = TimeCurrent();

   if(modelStart <= 0)
      modelStart = TimeTradeServer();

   MqlDateTime model;

   if(!TimeToStruct(modelStart, model))
   {
      model.year = 0;
      model.mon  = 0;
      model.day  = 0;
   }

   MqlDateTime real;

   TimeToStruct(TimeLocal(), real);

   return StringFormat("%04d%02d%02d", model.year, model.mon, model.day) +
          "_" + StringFormat("%04d%02d%02d%02d%02d%02d",
                             real.year, real.mon, real.day,
                             real.hour, real.min, real.sec);
}

//+------------------------------------------------------------------+
//| Remove line-ending characters read back from a text file          |
//|                                                                  |
//| Text mode can return the carriage return of a CRLF pair as part    |
//| of the line, which would make StringToTime() reject a timestamp.   |
//+------------------------------------------------------------------+
string XAU_AnTrimLine(const string source)
{
   string result = source;

   while(StringLen(result) > 0)
   {
      ushort lastCharacter = StringGetCharacter(result, StringLen(result) - 1);

      if(lastCharacter != '\r' && lastCharacter != '\n' && lastCharacter != ' ')
         break;

      result = StringSubstr(result, 0, StringLen(result) - 1);
   }

   return result;
}

//+------------------------------------------------------------------+
//| Backward-compatible field readers                                |
//|                                                                  |
//| Ledger and state rows written by an older build are shorter than  |
//| the current schema. A missing column is never read as a valid     |
//| measurement: these helpers return 0 and the caller flags the      |
//| field as unavailable.                                             |
//+------------------------------------------------------------------+
double XAU_AnFieldDouble(const string &fields[], const int index)
{
   if(index < 0 || index >= ArraySize(fields))
      return 0.0;

   return StringToDouble(fields[index]);
}

long XAU_AnFieldLong(const string &fields[], const int index)
{
   if(index < 0 || index >= ArraySize(fields))
      return 0;

   return StringToInteger(fields[index]);
}

datetime XAU_AnFieldTime(const string &fields[], const int index)
{
   if(index < 0 || index >= ArraySize(fields))
      return 0;

   return StringToTime(fields[index]);
}

//+------------------------------------------------------------------+
//| Symbol point, used by every distance measurement                 |
//+------------------------------------------------------------------+
double XAU_AnSymbolPoint()
{
   double point = SymbolInfoDouble(XAU_AnSymbol, SYMBOL_POINT);

   if(point <= 0.0 || !MathIsValidNumber(point))
      return 0.0;

   return point;
}

//+------------------------------------------------------------------+
//| Slippage, one documented convention for every measurement:       |
//|   positive = adverse to the position                             |
//|   negative = favourable to the position                          |
//+------------------------------------------------------------------+
double XAU_AnEntrySlippagePoints(const int direction,
                                 const double fillPrice,
                                 const double expectedPrice)
{
   if(direction == 0 || fillPrice <= 0.0 || expectedPrice <= 0.0)
      return 0.0;

   double point = XAU_AnSymbolPoint();

   if(point <= 0.0)
      return 0.0;

   double difference = (direction > 0) ? (fillPrice - expectedPrice)
                                       : (expectedPrice - fillPrice);

   return difference / point;
}

double XAU_AnExitSlippagePoints(const int direction,
                                const int dealReason,
                                const double stopPrice,
                                const double fillPrice)
{
   // Only a stop-loss exit carries a requested price that can be associated
   // with the fill. Nothing is inferred for any other exit reason.
   if(dealReason != DEAL_REASON_SL || direction == 0 ||
      stopPrice <= 0.0 || fillPrice <= 0.0)
      return 0.0;

   double point = XAU_AnSymbolPoint();

   if(point <= 0.0)
      return 0.0;

   double difference = (direction > 0) ? (stopPrice - fillPrice)
                                       : (fillPrice - stopPrice);

   return difference / point;
}

//+------------------------------------------------------------------+
//| MFE / MAE from completed M1 bars                                 |
//|                                                                  |
//| Bar extremes are not tick extremes: a wick that formed and was    |
//| repaired inside one M1 bar is measured once, at that bar's own    |
//| high or low. When the series does not cover the whole holding     |
//| period, the measurement is reported unavailable instead of being  |
//| silently truncated.                                               |
//+------------------------------------------------------------------+
bool XAU_AnComputeExcursion(const datetime openTime,
                            const datetime closeTime,
                            const double openPrice,
                            const int direction,
                            double &mfePoints,
                            double &maePoints)
{
   mfePoints = 0.0;
   maePoints = 0.0;

   if(openTime <= 0 || closeTime <= 0 || closeTime < openTime)
      return false;

   if(openPrice <= 0.0 || direction == 0)
      return false;

   double point = XAU_AnSymbolPoint();

   if(point <= 0.0)
      return false;

   datetime from = (openTime > 60 ? openTime - 60 : 0);

   MqlRates rates[];

   int copied = CopyRates(XAU_AnSymbol, PERIOD_M1, from, closeTime, rates);

   if(copied <= 0)
      return false;

   double   highest  = rates[0].high;
   double   lowest   = rates[0].low;
   datetime earliest = rates[0].time;
   datetime latest   = rates[0].time;

   for(int i = 0; i < copied; i++)
   {
      if(!MathIsValidNumber(rates[i].high) ||
         !MathIsValidNumber(rates[i].low))
         return false;

      if(rates[i].high > highest)
         highest = rates[i].high;

      if(rates[i].low < lowest)
         lowest = rates[i].low;

      if(rates[i].time < earliest)
         earliest = rates[i].time;

      if(rates[i].time > latest)
         latest = rates[i].time;
   }

   if(earliest > openTime)
      return false;

   if(latest + 60 < closeTime)
      return false;

   if(highest < lowest)
      return false;

   if(direction > 0)
   {
      mfePoints = (highest - openPrice) / point;
      maePoints = (openPrice - lowest) / point;
   }
   else
   {
      mfePoints = (openPrice - lowest) / point;
      maePoints = (highest - openPrice) / point;
   }

   if(mfePoints < 0.0)
      mfePoints = 0.0;

   if(maePoints < 0.0)
      maePoints = 0.0;

   return true;
}

string XAU_AnLedgerHeader()
{
   return "#posId;magic;symbol;dir;volume;openTimeServer;closeTimeServer;" +
          "openPrice;closePrice;profit;commission;swap;fee;net;" +
          "exitCode;slOrigin;dealReason;class;bahrainDay;flags;" +
          // Schema 2 columns, appended only. Columns 0-19 keep their meaning
          // and order so an existing 20-column ledger stays readable.
          "ticket;initialSL;initialTP;requestedSL;requestedTP;" +
          "firstSL;lastSL;stopMods;" +
          "outVolume;outDeals;partialCount;deals;vwapExit;" +
          "entrySlipPts;exitSlipPts;spreadEntryPts;" +
          "mfePts;maePts;mfeR;maeR;timeInTradeSec;" +
          "riskMoney;entryRetcode;entryLatencyMs;" +
          "signalBarTime;bbUpper;bbLower;bbMid;rsi;" +
          "emaM15Fast;emaM15Slow;emaH1Fast;emaH1Slow;trendDir;" +
          "m15Sep;h1Sep;m15Slope;h1Slope;m15Atr;h1Atr;" +
          "volState;volRatio;schema";
}

//+------------------------------------------------------------------+
//| One ledger line (20 fields, ';' separated, never quoted)         |
//+------------------------------------------------------------------+
string XAU_AnRecordLine(const XAU_AnTradeRec &rec)
{
   return IntegerToString(rec.posId) + ";" +
          IntegerToString((long)XAU_AnMagic) + ";" +
          XAU_AnSymbol + ";" +
          IntegerToString(rec.dir) + ";" +
          DoubleToString(rec.volume, 2) + ";" +
          TimeToString(rec.openTime, TIME_DATE | TIME_SECONDS) + ";" +
          TimeToString(rec.closeTime, TIME_DATE | TIME_SECONDS) + ";" +
          DoubleToString(rec.openPrice, 5) + ";" +
          DoubleToString(rec.closePrice, 5) + ";" +
          DoubleToString(rec.profit, 2) + ";" +
          DoubleToString(rec.commission, 2) + ";" +
          DoubleToString(rec.swap, 2) + ";" +
          DoubleToString(rec.fee, 2) + ";" +
          DoubleToString(rec.net, 2) + ";" +
          IntegerToString(rec.exitCode) + ";" +
          IntegerToString(rec.slOrigin) + ";" +
          IntegerToString(rec.dealReason) + ";" +
          IntegerToString(rec.klass) + ";" +
          TimeToString(rec.bahrainDay, TIME_DATE) + ";" +
          IntegerToString(rec.flags) + ";" +
          IntegerToString(rec.ticket) + ";" +
          DoubleToString(rec.initialSL, 5) + ";" +
          DoubleToString(rec.initialTP, 5) + ";" +
          DoubleToString(rec.requestedSL, 5) + ";" +
          DoubleToString(rec.requestedTP, 5) + ";" +
          DoubleToString(rec.firstSL, 5) + ";" +
          DoubleToString(rec.lastSL, 5) + ";" +
          IntegerToString(rec.stopMods) + ";" +
          DoubleToString(rec.outVolume, 2) + ";" +
          IntegerToString(rec.outDeals) + ";" +
          IntegerToString(rec.partialCount) + ";" +
          IntegerToString(rec.deals) + ";" +
          DoubleToString(rec.vwapExit, 5) + ";" +
          DoubleToString(rec.entrySlipPts, 1) + ";" +
          DoubleToString(rec.exitSlipPts, 1) + ";" +
          DoubleToString(rec.spreadEntryPts, 1) + ";" +
          DoubleToString(rec.mfePts, 1) + ";" +
          DoubleToString(rec.maePts, 1) + ";" +
          DoubleToString(rec.mfeR, 2) + ";" +
          DoubleToString(rec.maeR, 2) + ";" +
          IntegerToString(rec.timeInTradeSec) + ";" +
          DoubleToString(rec.riskMoney, 2) + ";" +
          IntegerToString(rec.entryRetcode) + ";" +
          IntegerToString(rec.entryLatencyMs) + ";" +
          TimeToString(rec.signalBarTime, TIME_DATE | TIME_SECONDS) + ";" +
          DoubleToString(rec.bbUpper, 5) + ";" +
          DoubleToString(rec.bbLower, 5) + ";" +
          DoubleToString(rec.bbMid, 5) + ";" +
          DoubleToString(rec.rsi, 2) + ";" +
          DoubleToString(rec.emaM15Fast, 5) + ";" +
          DoubleToString(rec.emaM15Slow, 5) + ";" +
          DoubleToString(rec.emaH1Fast, 5) + ";" +
          DoubleToString(rec.emaH1Slow, 5) + ";" +
          IntegerToString(rec.trendDir) + ";" +
          DoubleToString(rec.m15Sep, 2) + ";" +
          DoubleToString(rec.h1Sep, 2) + ";" +
          DoubleToString(rec.m15Slope, 2) + ";" +
          DoubleToString(rec.h1Slope, 2) + ";" +
          DoubleToString(rec.m15Atr, 2) + ";" +
          DoubleToString(rec.h1Atr, 2) + ";" +
          IntegerToString(rec.volState) + ";" +
          DoubleToString(rec.volRatio, 2) + ";" +
          IntegerToString(rec.schema);
}

//+------------------------------------------------------------------+
//| Recreate the ledger file with its header                         |
//+------------------------------------------------------------------+
// Truncates the ledger and writes a verified header row.
//==================================================================
// 04B-3L persistence engine
//
// MQL5 exposes no atomic rename: FileMove() is documented as a copy plus
// delete, and FileOpen(FILE_WRITE) truncates before the first byte lands.
// The state file is therefore never rewritten in place. A verified
// temporary file is created first, the previous primary is kept as a
// generation, and the replacement is accepted only after the promoted file
// has been read back with the expected record count.
//
// Nothing in this block influences trading: it is called from the analytics
// scan, the entry capture and the shutdown handler only.
//==================================================================
string XAU_AnSourceStateFile    = "";
int    XAU_AnSourceStateRecords = 0;

//+------------------------------------------------------------------+
//| Checked close: FileClose() is void, so the outcome is read from   |
//| GetLastError() around the call.                                  |
//+------------------------------------------------------------------+
bool XAU_AnCloseChecked(const int handle,
                        const string fileName,
                        const string stage)
{
   if(handle == INVALID_HANDLE)
      return false;

   ResetLastError();
   FileClose(handle);

   int error = GetLastError();

   if(error != 0)
   {
      Print("[ANALYTICS] PERSIST ERROR: close failed at ", stage,
            " | File=", fileName, " | Error=", error);
      return false;
   }

   return true;
}

long XAU_AnFileSizeOf(const string fileName)
{
   if(!FileIsExist(fileName, XAU_AnStorageFlag()))
      return -1;

   int handle = FileOpen(fileName, XAU_AnOpenFlags(FILE_READ | FILE_BIN));

   if(handle == INVALID_HANDLE)
      return -1;

   ulong size = FileSize(handle);

   XAU_AnCloseChecked(handle, fileName, "size probe");

   return (long)size;
}

//+------------------------------------------------------------------+
//| Checked text write                                               |
//|                                                                  |
//| FileWriteString() returns the number of bytes written and 0 when  |
//| the write failed, so a zero result is always treated as failure.  |
//| The authoritative check is the read-back performed by the callers, |
//| because the byte count depends on the text translation applied.   |
//+------------------------------------------------------------------+
bool XAU_AnWriteTextChecked(const int handle,
                            const string fileName,
                            const string text)
{
   uint written = FileWriteString(handle, text);

   if(written == 0)
   {
      Print("[ANALYTICS] PERSIST ERROR: write failed | File=", fileName,
            " | Error=", GetLastError(),
            " | Chars=", (int)StringLen(text));
      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Terminate an interrupted ledger row before appending             |
//|                                                                  |
//| An append that died between its first and last byte leaves a      |
//| partial line. Appending a record after it would merge the two     |
//| rows into one unreadable line, so the tail is closed first.       |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Write one chunk of the temporary state file                      |
//|                                                                  |
//| Every header and row chunk goes through this helper, so a failed   |
//| write can never be mistaken for a successful state save. The flag  |
//| is latched: one failed chunk invalidates the whole generation.     |
//+------------------------------------------------------------------+
bool XAU_AnWriteStateChunk(const int handle, const string text)
{
   if(!XAU_AnWriteTextChecked(handle, XAU_AnStateFileTmp, text))
   {
      XAU_AnStateWriteFailed = true;
      return false;
   }

   return true;
}

bool XAU_AnLedgerRepairTail()
{
   if(!InpAnalyticsWriteCsv || XAU_AnOptimizationMode ||
      !FileIsExist(XAU_AnTradesFile, XAU_AnStorageFlag()))
      return true;

   long size = XAU_AnFileSizeOf(XAU_AnTradesFile);

   if(size <= 0)
      return true;

   int reader = FileOpen(XAU_AnTradesFile,
                         XAU_AnOpenFlags(FILE_READ | FILE_BIN));

   if(reader == INVALID_HANDLE)
      return false;

   if(!FileSeek(reader, size - 1, SEEK_SET))
   {
      XAU_AnCloseChecked(reader, XAU_AnTradesFile, "tail probe seek");
      return false;
   }

   string lastChar = FileReadString(reader, 1);

   XAU_AnCloseChecked(reader, XAU_AnTradesFile, "tail probe");

   if(StringLen(lastChar) > 0 && StringGetCharacter(lastChar, 0) == '\n')
      return true;

   int writer = FileOpen(XAU_AnTradesFile, XAU_AnStorageFlag() |
                         FILE_READ | FILE_WRITE | FILE_TXT | FILE_ANSI);

   if(writer == INVALID_HANDLE)
   {
      Print("[ANALYTICS] PERSIST ERROR: cannot repair the ledger tail | File=",
            XAU_AnTradesFile, " | Error=", GetLastError());
      return false;
   }

   if(!FileSeek(writer, 0, SEEK_END))
   {
      XAU_AnCloseChecked(writer, XAU_AnTradesFile, "tail repair seek");
      return false;
   }

   bool ok = XAU_AnWriteTextChecked(writer, XAU_AnTradesFile, "\r\n");

   FileFlush(writer);

   if(!XAU_AnCloseChecked(writer, XAU_AnTradesFile, "tail repair"))
      ok = false;

   if(ok)
      Print("[ANALYTICS] PERSIST NOTE: an interrupted ledger row was",
            " terminated, so the next record cannot merge into it.");

   return ok;
}

//+------------------------------------------------------------------+
//| Adopt ledger rows written outside this instance                  |
//|                                                                  |
//| Two EA instances on one account and magic share the ledger. When  |
//| the file grew since this session indexed it, the in-memory view is |
//| rebuilt from the file so the de-duplication check can see every    |
//| row, and records this instance has not persisted yet are put back. |
//+------------------------------------------------------------------+
int XAU_AnLedgerSyncFromFile()
{
   if(!InpAnalyticsWriteCsv || XAU_AnOptimizationMode)
      return 0;

   long size = XAU_AnFileSizeOf(XAU_AnTradesFile);

   if(size < 0)
      return 0;

   if(XAU_AnLedgerKnownSize < 0)
   {
      XAU_AnLedgerKnownSize = size;
      return 0;
   }

   if(size <= XAU_AnLedgerKnownSize)
      return 0;

   XAU_AnTradeRec pending[];

   int pendingCount = 0;

   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
   {
      if(XAU_AnTrades[i].persisted)
         continue;

      if(ArrayResize(pending, pendingCount + 1) != pendingCount + 1)
         break;

      pending[pendingCount] = XAU_AnTrades[i];
      pendingCount++;
   }

   XAU_AnLoadLedger();

   for(int i = 0; i < pendingCount; i++)
   {
      if(XAU_AnLedgerContains(pending[i].posId))
         continue;

      int index = ArraySize(XAU_AnTrades);

      if(index >= XAU_ANALYTICS_MAX_TRADES)
         break;

      if(ArrayResize(XAU_AnTrades, index + 1) != index + 1)
         break;

      XAU_AnTrades[index] = pending[i];
   }

   if(pendingCount > 0)
      Print("[ANALYTICS] PERSIST NOTE: the shared ledger changed outside this",
            " instance. The in-memory view was rebuilt and ", pendingCount,
            " unpersisted record(s) were re-queued.");

   return pendingCount;
}

//+------------------------------------------------------------------+
//| Is a position with this identifier open for this EA?             |
//+------------------------------------------------------------------+
bool XAU_AnPositionOpenById(const long posId)
{
   if(posId <= 0)
      return false;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if((long)PositionGetInteger(POSITION_IDENTIFIER) != posId)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != XAU_AnMagic)
         continue;

      if(!XAU_AnSymbolMatches(PositionGetString(POSITION_SYMBOL)))
         continue;

      return true;
   }

   return false;
}

//+------------------------------------------------------------------+
//| Collect state rows written by another instance                   |
//|                                                                  |
//| The row text is carried over verbatim, so nothing is re-parsed or |
//| re-invented. Only rows whose position is still open are kept; a    |
//| row that belongs to this instance is written from memory instead.  |
//+------------------------------------------------------------------+
int XAU_AnCollectForeignStateLines(string &lines[])
{
   ArrayResize(lines, 0);

   if(!XAU_AnStatePrimaryValid || !FileIsExist(XAU_AnStateFile))
      return 0;

   int handle = FileOpen(XAU_AnStateFile, FILE_READ | FILE_TXT | FILE_ANSI);

   if(handle == INVALID_HANDLE)
      return 0;

   int count = 0;

   while(!FileIsEnding(handle))
   {
      string line = XAU_AnTrimLine(FileReadString(handle));

      if(StringLen(line) <= 1)
         continue;

      if(StringGetCharacter(line, 0) == '#')
         continue;

      string fields[];

      if(StringSplit(line, (ushort)';', fields) < 7)
         continue;

      long posId = StringToInteger(fields[0]);

      if(posId <= 0)
         continue;

      if(XAU_AnFindState(posId) >= 0)
         continue;

      if(!XAU_AnPositionOpenById(posId))
         continue;

      if(ArrayResize(lines, count + 1) != count + 1)
         break;

      lines[count] = line + "\r\n";
      count++;
   }

   XAU_AnCloseChecked(handle, XAU_AnStateFile, "foreign state read");

   return count;
}

//+------------------------------------------------------------------+
//| Validate one state file without changing module state            |
//|                                                                  |
//| A file is accepted only when it can be opened, carries the state  |
//| header and every data row has seven parseable columns. A partial  |
//| file is reported by the caller and never loaded as valid data.    |
//+------------------------------------------------------------------+
bool XAU_AnStateFileComplete(const string fileName,
                             int &recordCount,
                             int &badRows)
{
   recordCount = 0;
   badRows = 0;

   if(!FileIsExist(fileName))
      return false;

   int handle = FileOpen(fileName, FILE_READ | FILE_TXT | FILE_ANSI);

   if(handle == INVALID_HANDLE)
   {
      Print("[ANALYTICS] PERSIST WARNING: cannot read state candidate ",
            fileName, " | Error=", GetLastError());
      return false;
   }

   bool headerSeen = false;

   while(!FileIsEnding(handle))
   {
      string line = XAU_AnTrimLine(FileReadString(handle));

      if(StringLen(line) <= 1)
         continue;

      if(StringGetCharacter(line, 0) == '#')
      {
         string headerFields[];

         if(!headerSeen)
            headerSeen = (StringSplit(line, (ushort)';', headerFields) >= 7);

         continue;
      }

      string fields[];

      if(StringSplit(line, (ushort)';', fields) < 7)
      {
         badRows++;
         continue;
      }

      if(StringToInteger(fields[0]) <= 0)
      {
         badRows++;
         continue;
      }

      recordCount++;
   }

   XAU_AnCloseChecked(handle, fileName, "state verify");

   return (headerSeen && badRows == 0);
}

//+------------------------------------------------------------------+
//| Choose the state generation to load                              |
//|                                                                  |
//| Recovery order: primary, temporary file of an interrupted save,   |
//| previous generation. When none is complete the entry context is    |
//| discarded on purpose: account-history reconstruction still runs    |
//| and marks those trades UNKNOWN instead of inventing a context.     |
//+------------------------------------------------------------------+
bool XAU_AnSelectStateSource()
{
   int primaryCount = 0;
   int primaryBad   = 0;
   int tmpCount     = 0;
   int tmpBad       = 0;
   int bakCount     = 0;
   int bakBad       = 0;

   bool primaryOk = XAU_AnStateFileComplete(XAU_AnStateFile, primaryCount, primaryBad);
   bool tmpOk     = XAU_AnStateFileComplete(XAU_AnStateFileTmp, tmpCount, tmpBad);
   bool bakOk     = XAU_AnStateFileComplete(XAU_AnStateFileBak, bakCount, bakBad);

   XAU_AnSourceStateFile    = "";
   XAU_AnSourceStateRecords = 0;

   if(primaryOk)
   {
      XAU_AnSourceStateFile    = XAU_AnStateFile;
      XAU_AnSourceStateRecords = primaryCount;
      XAU_AnStatePrimaryValid  = true;

      if(FileIsExist(XAU_AnStateFileTmp))
      {
         if(FileDelete(XAU_AnStateFileTmp))
            Print("[ANALYTICS] PERSIST NOTE: residue of a completed save",
                  " removed after the primary file was verified.");
      }

      return true;
   }

   if(tmpOk)
   {
      XAU_AnSourceStateFile    = XAU_AnStateFileTmp;
      XAU_AnSourceStateRecords = tmpCount;
      XAU_AnStateDirty         = true;
      XAU_AnRecoveryCount++;

      Print("[ANALYTICS] PERSIST RECOVERY: primary state unusable",
            " (rows=", primaryCount, " bad=", primaryBad, "). Recovered ",
            tmpCount, " entry context(s) from the temporary file.");

      return true;
   }

   if(bakOk)
   {
      XAU_AnSourceStateFile    = XAU_AnStateFileBak;
      XAU_AnSourceStateRecords = bakCount;
      XAU_AnStateDirty         = true;
      XAU_AnRecoveryCount++;

      Print("[ANALYTICS] PERSIST RECOVERY: primary and temporary state",
            " unusable. Recovered ", bakCount,
            " entry context(s) from the previous generation.");

      return true;
   }

   if(FileIsExist(XAU_AnStateFile) || FileIsExist(XAU_AnStateFileTmp) ||
      FileIsExist(XAU_AnStateFileBak))
      Print("[ANALYTICS] PERSIST WARNING: no complete state file available",
            " (primary rows=", primaryCount, " bad=", primaryBad,
            ", temp rows=", tmpCount, " bad=", tmpBad,
            ", backup rows=", bakCount, " bad=", bakBad, ").",
            " Entry context discarded; affected trades are reported UNKNOWN.");

   return false;
}

//+------------------------------------------------------------------+
//| Retry the ledger rows of completed trades that are not durable   |
//+------------------------------------------------------------------+
void XAU_AnRetryPendingLedger()
{
   if(!InpAnalyticsWriteCsv || XAU_AnOptimizationMode)
      return;

   int pending = 0;
   int written = 0;

   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
   {
      if(XAU_AnTrades[i].persisted)
         continue;

      long posId = XAU_AnTrades[i].posId;

      XAU_AnAppendLedgerFile(XAU_AnTrades[i]);

      if(XAU_AnLastAppendOk)
      {
         XAU_AnTrades[i].persisted = true;
         written++;
         XAU_AnRemoveState(posId);
      }
      else
         pending++;
   }

   XAU_AnLedgerPending = pending;

   if(written > 0)
      Print("[ANALYTICS] PERSIST RECOVERY: ", written,
            " pending completed trade(s) were written to the ledger.");

   if(pending > 0)
      Print("[ANALYTICS] PERSIST WARNING: ", pending,
            " completed trade(s) are still not persisted. They stay in memory",
            " and are retried on the next scan and at shutdown.");
}

//+------------------------------------------------------------------+
//| Stop-origin label used by the report                             |
//+------------------------------------------------------------------+
string XAU_AnStopOriginLabel(const int origin)
{
   switch(origin)
   {
      case XAU_AN_SL_ORIGIN_ENTRY:
         return "Initial/full stop-loss";
      case XAU_AN_SL_ORIGIN_BREAKEVEN:
         return "Break-even stop";
      case XAU_AN_SL_ORIGIN_TRAILING:
         return "Trailing stop";
      case XAU_AN_SL_ORIGIN_OTHER:
         return "Other stop reason";
   }

   return "Unknown/unavailable";
}

//+------------------------------------------------------------------+
//| Report section: persistence health                               |
//|                                                                  |
//| Printed once per full report, never per tick.                    |
//+------------------------------------------------------------------+
void XAU_AnPrintPersistence()
{
   Print("----- PERSISTENCE HEALTH -----");
   Print("State saves: ok=", XAU_AnStateSaveOk,
         " failed=", XAU_AnStateSaveFail,
         " | Dirty (not saved)=", (XAU_AnStateDirty ? "yes" : "no"),
         " | Primary trusted=", (XAU_AnStatePrimaryValid ? "yes" : "no"));
   Print("Ledger writes: ok=", XAU_AnLedgerWriteOk,
         " failed=", XAU_AnLedgerWriteFail,
         " | Pending records=", XAU_AnLedgerPending,
         " | Duplicate records blocked=", XAU_AnDuplicateBlocked);
   Print("Recovered rows/generations=", XAU_AnRecoveryCount,
         " | Foreign state rows preserved (multi-instance)=",
         XAU_AnForeignRowsKept);
   Print("State file:  MQL5\\Files\\", XAU_AnStateFile,
         " (+ ", XAU_AN_STATE_SUFFIX_TMP, " / ", XAU_AN_STATE_SUFFIX_BAK, ")");
   Print("Ledger file: ", (XAU_AnCommonStorage ? "Common folder" : "MQL5 Files"),
         " -> ", XAU_AnTradesFile);

   if(XAU_AnForeignRowsKept > 0)
      Print("NOTE: shared analytics files are not lock-protected. Two EA",
            " instances on the same account and magic are not supported;",
            " run one instance per account and magic.");
}

void XAU_AnResetLedgerFile()
{
   if(!InpAnalyticsWriteCsv || XAU_AnOptimizationMode)
      return;

   // An optimisation pass never writes a ledger: one file per pass would be
   // meaningless, so the write is refused before the file is created.
   if(XAU_AnOptimizationMode)
      return;

   int handle = FileOpen(XAU_AnTradesFile,
                         XAU_AnOpenFlags(FILE_WRITE | FILE_TXT | FILE_ANSI));

   if(handle == INVALID_HANDLE)
   {
      XAU_AnLedgerWritable = false;

      Print("[ANALYTICS] WARNING: cannot create ledger file ",
            XAU_AnTradesFile, " error=", GetLastError(),
            ". Completed trades stay in memory for this session only.");

      return;
   }

   bool headerOk = XAU_AnWriteTextChecked(handle, XAU_AnTradesFile,
                                          XAU_AnLedgerHeader() + "\r\n");

   FileFlush(handle);

   if(!XAU_AnCloseChecked(handle, XAU_AnTradesFile, "ledger header"))
      headerOk = false;

   if(!headerOk)
   {
      XAU_AnLedgerWritable = false;
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger header could not be written",
            " | File=", XAU_AnTradesFile);

      return;
   }

   // The header is only trusted after it has been read back from disk.
   int reader = FileOpen(XAU_AnTradesFile,
                         XAU_AnOpenFlags(FILE_READ | FILE_TXT | FILE_ANSI));

   if(reader == INVALID_HANDLE)
   {
      XAU_AnLedgerWritable = false;
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: new ledger cannot be read back",
            " | File=", XAU_AnTradesFile, " | Error=", GetLastError());

      return;
   }

   string firstLine = XAU_AnTrimLine(FileReadString(reader));

   XAU_AnCloseChecked(reader, XAU_AnTradesFile, "ledger header verify");

   if(StringLen(firstLine) < 1 || StringGetCharacter(firstLine, 0) != '#')
   {
      XAU_AnLedgerWritable = false;
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger header read-back failed",
            " | File=", XAU_AnTradesFile);

      return;
   }

   XAU_AnLedgerWritable  = true;
   XAU_AnLedgerKnownSize = XAU_AnFileSizeOf(XAU_AnTradesFile);
   // The write handle was closed by XAU_AnCloseChecked() above.
}

//+------------------------------------------------------------------+
//| Append one record to the ledger file                             |
//+------------------------------------------------------------------+
void XAU_AnAppendLedgerFile(const XAU_AnTradeRec &rec)
{
   //--- 04B-3L: every append is checked, repaired and proven durable ------
   // An optimisation pass has no meaningful ledger. Nothing is written and
   // the record is reported as handled, so no retry loop is started and no
   // error is logged for each of the hundreds of passes.
   if(XAU_AnOptimizationMode)
   {
      XAU_AnLastAppendOk = true;
      return;
   }
   XAU_AnLastAppendOk = false;

   if(!InpAnalyticsWriteCsv || XAU_AnOptimizationMode)
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: CSV output is disabled | PosId=",
            IntegerToString(rec.posId),
            " | The completed trade stays in memory and is retried.");

      return;
   }

   if(!XAU_AnLedgerWritable)
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger is not writable | File=",
            XAU_AnTradesFile, " | PosId=", IntegerToString(rec.posId),
            " | The completed trade stays in memory and is retried.");

      return;
   }

   // Two instances on the same account and magic can report the same
   // position id. The record is written once; a second in-memory copy is
   // treated as a duplicate and never appended again.
   int existingRows = 0;

   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
   {
      if(XAU_AnTrades[i].posId == rec.posId)
         existingRows++;
   }

   if(existingRows > 1)
   {
      XAU_AnDuplicateBlocked++;

      Print("[ANALYTICS] PERSIST NOTE: duplicate ledger row suppressed",
            " | PosId=", IntegerToString(rec.posId),
            " | Duplicates blocked=", XAU_AnDuplicateBlocked);

      XAU_AnLastAppendOk = true;
      return;
   }

   // An append that died half-way leaves a partial row. The tail is closed
   // before the next record, otherwise the two rows merge into one line.
   if(!XAU_AnLedgerRepairTail())
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger tail repair failed | File=",
            XAU_AnTradesFile);

      return;
   }

   long sizeBefore = XAU_AnFileSizeOf(XAU_AnTradesFile);

   if(sizeBefore < 0)
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger size probe failed | File=",
            XAU_AnTradesFile);

      return;
   }

   if(!InpAnalyticsWriteCsv || !XAU_AnLedgerWritable)
      return;

   int handle = FileOpen(XAU_AnTradesFile,
                         XAU_AnOpenFlags(FILE_READ | FILE_WRITE | FILE_TXT | FILE_ANSI));

   if(handle == INVALID_HANDLE)
   {
      XAU_AnLedgerWritable = false;

      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: cannot append to ledger file ",
            XAU_AnTradesFile, " error=", GetLastError(),
            ". Completed trades stay in memory for this session only.");

      return;
   }

   if(!FileSeek(handle, 0, SEEK_END))
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger seek failed | File=",
            XAU_AnTradesFile, " | PosId=", IntegerToString(rec.posId),
            " | Error=", GetLastError());

      XAU_AnCloseChecked(handle, XAU_AnTradesFile, "append seek");

      return;
   }
   bool appended = XAU_AnWriteTextChecked(handle, XAU_AnTradesFile,
                                          XAU_AnRecordLine(rec) + "\r\n");

   FileFlush(handle);

   if(!XAU_AnCloseChecked(handle, XAU_AnTradesFile, "ledger append"))
      appended = false;

   if(!appended)
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger append failed | File=",
            XAU_AnTradesFile, " | PosId=", IntegerToString(rec.posId),
            " | The completed trade stays in memory and is retried.");

      return;
   }

   // A byte count from FileWriteString() is not proof of durability because
   // the text mode translates line endings; the file size is the proof.
   long sizeAfter = XAU_AnFileSizeOf(XAU_AnTradesFile);

   if(sizeAfter <= sizeBefore)
   {
      XAU_AnLedgerWriteFail++;

      Print("[ANALYTICS] PERSIST ERROR: ledger append is not durable",
            " | File=", XAU_AnTradesFile,
            " | PosId=", IntegerToString(rec.posId),
            " | Size before=", sizeBefore, " after=", sizeAfter);

      return;
   }

   XAU_AnLedgerKnownSize = sizeAfter;
   XAU_AnLedgerWriteOk++;
   XAU_AnLastAppendOk    = true;
   // The handle was closed by XAU_AnCloseChecked() after the append.
}

//+------------------------------------------------------------------+
//| Load previously reported records (restart de-duplication)         |
//|                                                                  |
//| Only used outside the Strategy Tester: a tester restart does not  |
//| exist, and a fresh test run must not inherit a previous run's     |
//| position identifiers.                                            |
//+------------------------------------------------------------------+
void XAU_AnLoadLedger()
{
   ArrayResize(XAU_AnTrades, 0);

   if(!InpAnalyticsWriteCsv && !FileIsExist(XAU_AnTradesFile, XAU_AnStorageFlag()))
   {
      XAU_AnDedupeUnavailable = true;

      Print("[ANALYTICS] WARNING: CSV output is disabled and no ledger file exists.",
            " Restart de-duplication is unavailable: completed trades from an",
            " earlier session inside the lookback window may be counted again.");
   }

   // An existing ledger is always read back, even when CSV writing is
   // disabled, because it is the only restart-safe de-duplication record.
   if(XAU_AnDedupeUnavailable)
      return;

   if(!FileIsExist(XAU_AnTradesFile, XAU_AnStorageFlag()))
   {
      XAU_AnResetLedgerFile();
      return;
   }

   int handle = FileOpen(XAU_AnTradesFile,
                         XAU_AnOpenFlags(FILE_READ | FILE_TXT | FILE_ANSI));

   if(handle == INVALID_HANDLE)
   {
      Print("[ANALYTICS] WARNING: cannot read existing ledger ",
            XAU_AnTradesFile, " error=", GetLastError(),
            ". Historical records are not restored for this session.",
            " Completed trades may be counted again.");

      XAU_AnDedupeUnavailable = true;

      return;
   }

   int loaded = 0;

   while(!FileIsEnding(handle))
   {
      string line = XAU_AnTrimLine(FileReadString(handle));

      if(StringLen(line) <= 1)
         continue;

      if(StringGetCharacter(line, 0) == '#')
         continue;

      if(ArraySize(XAU_AnTrades) >= XAU_ANALYTICS_MAX_TRADES)
         break;

      string fields[];

      if(StringSplit(line, (ushort)';', fields) < 20)
      {
         Print("[ANALYTICS] WARNING: malformed ledger line skipped: ", line);
         continue;
      }

      if((ulong)StringToInteger(fields[1]) != XAU_AnMagic)
         continue;

      if(fields[2] != XAU_AnSymbol && !XAU_AnSymbolMatches(fields[2]))
         continue;

      int index = ArraySize(XAU_AnTrades);

      if(ArrayResize(XAU_AnTrades, index + 1) != index + 1)
         break;

      XAU_AnTrades[index].posId      = StringToInteger(fields[0]);
      XAU_AnTrades[index].openTime   = StringToTime(fields[5]);
      XAU_AnTrades[index].closeTime  = StringToTime(fields[6]);
      XAU_AnTrades[index].dir        = (int)StringToInteger(fields[3]);
      XAU_AnTrades[index].volume     = StringToDouble(fields[4]);
      XAU_AnTrades[index].openPrice  = StringToDouble(fields[7]);
      XAU_AnTrades[index].closePrice = StringToDouble(fields[8]);
      XAU_AnTrades[index].profit     = StringToDouble(fields[9]);
      XAU_AnTrades[index].commission = StringToDouble(fields[10]);
      XAU_AnTrades[index].swap       = StringToDouble(fields[11]);
      XAU_AnTrades[index].fee        = StringToDouble(fields[12]);
      XAU_AnTrades[index].net        = StringToDouble(fields[13]);
      XAU_AnTrades[index].exitCode   = (int)StringToInteger(fields[14]);
      XAU_AnTrades[index].slOrigin   = (int)StringToInteger(fields[15]);
      XAU_AnTrades[index].dealReason = (int)StringToInteger(fields[16]);
      XAU_AnTrades[index].klass      = (int)StringToInteger(fields[17]);
      XAU_AnTrades[index].bahrainDay = StringToTime(fields[18]);
      XAU_AnTrades[index].flags      = (int)StringToInteger(fields[19]);

      // Schema 2 columns are appended only, so a historical 20-column row
      // stays readable. It keeps schema 1 and is flagged as unmeasured: a
      // missing column is never interpreted as a valid zero.
      int fieldCount = ArraySize(fields);

      if(fieldCount >= XAU_AN_LEDGER_FIELDS)
      {
         XAU_AnTrades[index].schema        = (int)XAU_AnFieldLong(fields, XAU_AN_LEDGER_SCHEMA_INDEX);
         XAU_AnTrades[index].ticket        = XAU_AnFieldLong(fields, 20);
         XAU_AnTrades[index].initialSL     = XAU_AnFieldDouble(fields, 21);
         XAU_AnTrades[index].initialTP     = XAU_AnFieldDouble(fields, 22);
         XAU_AnTrades[index].requestedSL   = XAU_AnFieldDouble(fields, 23);
         XAU_AnTrades[index].requestedTP   = XAU_AnFieldDouble(fields, 24);
         XAU_AnTrades[index].firstSL       = XAU_AnFieldDouble(fields, 25);
         XAU_AnTrades[index].lastSL        = XAU_AnFieldDouble(fields, 26);
         XAU_AnTrades[index].stopMods      = (int)XAU_AnFieldLong(fields, 27);
         XAU_AnTrades[index].outVolume     = XAU_AnFieldDouble(fields, 28);
         XAU_AnTrades[index].outDeals      = (int)XAU_AnFieldLong(fields, 29);
         XAU_AnTrades[index].partialCount  = (int)XAU_AnFieldLong(fields, 30);
         XAU_AnTrades[index].deals         = (int)XAU_AnFieldLong(fields, 31);
         XAU_AnTrades[index].vwapExit      = XAU_AnFieldDouble(fields, 32);
         XAU_AnTrades[index].entrySlipPts  = XAU_AnFieldDouble(fields, 33);
         XAU_AnTrades[index].exitSlipPts   = XAU_AnFieldDouble(fields, 34);
         XAU_AnTrades[index].spreadEntryPts = XAU_AnFieldDouble(fields, 35);
         XAU_AnTrades[index].mfePts        = XAU_AnFieldDouble(fields, 36);
         XAU_AnTrades[index].maePts        = XAU_AnFieldDouble(fields, 37);
         XAU_AnTrades[index].mfeR          = XAU_AnFieldDouble(fields, 38);
         XAU_AnTrades[index].maeR          = XAU_AnFieldDouble(fields, 39);
         XAU_AnTrades[index].timeInTradeSec = (int)XAU_AnFieldLong(fields, 40);
         XAU_AnTrades[index].riskMoney     = XAU_AnFieldDouble(fields, 41);
         XAU_AnTrades[index].entryRetcode  = (int)XAU_AnFieldLong(fields, 42);
         XAU_AnTrades[index].entryLatencyMs = (int)XAU_AnFieldLong(fields, 43);
         XAU_AnTrades[index].signalBarTime = XAU_AnFieldTime(fields, 44);
         XAU_AnTrades[index].bbUpper       = XAU_AnFieldDouble(fields, 45);
         XAU_AnTrades[index].bbLower       = XAU_AnFieldDouble(fields, 46);
         XAU_AnTrades[index].bbMid         = XAU_AnFieldDouble(fields, 47);
         XAU_AnTrades[index].rsi           = XAU_AnFieldDouble(fields, 48);
         XAU_AnTrades[index].emaM15Fast    = XAU_AnFieldDouble(fields, 49);
         XAU_AnTrades[index].emaM15Slow    = XAU_AnFieldDouble(fields, 50);
         XAU_AnTrades[index].emaH1Fast     = XAU_AnFieldDouble(fields, 51);
         XAU_AnTrades[index].emaH1Slow     = XAU_AnFieldDouble(fields, 52);
         XAU_AnTrades[index].trendDir      = (int)XAU_AnFieldLong(fields, 53);
         XAU_AnTrades[index].m15Sep        = XAU_AnFieldDouble(fields, 54);
         XAU_AnTrades[index].h1Sep         = XAU_AnFieldDouble(fields, 55);
         XAU_AnTrades[index].m15Slope      = XAU_AnFieldDouble(fields, 56);
         XAU_AnTrades[index].h1Slope       = XAU_AnFieldDouble(fields, 57);
         XAU_AnTrades[index].m15Atr        = XAU_AnFieldDouble(fields, 58);
         XAU_AnTrades[index].h1Atr         = XAU_AnFieldDouble(fields, 59);
         XAU_AnTrades[index].volState      = (int)XAU_AnFieldLong(fields, 60);
         XAU_AnTrades[index].volRatio      = XAU_AnFieldDouble(fields, 61);

         if(XAU_AnTrades[index].schema < XAU_AN_SCHEMA_VERSION)
            XAU_AnTrades[index].flags |= XAU_AN_FLAG_LEGACY_ROW;
      }
      else
      {
         XAU_AnTrades[index].schema = 1;
         XAU_AnTrades[index].flags |= XAU_AN_FLAG_LEGACY_ROW;
      }

      loaded++;
   }

   XAU_AnCloseChecked(handle, XAU_AnTradesFile, "ledger load");

   Print("[ANALYTICS] Ledger restored: ", loaded, " previously recorded trade(s).");

   // Every row read back from the ledger is durable by definition. Only the
   // records this session could not write stay pending and are retried.
   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
      XAU_AnTrades[i].persisted = true;

   // Remember the indexed file size so a later append can prove its growth
   // and so rows written by another instance can be detected.
   XAU_AnLedgerKnownSize = XAU_AnFileSizeOf(XAU_AnTradesFile);
}

//+------------------------------------------------------------------+
//| Persist the open-position state file                             |
//+------------------------------------------------------------------+
void XAU_AnSaveState()
{
   // XAU_AnStateDirty is cleared only after the new generation is verified.
   XAU_AnLastStateSave = TimeCurrent();

   // A write failure must not disable every later save in this session: the
   // flag describes this attempt only and is re-evaluated below.
   XAU_AnStateWriteFailed = false;

   if(!InpAnalyticsWriteCsv || XAU_AnOptimizationMode)
      return;

   int handle = FileOpen(XAU_AnStateFileTmp, FILE_WRITE | FILE_TXT | FILE_ANSI);

   if(handle == INVALID_HANDLE)
   {
      Print("[ANALYTICS] WARNING: cannot write state file ",
            XAU_AnStateFileTmp, " | Error=", GetLastError(),
            " | The previous state generation is untouched.");

      XAU_AnStateSaveFail++;
      XAU_AnStateDirty = true;
      return;
   }

   // Columns 0-6 keep their original meaning and order; schema 2 fields are
   // appended, so a state file written by an older build stays readable.
   XAU_AnWriteStateChunk(handle,
                   "#posId;openTime;dir;openPrice;lastSL;class;captured;" +
                   "initialSL;initialTP;stopsFinalised;firstSL;stopMods;" +
                   "requestedSL;requestedTP;expectedEntry;spreadPoints;" +
                   "volume;riskMoney;entryRetcode;entryLatencyMs;" +
                   "ctxValid;signalBarTime;bbUpper;bbLower;bbMid;rsi;" +
                   "emaM15Fast;emaM15Slow;emaH1Fast;emaH1Slow;trendDir;" +
                   "m15Sep;h1Sep;m15Slope;h1Slope;m15Atr;h1Atr;" +
                   "volState;volRatio\r\n");

   for(int i = 0; i < ArraySize(XAU_AnStates); i++)
   {
      XAU_AnWriteStateChunk(handle,
                      IntegerToString(XAU_AnStates[i].posId) + ";" +
                      TimeToString(XAU_AnStates[i].openTime, TIME_DATE | TIME_SECONDS) + ";" +
                      IntegerToString(XAU_AnStates[i].dir) + ";" +
                      DoubleToString(XAU_AnStates[i].openPrice, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].lastSL, 5) + ";" +
                      IntegerToString(XAU_AnStates[i].klass) + ";" +
                      IntegerToString(XAU_AnStates[i].captured) + ";" +
                      DoubleToString(XAU_AnStates[i].initialSL, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].initialTP, 5) + ";" +
                      IntegerToString(XAU_AnStates[i].stopsFinalised) + ";" +
                      DoubleToString(XAU_AnStates[i].firstSL, 5) + ";" +
                      IntegerToString(XAU_AnStates[i].stopMods) + ";" +
                      DoubleToString(XAU_AnStates[i].requestedSL, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].requestedTP, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].expectedEntry, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].spreadPoints, 1) + ";" +
                      DoubleToString(XAU_AnStates[i].volume, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].riskMoney, 2) + ";" +
                      IntegerToString(XAU_AnStates[i].entryRetcode) + ";" +
                      IntegerToString(XAU_AnStates[i].entryLatencyMs) + ";" +
                      IntegerToString(XAU_AnStates[i].ctxValid) + ";" +
                      TimeToString(XAU_AnStates[i].signalBarTime, TIME_DATE | TIME_SECONDS) + ";" +
                      DoubleToString(XAU_AnStates[i].bbUpper, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].bbLower, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].bbMid, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].rsi, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].emaM15Fast, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].emaM15Slow, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].emaH1Fast, 5) + ";" +
                      DoubleToString(XAU_AnStates[i].emaH1Slow, 5) + ";" +
                      IntegerToString(XAU_AnStates[i].trendDir) + ";" +
                      DoubleToString(XAU_AnStates[i].m15Sep, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].h1Sep, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].m15Slope, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].h1Slope, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].m15Atr, 2) + ";" +
                      DoubleToString(XAU_AnStates[i].h1Atr, 2) + ";" +
                      IntegerToString(XAU_AnStates[i].volState) + ";" +
                      DoubleToString(XAU_AnStates[i].volRatio, 2) + "\r\n");
   }

   // Rows written by another instance for positions this instance does not
   // track are carried over verbatim, so a shared state file is never
   // truncated by whichever instance saves last.
   string foreignRows[];
   int foreignCount = XAU_AnCollectForeignStateLines(foreignRows);

   for(int f = 0; f < foreignCount; f++)
      XAU_AnWriteStateChunk(handle, foreignRows[f]);

   FileFlush(handle);

   if(!XAU_AnCloseChecked(handle, XAU_AnStateFileTmp, "state temp write"))
      XAU_AnStateWriteFailed = true;

   int expectedRows = ArraySize(XAU_AnStates) + foreignCount;

   if(XAU_AnStateWriteFailed)
   {
      XAU_AnStateSaveFail++;
      XAU_AnStateDirty = true;

      Print("[ANALYTICS] PERSIST ERROR: temporary state file is incomplete",
            " | File=", XAU_AnStateFileTmp,
            " | Rows expected=", expectedRows,
            " | The previous state generation is untouched.");

      return;
   }

   // Re-open and count what is really on disk. A short write is detected
   // here, before any existing file is touched.
   int verifiedRows = 0;
   int badRows      = 0;

   if(!XAU_AnStateFileComplete(XAU_AnStateFileTmp, verifiedRows, badRows) ||
      verifiedRows != expectedRows)
   {
      XAU_AnStateSaveFail++;
      XAU_AnStateDirty = true;

      Print("[ANALYTICS] PERSIST ERROR: temporary state file failed",
            " verification | File=", XAU_AnStateFileTmp,
            " | Expected rows=", expectedRows,
            " | Read back=", verifiedRows,
            " | Malformed rows=", badRows,
            " | The previous state generation is untouched.");

      return;
   }

   // MQL5 has no atomic rename: FileMove() copies and then deletes. The
   // previous generation therefore becomes ".bak" before the verified
   // temporary file is promoted, so at no point does zero valid state exist.
   if(FileIsExist(XAU_AnStateFile))
   {
      if(FileIsExist(XAU_AnStateFileBak) && !FileDelete(XAU_AnStateFileBak))
      {
         XAU_AnStateSaveFail++;
         XAU_AnStateDirty = true;

         Print("[ANALYTICS] PERSIST ERROR: previous generation cannot be",
               " retired | File=", XAU_AnStateFileBak,
               " | Error=", GetLastError(),
               " | The current state file is untouched.");

         return;
      }

      if(!FileMove(XAU_AnStateFile, 0, XAU_AnStateFileBak, FILE_REWRITE))
      {
         XAU_AnStateSaveFail++;
         XAU_AnStateDirty = true;

         Print("[ANALYTICS] PERSIST ERROR: current state file cannot become",
               " the previous generation | File=", XAU_AnStateFile,
               " | Error=", GetLastError(),
               " | Verified temporary state kept as ", XAU_AnStateFileTmp);

         return;
      }
   }

   if(!FileMove(XAU_AnStateFileTmp, 0, XAU_AnStateFile, FILE_REWRITE))
   {
      XAU_AnStateSaveFail++;
      XAU_AnStateDirty       = true;
      XAU_AnStatePrimaryValid = false;

      Print("[ANALYTICS] PERSIST ERROR: verified temporary state cannot be",
            " promoted | File=", XAU_AnStateFileTmp,
            " | Error=", GetLastError(),
            " | Previous generation kept as ", XAU_AnStateFileBak);

      return;
   }

   verifiedRows = 0;
   badRows      = 0;

   if(!XAU_AnStateFileComplete(XAU_AnStateFile, verifiedRows, badRows) ||
      verifiedRows != expectedRows)
   {
      XAU_AnStateSaveFail++;
      XAU_AnStateDirty       = true;
      XAU_AnStatePrimaryValid = false;

      Print("[ANALYTICS] PERSIST ERROR: promoted state file failed",
            " verification | File=", XAU_AnStateFile,
            " | Expected rows=", expectedRows,
            " | Read back=", verifiedRows,
            " | Malformed rows=", badRows,
            " | Previous generation kept as ", XAU_AnStateFileBak);

      return;
   }

   // Only a verified, promoted generation clears the temporary residue and
   // the dirty flag. The previous generation stays on disk as the documented
   // fallback for the next start.
   if(FileIsExist(XAU_AnStateFileTmp))
      FileDelete(XAU_AnStateFileTmp);

   XAU_AnStatePrimaryValid = true;
   XAU_AnStateDirty        = false;
   XAU_AnStateSaveOk++;
}

//+------------------------------------------------------------------+
//| Restore the open-position state file after a restart             |
//+------------------------------------------------------------------+
void XAU_AnLoadState()
{
   ArrayResize(XAU_AnStates, 0);

   if(!InpAnalyticsWriteCsv)
      return;

   // Recovery order: primary state, temporary file of an interrupted save,
   // previous generation. When no candidate is complete the entry context is
   // discarded on purpose: account-history reconstruction still runs and
   // marks those trades UNKNOWN instead of inventing a context.
   if(!XAU_AnSelectStateSource())
   {
      // No complete generation: the entry context is rebuilt from history.
      Print("[ANALYTICS] No complete state file (primary, temporary or previous generation) available;",
            " entry context rebuilt from account history | Recovery=history");
      // A partially written generation is never loaded as valid state.
      XAU_AnStateDirty = true;

   // No row survived verification, so the in-memory state stays empty and the
   // state file is rebuilt by the next verified save; nothing is written here.
   // Account-history reconstruction supplies the entry context instead.
      return;
   }
   // (stray early return removed: the verified source is read below)

   int handle = FileOpen(XAU_AnSourceStateFile, FILE_READ | FILE_TXT | FILE_ANSI);

   if(handle == INVALID_HANDLE)
      return;

   int loaded = 0;

   while(!FileIsEnding(handle))
   {
      string line = XAU_AnTrimLine(FileReadString(handle));

      if(StringLen(line) <= 1)
         continue;

      if(StringGetCharacter(line, 0) == '#')
         continue;

      string fields[];

      if(StringSplit(line, (ushort)';', fields) < 7)
         continue;

      int index = XAU_AnCreateState(StringToInteger(fields[0]));

      if(index < 0)
         break;

      XAU_AnStates[index].openTime  = StringToTime(fields[1]);
      XAU_AnStates[index].dir       = (int)StringToInteger(fields[2]);
      XAU_AnStates[index].openPrice = StringToDouble(fields[3]);
      XAU_AnStates[index].lastSL    = StringToDouble(fields[4]);
      XAU_AnStates[index].klass     = (int)StringToInteger(fields[5]);
      XAU_AnStates[index].captured  = (int)StringToInteger(fields[6]);

      // Schema 2 columns are appended. A state file written by an older build
      // ends at "captured"; the helpers then leave every new field at the
      // default written by XAU_AnCreateState, which means "not measured".
      XAU_AnStates[index].initialSL      = XAU_AnFieldDouble(fields, 7);
      XAU_AnStates[index].initialTP      = XAU_AnFieldDouble(fields, 8);
      XAU_AnStates[index].stopsFinalised = (int)XAU_AnFieldLong(fields, 9);
      XAU_AnStates[index].firstSL        = XAU_AnFieldDouble(fields, 10);
      XAU_AnStates[index].stopMods       = (int)XAU_AnFieldLong(fields, 11);
      XAU_AnStates[index].requestedSL    = XAU_AnFieldDouble(fields, 12);
      XAU_AnStates[index].requestedTP    = XAU_AnFieldDouble(fields, 13);
      XAU_AnStates[index].expectedEntry  = XAU_AnFieldDouble(fields, 14);
      XAU_AnStates[index].spreadPoints   = XAU_AnFieldDouble(fields, 15);
      XAU_AnStates[index].volume         = XAU_AnFieldDouble(fields, 16);
      XAU_AnStates[index].riskMoney      = XAU_AnFieldDouble(fields, 17);
      XAU_AnStates[index].entryRetcode   = (int)XAU_AnFieldLong(fields, 18);
      XAU_AnStates[index].entryLatencyMs = (int)XAU_AnFieldLong(fields, 19);
      XAU_AnStates[index].ctxValid       = (int)XAU_AnFieldLong(fields, 20);
      XAU_AnStates[index].signalBarTime  = XAU_AnFieldTime(fields, 21);
      XAU_AnStates[index].bbUpper        = XAU_AnFieldDouble(fields, 22);
      XAU_AnStates[index].bbLower        = XAU_AnFieldDouble(fields, 23);
      XAU_AnStates[index].bbMid          = XAU_AnFieldDouble(fields, 24);
      XAU_AnStates[index].rsi            = XAU_AnFieldDouble(fields, 25);
      XAU_AnStates[index].emaM15Fast     = XAU_AnFieldDouble(fields, 26);
      XAU_AnStates[index].emaM15Slow     = XAU_AnFieldDouble(fields, 27);
      XAU_AnStates[index].emaH1Fast      = XAU_AnFieldDouble(fields, 28);
      XAU_AnStates[index].emaH1Slow      = XAU_AnFieldDouble(fields, 29);
      XAU_AnStates[index].trendDir       = (int)XAU_AnFieldLong(fields, 30);
      XAU_AnStates[index].m15Sep         = XAU_AnFieldDouble(fields, 31);
      XAU_AnStates[index].h1Sep          = XAU_AnFieldDouble(fields, 32);
      XAU_AnStates[index].m15Slope       = XAU_AnFieldDouble(fields, 33);
      XAU_AnStates[index].h1Slope        = XAU_AnFieldDouble(fields, 34);
      XAU_AnStates[index].m15Atr         = XAU_AnFieldDouble(fields, 35);
      XAU_AnStates[index].h1Atr          = XAU_AnFieldDouble(fields, 36);
      XAU_AnStates[index].volState       = (int)XAU_AnFieldLong(fields, 37);
      XAU_AnStates[index].volRatio       = XAU_AnFieldDouble(fields, 38);

      loaded++;
   }

   XAU_AnCloseChecked(handle, XAU_AnSourceStateFile, "state load");

   if(loaded != XAU_AnSourceStateRecords)
      Print("[ANALYTICS] PERSIST WARNING: state rows changed while loading",
            " | File=", XAU_AnSourceStateFile,
            " | Verified=", XAU_AnSourceStateRecords,
            " | Loaded=", loaded);

   // A recovered generation (temporary file or previous generation) lives
   // only in memory until the next verified save promotes it, so the state
   // must be written again. A complete primary file stays clean.
   XAU_AnStateDirty = (XAU_AnSourceStateFile != XAU_AnStateFile);

   if(XAU_AnStateDirty)
      XAU_AnRecoveryCount++;

   Print("[ANALYTICS] Position state restored: ", loaded, " entry context(s).");
}

//+------------------------------------------------------------------+
//| Ledger de-duplication lookup                                     |
//+------------------------------------------------------------------+
bool XAU_AnLedgerContains(const long posId)
{
   for(int i = ArraySize(XAU_AnTrades) - 1; i >= 0; i--)
   {
      if(XAU_AnTrades[i].posId == posId)
         return true;
   }

   return false;
}

//+------------------------------------------------------------------+
//| Store one completed trade (memory + ledger file + trade log)     |
//+------------------------------------------------------------------+
void XAU_AnLedgerAdd(const XAU_AnTradeRec &rec)
{
   int size = ArraySize(XAU_AnTrades);

   if(size >= XAU_ANALYTICS_MAX_TRADES)
   {
      Print("[ANALYTICS] WARNING: ledger capacity ", XAU_ANALYTICS_MAX_TRADES,
            " reached. Trade ", IntegerToString(rec.posId),
            " is reported but not stored.");
   }
   else if(ArrayResize(XAU_AnTrades, size + 1) == size + 1)
   {
      XAU_AnTrades[size] = rec;
   }

   XAU_AnAppendLedgerFile(rec);

   // The record is only marked durable when the append was proven by the
   // file size. A record that is not durable stays in memory, keeps its
   // entry-state row and is retried; it is never dropped and never
   // reported as persisted.
   if(size < ArraySize(XAU_AnTrades) && XAU_AnTrades[size].posId == rec.posId)
      XAU_AnTrades[size].persisted = XAU_AnLastAppendOk;

   if(!XAU_AnLastAppendOk)
      XAU_AnLedgerPending++;
   else if(XAU_AnLedgerPending > 0)
      XAU_AnLedgerPending--;

   if(!InpAnalyticsLogEachTrade)
      return;

   Print("[ANALYTICS] TRADE CLOSED | PosId=", IntegerToString(rec.posId),
         " | ", (rec.dir > 0 ? "BUY" : "SELL"),
         " | Volume=", DoubleToString(rec.volume, 2),
         " | Open=", DoubleToString(rec.openPrice, XAU_AnPriceDigits()),
         " | Close=", DoubleToString(rec.closePrice, XAU_AnPriceDigits()),
         " | OpenTime=", TimeToString(rec.openTime, TIME_DATE | TIME_MINUTES),
         " | CloseTime=", TimeToString(rec.closeTime, TIME_DATE | TIME_MINUTES),
         " | BahrainDay=", TimeToString(rec.bahrainDay, TIME_DATE),
         " | Net=", XAU_AnMoney(rec.net),
         " (P=", XAU_AnMoney(rec.profit),
         " C=", XAU_AnMoney(rec.commission),
         " S=", XAU_AnMoney(rec.swap),
         " F=", XAU_AnMoney(rec.fee), ")",
         " | Exit=", XAU_AnExitName(rec.exitCode),
         " | StopOrigin=", XAU_AnStopOriginName(rec.slOrigin),
         " | DealReason=", IntegerToString(rec.dealReason),
         " | Class=", XAU_AnClassName(rec.klass),
         " | Flags=", IntegerToString(rec.flags));
}

//+------------------------------------------------------------------+
//| Exit-reason classification                                       |
//|                                                                  |
//| Evidence order:                                                  |
//|  1. The broker-reported reason of the deal that closed the       |
//|     remaining volume (TP / SL / stop-out / expert / client).      |
//|  2. For a stop-loss exit only: the stop price that was in force.  |
//|     The last observed position SL is used when one exists. The    |
//|     deal price is never used as the stop price, because slippage  |
//|     makes it differ from the stop: unobserved origin = UNKNOWN.  |
//|     Such an exit stays STOP_LOSS, never a TP or BE exit.         |
//|                                                                  |
//| The origin of the stop is then derived from the existing stop     |
//| management rules: the break-even target is                       |
//| open +/- InpBreakEvenOffsetPoints and anything protected beyond   |
//| that target can only come from the trailing stop, which starts    |
//| after break-even and only ever moves the stop in the profit       |
//| direction. A stop below the break-even target is the entry or a    |
//| protective stop.                                                  |
//|                                                                  |
//| Nothing is inferred from profit sign: a profitable stop-loss exit  |
//| is classified by its stop price, not by being profitable.          |
//+------------------------------------------------------------------+
int XAU_AnClassifyExit(const int dealReason,
                       const double openPrice,
                       const double closePrice,
                       const double observedSL,
                       const int direction,
                       int &slOrigin,
                       int &flags)
{
   slOrigin = XAU_AN_SL_ORIGIN_UNKNOWN;

   if(dealReason == DEAL_REASON_TP)
      return XAU_AN_EXIT_TP;

   if(dealReason != DEAL_REASON_SL)
   {
      if(dealReason == DEAL_REASON_SO)
         flags |= XAU_AN_FLAG_STOPOUT;

      return XAU_AN_EXIT_OTHER;
   }

   double point = SymbolInfoDouble(XAU_AnSymbol, SYMBOL_POINT);
   double tickSize = SymbolInfoDouble(XAU_AnSymbol, SYMBOL_TRADE_TICK_SIZE);

   if(tickSize <= 0.0)
      tickSize = point;

   if(point <= 0.0 || openPrice <= 0.0)
      return XAU_AN_EXIT_SL;

   bool fromObserved = (observedSL > 0.0);
   double stopPrice = fromObserved ? observedSL : 0.0; // deal price is never the stop price

   if(!fromObserved)
      flags |= XAU_AN_FLAG_SL_FROM_PRICE;

   if(stopPrice <= 0.0)
      return XAU_AN_EXIT_SL;

   double tolerance = (tickSize > 0.0 ? tickSize * 1.5 : point * 10.0);

   double breakEvenTarget = (direction > 0)
                            ? openPrice + XAU_AnBreakEvenOffset * point
                            : openPrice - XAU_AnBreakEvenOffset * point;

   double entryStop = (direction > 0)
                      ? openPrice - XAU_AnInitialStopPoints * point
                      : openPrice + XAU_AnInitialStopPoints * point;

   if(MathAbs(stopPrice - breakEvenTarget) <= tolerance)
   {
      slOrigin = XAU_AN_SL_ORIGIN_BREAKEVEN;
      return XAU_AN_EXIT_BE;
   }

   if((direction > 0 && stopPrice > breakEvenTarget) ||
      (direction < 0 && stopPrice < breakEvenTarget))
   {
      slOrigin = XAU_AN_SL_ORIGIN_TRAILING;
      return XAU_AN_EXIT_TRAIL;
   }

   if(XAU_AnInitialStopPoints > 0.0 &&
      MathAbs(stopPrice - entryStop) <= tolerance * 2.0 + point)
   {
      slOrigin = XAU_AN_SL_ORIGIN_ENTRY;
      return XAU_AN_EXIT_SL;
   }

   slOrigin = XAU_AN_SL_ORIGIN_OTHER;
   return XAU_AN_EXIT_SL;
}

//+------------------------------------------------------------------+
//| Aggregation helpers for one history scan                         |
//+------------------------------------------------------------------+
int XAU_AnFindAgg(const long posId)
{
   for(int i = ArraySize(XAU_AnAggs) - 1; i >= 0; i--)
   {
      if(XAU_AnAggs[i].posId == posId)
         return i;
   }

   return -1;
}

void XAU_AnAccumulateDeal(const ulong dealTicket)
{
   int dealType = (int)HistoryDealGetInteger(dealTicket, DEAL_TYPE);

   if(dealType != DEAL_TYPE_BUY && dealType != DEAL_TYPE_SELL)
      return;

   long posId = (long)HistoryDealGetInteger(dealTicket, DEAL_POSITION_ID);

   if(posId <= 0)
      return;

   int index = XAU_AnFindAgg(posId);

   if(index < 0)
   {
      int size = ArraySize(XAU_AnAggs);

      if(size >= XAU_ANALYTICS_MAX_AGGS)
         return;

      if(ArrayResize(XAU_AnAggs, size + 1) != size + 1)
         return;

      XAU_AnAggs[size].posId         = posId;
      XAU_AnAggs[size].volIn         = 0.0;
      XAU_AnAggs[size].volOut        = 0.0;
      XAU_AnAggs[size].profit        = 0.0;
      XAU_AnAggs[size].commission    = 0.0;
      XAU_AnAggs[size].swap          = 0.0;
      XAU_AnAggs[size].fee           = 0.0;
      XAU_AnAggs[size].firstIn       = 0;
      XAU_AnAggs[size].lastOut       = 0;
      XAU_AnAggs[size].openPrice     = 0.0;
      XAU_AnAggs[size].closePrice    = 0.0;
      XAU_AnAggs[size].dir           = 0;
      XAU_AnAggs[size].lastOutReason = -1;
      XAU_AnAggs[size].lastOutDeal   = 0;
      XAU_AnAggs[size].outValue      = 0.0;
      XAU_AnAggs[size].outDeals      = 0;
      XAU_AnAggs[size].entryOwned    = 0;
      XAU_AnAggs[size].deals         = 0;

      index = size;
   }

   double volume = HistoryDealGetDouble(dealTicket, DEAL_VOLUME);
   double price  = HistoryDealGetDouble(dealTicket, DEAL_PRICE);
   datetime time = (datetime)HistoryDealGetInteger(dealTicket, DEAL_TIME);
   int entry     = (int)HistoryDealGetInteger(dealTicket, DEAL_ENTRY);

   // Money is accumulated for every deal of the position, including charges
   // posted as separate deals and the entry commission.
   XAU_AnAggs[index].profit     += HistoryDealGetDouble(dealTicket, DEAL_PROFIT);
   XAU_AnAggs[index].commission += HistoryDealGetDouble(dealTicket, DEAL_COMMISSION);
   XAU_AnAggs[index].swap       += HistoryDealGetDouble(dealTicket, DEAL_SWAP);
   XAU_AnAggs[index].fee        += HistoryDealGetDouble(dealTicket, DEAL_FEE);
   XAU_AnAggs[index].deals      += 1;

   if(entry == DEAL_ENTRY_IN)
   {
      XAU_AnAggs[index].volIn += volume;

      if(XAU_AnAggs[index].firstIn == 0 || time < XAU_AnAggs[index].firstIn)
      {
         XAU_AnAggs[index].firstIn   = time;
         XAU_AnAggs[index].openPrice = price;
         XAU_AnAggs[index].dir       = (dealType == DEAL_TYPE_BUY) ? 1 : -1;
      }

      if(HistoryDealGetInteger(dealTicket, DEAL_MAGIC) == (long)XAU_AnMagic &&
         XAU_AnSymbolMatches(HistoryDealGetString(dealTicket, DEAL_SYMBOL)))
      {
         XAU_AnAggs[index].entryOwned = 1;
      }

      return;
   }

   // DEAL_ENTRY_OUT, DEAL_ENTRY_OUT_BY and DEAL_ENTRY_INOUT are all treated
   // as closing volume. An INOUT reversal therefore cannot inflate the count
   // of completed trades.
   XAU_AnAggs[index].volOut += volume;

   // Volume-weighted exit price needs the traded value of every closing deal,
   // including partial closes, so the record is never built from the last deal
   // price alone.
   XAU_AnAggs[index].outValue += price * volume;
   XAU_AnAggs[index].outDeals += 1;

   if(XAU_AnAggs[index].lastOut == 0 ||
      time > XAU_AnAggs[index].lastOut ||
      (time == XAU_AnAggs[index].lastOut && dealTicket > XAU_AnAggs[index].lastOutDeal))
   {
      XAU_AnAggs[index].lastOut        = time;
      XAU_AnAggs[index].closePrice     = price;
      XAU_AnAggs[index].lastOutReason  = (int)HistoryDealGetInteger(dealTicket, DEAL_REASON);
      XAU_AnAggs[index].lastOutDeal    = dealTicket;
   }
}

//+------------------------------------------------------------------+
//| Scan deal history and record newly completed EA positions        |
//+------------------------------------------------------------------+
void XAU_AnalyticsScanHistory()
{
   if(!XAU_AnInitialized)
      return;

   // Rows written by another instance are adopted first, then records this
   // instance could not write are retried, before any new exit is processed.
   // This keeps the de-duplication view and the ledger in agreement.
   XAU_AnLedgerSyncFromFile();
   XAU_AnRetryPendingLedger();

   datetime nowServer = TimeCurrent();

   long fromSeconds = (long)nowServer - (long)InpAnalyticsLookbackDays * 86400;

   if(fromSeconds < 0)
      fromSeconds = 0;

   datetime from = (datetime)fromSeconds;

   if(!HistorySelect(from, (datetime)((long)nowServer + 60)))
   {
      XAU_AnHistoryComplete = false;

      Print("[ANALYTICS] WARNING: HistorySelect failed for ",
            TimeToString(from, TIME_DATE | TIME_MINUTES), " - ",
            TimeToString(nowServer, TIME_DATE | TIME_MINUTES),
            ". Completed-trade detection is incomplete for this pass;",
            " success percentages are reported as n/a.");

      return;
   }

   ArrayResize(XAU_AnAggs, 0);

   int dealsAvailable = HistoryDealsTotal();
   int dealsTotal = dealsAvailable;
   bool dealsTruncated = false;

   if(dealsTotal > XAU_ANALYTICS_MAX_DEALS)
   {
      dealsTotal = XAU_ANALYTICS_MAX_DEALS;
      dealsTruncated = true;

      // A truncated deal list cannot prove which positions are complete, so
      // the pass is reported as incomplete instead of presenting percentages
      // as confirmed results.
      Print("[ANALYTICS] WARNING: deal history holds ", dealsAvailable,
            " deal(s), above the analysable maximum ", XAU_ANALYTICS_MAX_DEALS,
            ". Only the oldest ", dealsTotal,
            " deal(s) are analysed; success percentages are reported as n/a.");
   }

   for(int i = 0; i < dealsTotal; i++)
   {
      ulong dealTicket = HistoryDealGetTicket(i);

      if(dealTicket == 0)
         continue;

      XAU_AnAccumulateDeal(dealTicket);
   }

   XAU_AnHistoryComplete = !dealsTruncated;

   int newRecords = 0;
   int partialSkipped = 0;

   for(int i = 0; i < ArraySize(XAU_AnAggs); i++)
   {
      if(XAU_AnAggs[i].entryOwned == 0)
         continue;

      if(XAU_AnAggs[i].volIn <= 0.0)
      {
         if(XAU_AnAggs[i].volOut > 0.0)
            partialSkipped++;

         continue;
      }

      // Only a fully closed position is a completed trade.
      if(XAU_AnAggs[i].volOut + 1e-8 < XAU_AnAggs[i].volIn)
         continue;

      long posId = XAU_AnAggs[i].posId;

      if(XAU_AnLedgerContains(posId))
      {
         XAU_AnRemoveState(posId);
         continue;
      }

      int stateIndex = XAU_AnFindState(posId);
      int klass = 5;
      int captured = 0;
      double observedSL = 0.0;
      double initialSL = 0.0;
      double initialTP = 0.0;
      double requestedSL = 0.0;
      double requestedTP = 0.0;
      double expectedEntry = 0.0;
      double spreadPoints = 0.0;
      double entryVolume = 0.0;
      double riskMoney = 0.0;
      int    entryRetcode = 0;
      int    entryLatencyMs = -1;
      double firstSL = 0.0;
      int    stopMods = 0;
      int    ctxValid = 0;
      datetime signalBarTime = 0;
      double ctxBbUpper = 0.0;
      double ctxBbLower = 0.0;
      double ctxBbMid = 0.0;
      double ctxRsi = 0.0;
      double ctxEmaM15Fast = 0.0;
      double ctxEmaM15Slow = 0.0;
      double ctxEmaH1Fast = 0.0;
      double ctxEmaH1Slow = 0.0;
      int    ctxTrendDir = 0;
      double ctxM15Sep = 0.0;
      double ctxH1Sep = 0.0;
      double ctxM15Slope = 0.0;
      double ctxH1Slope = 0.0;
      double ctxM15Atr = 0.0;
      double ctxH1Atr = 0.0;
      int    ctxVolState = 3;
      double ctxVolRatio = 0.0;

      if(stateIndex >= 0)
      {
         captured   = XAU_AnStates[stateIndex].captured;
         observedSL = XAU_AnStates[stateIndex].lastSL;

         initialSL      = XAU_AnStates[stateIndex].initialSL;
         initialTP      = XAU_AnStates[stateIndex].initialTP;
         requestedSL    = XAU_AnStates[stateIndex].requestedSL;
         requestedTP    = XAU_AnStates[stateIndex].requestedTP;
         expectedEntry  = XAU_AnStates[stateIndex].expectedEntry;
         spreadPoints   = XAU_AnStates[stateIndex].spreadPoints;
         entryVolume    = XAU_AnStates[stateIndex].volume;
         riskMoney      = XAU_AnStates[stateIndex].riskMoney;
         entryRetcode   = XAU_AnStates[stateIndex].entryRetcode;
         entryLatencyMs = XAU_AnStates[stateIndex].entryLatencyMs;
         firstSL        = XAU_AnStates[stateIndex].firstSL;
         stopMods       = XAU_AnStates[stateIndex].stopMods;
         ctxValid       = XAU_AnStates[stateIndex].ctxValid;
         signalBarTime  = XAU_AnStates[stateIndex].signalBarTime;
         ctxBbUpper     = XAU_AnStates[stateIndex].bbUpper;
         ctxBbLower     = XAU_AnStates[stateIndex].bbLower;
         ctxBbMid       = XAU_AnStates[stateIndex].bbMid;
         ctxRsi         = XAU_AnStates[stateIndex].rsi;
         ctxEmaM15Fast  = XAU_AnStates[stateIndex].emaM15Fast;
         ctxEmaM15Slow  = XAU_AnStates[stateIndex].emaM15Slow;
         ctxEmaH1Fast   = XAU_AnStates[stateIndex].emaH1Fast;
         ctxEmaH1Slow   = XAU_AnStates[stateIndex].emaH1Slow;
         ctxTrendDir    = XAU_AnStates[stateIndex].trendDir;
         ctxM15Sep      = XAU_AnStates[stateIndex].m15Sep;
         ctxH1Sep       = XAU_AnStates[stateIndex].h1Sep;
         ctxM15Slope    = XAU_AnStates[stateIndex].m15Slope;
         ctxH1Slope     = XAU_AnStates[stateIndex].h1Slope;
         ctxM15Atr      = XAU_AnStates[stateIndex].m15Atr;
         ctxH1Atr       = XAU_AnStates[stateIndex].h1Atr;
         ctxVolState    = XAU_AnStates[stateIndex].volState;
         ctxVolRatio    = XAU_AnStates[stateIndex].volRatio;

         if(captured == 1)
            klass = XAU_AnStates[stateIndex].klass;
      }

      int slOrigin = XAU_AN_SL_ORIGIN_UNKNOWN;
      int flags = 0;

      if(captured == 0)
         flags |= XAU_AN_FLAG_CLASS_UNKNOWN;

      int exitCode = XAU_AnClassifyExit(XAU_AnAggs[i].lastOutReason,
                                        XAU_AnAggs[i].openPrice,
                                        XAU_AnAggs[i].closePrice,
                                        observedSL,
                                        XAU_AnAggs[i].dir,
                                        slOrigin,
                                        flags);

      // ---- Stop-trajectory plausibility (04B-3L) --------------------
      // Break-even and trailing only ever move a stop in the profit
      // direction, so an observed trajectory that moves the stop against the
      // position cannot be explained by an EA rule. In that case the stop
      // origin is unproven and is reported as unknown instead of being
      // guessed from a level the EA could not have produced. The profit sign
      // is never used as evidence here.
      if(exitCode == XAU_AN_EXIT_SL)
      {
         double trajectoryTolerance = XAU_AnSymbolPoint() * 0.5;
         bool   trajectoryOdd       = false;

         if(firstSL > 0.0 && observedSL > 0.0 && XAU_AnAggs[i].dir != 0)
         {
            if(XAU_AnAggs[i].dir > 0 && observedSL < firstSL - trajectoryTolerance)
               trajectoryOdd = true;

            if(XAU_AnAggs[i].dir < 0 && observedSL > firstSL + trajectoryTolerance)
               trajectoryOdd = true;
         }

         // A first observed stop worse than the broker-confirmed initial stop
         // is equally inconsistent and makes the origin unprovable.
         if(initialSL > 0.0 && firstSL > 0.0 && XAU_AnAggs[i].dir != 0)
         {
            if(XAU_AnAggs[i].dir > 0 && firstSL < initialSL - trajectoryTolerance)
               trajectoryOdd = true;

            if(XAU_AnAggs[i].dir < 0 && firstSL > initialSL + trajectoryTolerance)
               trajectoryOdd = true;
         }

         if(trajectoryOdd)
         {
            flags |= XAU_AN_FLAG_STOP_TRAJECTORY_ODD;
            slOrigin = XAU_AN_SL_ORIGIN_UNKNOWN;
         }
      }

      // ---- 04B-3H measurements --------------------------------------
      // Every value below is either measured or explicitly flagged as
      // unavailable. Nothing is estimated, and no exit price is reused as a
      // stop price.
      double point = XAU_AnSymbolPoint();

      double entrySlipPts = 0.0;
      if(expectedEntry > 0.0 && XAU_AnAggs[i].openPrice > 0.0)
         entrySlipPts = XAU_AnEntrySlippagePoints(XAU_AnAggs[i].dir,
                                                  XAU_AnAggs[i].openPrice,
                                                  expectedEntry);
      else
         flags |= XAU_AN_FLAG_SLIP_UNAVAILABLE;

      double exitSlipPts = 0.0;
      if(XAU_AnAggs[i].lastOutReason == DEAL_REASON_SL)
      {
         if(observedSL > 0.0 && XAU_AnAggs[i].closePrice > 0.0)
            exitSlipPts = XAU_AnExitSlippagePoints(XAU_AnAggs[i].dir,
                                                   XAU_AnAggs[i].lastOutReason,
                                                   observedSL,
                                                   XAU_AnAggs[i].closePrice);
         else
            flags |= XAU_AN_FLAG_SLIP_UNAVAILABLE;
      }

      double vwapExit = 0.0;
      if(XAU_AnAggs[i].outDeals > 0 && XAU_AnAggs[i].volOut > 0.0)
         vwapExit = XAU_AnAggs[i].outValue / XAU_AnAggs[i].volOut;

      double mfePts = 0.0;
      double maePts = 0.0;

      if(!XAU_AnComputeExcursion(XAU_AnAggs[i].firstIn,
                                 XAU_AnAggs[i].lastOut,
                                 XAU_AnAggs[i].openPrice,
                                 XAU_AnAggs[i].dir,
                                 mfePts, maePts))
         flags |= XAU_AN_FLAG_MFE_UNAVAILABLE;

      double initialRiskPts = 0.0;
      if(initialSL > 0.0 && point > 0.0 && XAU_AnAggs[i].openPrice > 0.0)
         initialRiskPts = MathAbs(XAU_AnAggs[i].openPrice - initialSL) / point;

      double mfeR = 0.0;
      double maeR = 0.0;
      if(initialRiskPts > 0.0)
      {
         mfeR = mfePts / initialRiskPts;
         maeR = maePts / initialRiskPts;
      }
      else
         flags |= XAU_AN_FLAG_INITIAL_STOPS_MISSING;

      if(ctxValid == 0)
         flags |= XAU_AN_FLAG_ENTRY_CTX_MISSING;

      if(riskMoney <= 0.0)
         flags |= XAU_AN_FLAG_RISK_UNKNOWN;

      int partialCount = (XAU_AnAggs[i].outDeals > 1)
                         ? XAU_AnAggs[i].outDeals - 1
                         : 0;

      if(partialCount > 0)
         flags |= XAU_AN_FLAG_PARTIAL_CLOSED;

      int timeInTradeSec = 0;
      if(XAU_AnAggs[i].lastOut > XAU_AnAggs[i].firstIn)
         timeInTradeSec = (int)((long)XAU_AnAggs[i].lastOut -
                                (long)XAU_AnAggs[i].firstIn);

      double recordVolume = (XAU_AnAggs[i].volIn > 0.0)
                            ? XAU_AnAggs[i].volIn
                            : entryVolume;

      int recordIndex = ArraySize(XAU_AnTrades);

      if(recordIndex >= XAU_ANALYTICS_MAX_TRADES)
         break;

      XAU_AnTradeRec rec;

      rec.posId      = posId;
      rec.openTime   = XAU_AnAggs[i].firstIn;
      rec.closeTime  = XAU_AnAggs[i].lastOut;
      rec.dir        = XAU_AnAggs[i].dir;
      rec.volume     = recordVolume;
      rec.openPrice  = XAU_AnAggs[i].openPrice;
      rec.closePrice = XAU_AnAggs[i].closePrice;
      rec.profit     = XAU_AnAggs[i].profit;
      rec.commission = XAU_AnAggs[i].commission;
      rec.swap       = XAU_AnAggs[i].swap;
      rec.fee        = XAU_AnAggs[i].fee;
      rec.net        = XAU_AnAggs[i].profit + XAU_AnAggs[i].commission +
                       XAU_AnAggs[i].swap + XAU_AnAggs[i].fee;
      rec.exitCode   = exitCode;
      rec.slOrigin   = slOrigin;
      rec.dealReason = XAU_AnAggs[i].lastOutReason;
      rec.klass      = klass;
      rec.bahrainDay = XAU_AnBahrainDayStart(XAU_AnAggs[i].lastOut);
      rec.flags      = flags;
      // ---- Schema 2 fields (appended columns only) -------------------
      // Values come either from the persisted entry snapshot or from the
      // deal history measured above. Where neither was possible the field
      // stays zero and the matching flag marks it as not measured, so a
      // zero is never read as a confirmed measurement.
      rec.ticket         = (long)posId;
      rec.initialSL      = initialSL;
      rec.initialTP      = initialTP;
      rec.requestedSL    = requestedSL;
      rec.requestedTP    = requestedTP;
      rec.firstSL        = firstSL;
      rec.lastSL         = observedSL;
      rec.stopMods       = stopMods;
      rec.outVolume      = XAU_AnAggs[i].volOut;
      rec.outDeals       = XAU_AnAggs[i].outDeals;
      rec.partialCount   = partialCount;
      rec.deals          = XAU_AnAggs[i].deals;
      rec.vwapExit       = vwapExit;
      rec.entrySlipPts   = entrySlipPts;
      rec.exitSlipPts    = exitSlipPts;
      rec.spreadEntryPts = spreadPoints;
      rec.mfePts         = mfePts;
      rec.maePts         = maePts;
      rec.mfeR           = mfeR;
      rec.maeR           = maeR;
      rec.timeInTradeSec = timeInTradeSec;
      rec.riskMoney      = riskMoney;
      rec.entryRetcode   = entryRetcode;
      rec.entryLatencyMs = entryLatencyMs;
      rec.signalBarTime  = signalBarTime;
      rec.bbUpper        = ctxBbUpper;
      rec.bbLower        = ctxBbLower;
      rec.bbMid          = ctxBbMid;
      rec.rsi            = ctxRsi;
      rec.emaM15Fast     = ctxEmaM15Fast;
      rec.emaM15Slow     = ctxEmaM15Slow;
      rec.emaH1Fast      = ctxEmaH1Fast;
      rec.emaH1Slow      = ctxEmaH1Slow;
      rec.trendDir       = ctxTrendDir;
      rec.m15Sep         = ctxM15Sep;
      rec.h1Sep          = ctxH1Sep;
      rec.m15Slope       = ctxM15Slope;
      rec.h1Slope        = ctxH1Slope;
      rec.m15Atr         = ctxM15Atr;
      rec.h1Atr          = ctxH1Atr;
      rec.volState       = ctxVolState;
      rec.volRatio       = ctxVolRatio;

      // Without a broker-confirmed initial stop a row cannot feed
      // R-multiple statistics, so it is marked as a legacy-class row.
      if(initialSL <= 0.0)
         rec.flags |= XAU_AN_FLAG_LEGACY_ROW;

      rec.schema = XAU_AN_SCHEMA_VERSION;
      // 04B-3H: schema 2 fields appended above.                                                                                                                                                                                                                                      
      XAU_AnLedgerAdd(rec);
      // The entry-state row is only dropped once its ledger row is durable.
      // A trade that is still pending keeps its state and is retried, so a
      // failed write can never silently lose a completed position.
      int ledgerIndex = ArraySize(XAU_AnTrades) - 1;

      if(ledgerIndex >= 0 && XAU_AnTrades[ledgerIndex].posId == posId &&
         XAU_AnTrades[ledgerIndex].persisted)
         XAU_AnRemoveState(posId);

      newRecords++;
   }

   XAU_AnPartialSkipped = partialSkipped;

   if(newRecords > 0)
   {
      Print("[ANALYTICS] Scan complete: ", newRecords,
            " new completed trade(s) recorded. Ledger=",
            ArraySize(XAU_AnTrades));
   }

   if(XAU_AnStateDirty)
      XAU_AnSaveState();
}

//+------------------------------------------------------------------+
//| Note the live trend classification so an entry can be attributed |
//| to the classification that was current when the EA opened it.    |
//+------------------------------------------------------------------+
void XAU_AnalyticsNoteTrendState(const int state)
{
   if(state < 0 || state >= XAU_ANALYTICS_CLASS_COUNT)
      return;

   XAU_AnTrendState = state;
}

//+------------------------------------------------------------------+
//| Publish the signal-time context of the bar that produced a signal|
//|                                                                  |
//| The scalping engine calls this from the exact place where the     |
//| BUY/SELL decision was taken, so the published values are the ones |
//| the signal calculation used. Nothing is recalculated later. The   |
//| context is consumed once by the entry capture and cleared, so a   |
//| snapshot can never be attached to a later position.              |
//| ANALYTICS ONLY: the call has no return value and cannot change a  |
//| signal.                                                          |
//+------------------------------------------------------------------+
void XAU_AnalyticsNoteSignalContext(const XAU_AnSignalCtx &ctx)
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled || XAU_AnOptimizationMode)
      return;

   XAU_AnSignalContext = ctx;
   XAU_AnSignalContext.valid = (ctx.signal != 0 && ctx.barTime > 0) ? 1 : 0;
}

//+------------------------------------------------------------------+
//| Publish the execution facts of an entry request                  |
//|                                                                  |
//| Consumed once by the entry capture, so an execution can never be  |
//| attributed to a different position. ANALYTICS ONLY.              |
//+------------------------------------------------------------------+
void XAU_AnalyticsNoteEntryExecution(const XAU_AnEntryExec &exec)
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled || XAU_AnOptimizationMode)
      return;

   XAU_AnEntryExecution = exec;
   XAU_AnEntryExecution.valid =
      (exec.signal != 0 && exec.expectedEntry > 0.0) ? 1 : 0;
}

//+------------------------------------------------------------------+
//| Money risked between an entry price and a stop, in account       |
//| currency. Returns 0 when the symbol does not expose a usable tick |
//| size or tick value, so an unmeasurable risk is reported as        |
//| unknown instead of being estimated.                               |
//+------------------------------------------------------------------+
double XAU_AnRiskMoney(const string symbol, const double entryPrice,
                       const double stopPrice, const double volume)
{
   if(entryPrice <= 0.0 || stopPrice <= 0.0 || volume <= 0.0)
      return 0.0;

   double tickSize  = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE);

   if(tickSize <= 0.0 || tickValue <= 0.0)
      return 0.0;

   double ticks = MathAbs(entryPrice - stopPrice) / tickSize;

   if(!MathIsValidNumber(ticks) || ticks <= 0.0)
      return 0.0;

   return ticks * tickValue * volume;
}

//+------------------------------------------------------------------+
//| Finalise the entry stop snapshot from the confirmed broker stops |
//|                                                                  |
//| Called only after XAU_TradeApplyActualFillStops reported success, |
//| so the recorded initial SL/TP are the stops the broker accepted,  |
//| never the provisional request. A finalised snapshot is never      |
//| overwritten, which keeps a repeated call harmless.                |
//| ANALYTICS ONLY: reads positions, never modifies them.             |
//+------------------------------------------------------------------+
void XAU_AnalyticsFinaliseEntryStops(const string symbol)
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled)
      return;

   if(!XAU_AnSymbolMatches(symbol))
      return;

   bool changed = false;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(!XAU_AnSymbolMatches(PositionGetString(POSITION_SYMBOL)))
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != XAU_AnMagic)
         continue;

      long posId = (long)PositionGetInteger(POSITION_IDENTIFIER);

      if(posId <= 0)
         continue;

      int index = XAU_AnFindState(posId);

      if(index < 0)
         continue;

      if(XAU_AnStates[index].stopsFinalised == 1)
         continue;

      double confirmedSL = PositionGetDouble(POSITION_SL);
      double confirmedTP = PositionGetDouble(POSITION_TP);

      // Nothing confirmed yet: the snapshot stays provisional and is
      // reported as missing rather than as a measured stop.
      if(confirmedSL <= 0.0 && confirmedTP <= 0.0)
         continue;

      XAU_AnStates[index].initialSL      = confirmedSL;
      XAU_AnStates[index].initialTP      = confirmedTP;
      XAU_AnStates[index].firstSL        = confirmedSL;
      XAU_AnStates[index].lastSL         = confirmedSL;
      XAU_AnStates[index].stopMods       = 0;
      XAU_AnStates[index].stopsFinalised = 1;
      changed = true;

      Print("[ANALYTICS] ENTRY STOPS FINALISED | PosId=", IntegerToString(posId),
            " | SL=", DoubleToString(confirmedSL, XAU_AnPriceDigits()),
            " | TP=", DoubleToString(confirmedTP, XAU_AnPriceDigits()));
   }

   // The confirmed snapshot must survive a restart, so it is persisted now.
   if(changed)
   {
      XAU_AnStateDirty = true;
      XAU_AnSaveState();
   }
}


//+------------------------------------------------------------------+
//| Capture the entry context of a position the EA has just opened   |
//+------------------------------------------------------------------+
void XAU_AnalyticsCaptureNewPosition(const string symbol)
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled)
      return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(!XAU_AnSymbolMatches(PositionGetString(POSITION_SYMBOL)))
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != XAU_AnMagic)
         continue;

      long posId = (long)PositionGetInteger(POSITION_IDENTIFIER);

      if(posId <= 0)
         continue;

      int index = XAU_AnFindState(posId);

      if(index < 0)
      {
         index = XAU_AnCreateState(posId);

         if(index < 0)
            continue;
      }

      XAU_AnStates[index].openTime  = (datetime)PositionGetInteger(POSITION_TIME);
      XAU_AnStates[index].openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      XAU_AnStates[index].lastSL    = PositionGetDouble(POSITION_SL);
      XAU_AnStates[index].dir       = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE)
                                       == POSITION_TYPE_BUY) ? 1 : -1;
      XAU_AnStates[index].klass     = XAU_AnTrendState;
      XAU_AnStates[index].captured  = 1;

      // ---- 04B-3H: attach the one-shot signal and execution contexts ----
      // The signal context is accepted only when its bar belongs to this
      // entry (not newer, not older than the allowed window) and describes
      // the same direction. A stale context is left unmeasured instead of
      // being associated with a position it does not describe.
      if(XAU_AnStates[index].ctxValid == 0 && XAU_AnSignalContext.valid == 1)
      {
         long ctxAge = (long)XAU_AnStates[index].openTime -
                       (long)XAU_AnSignalContext.barTime;

         if(ctxAge >= 0 &&
            ctxAge <= XAU_AN_SIGNAL_CONTEXT_MAX_AGE &&
            XAU_AnStates[index].dir == XAU_AnSignalContext.signal)
         {
            XAU_AnStates[index].ctxValid      = 1;
            XAU_AnStates[index].signalBarTime = XAU_AnSignalContext.barTime;
            XAU_AnStates[index].bbUpper       = XAU_AnSignalContext.bbUpper;
            XAU_AnStates[index].bbLower       = XAU_AnSignalContext.bbLower;
            XAU_AnStates[index].bbMid         = XAU_AnSignalContext.bbMid;
            XAU_AnStates[index].rsi           = XAU_AnSignalContext.rsi;
            XAU_AnStates[index].emaM15Fast    = XAU_AnSignalContext.emaM15Fast;
            XAU_AnStates[index].emaM15Slow    = XAU_AnSignalContext.emaM15Slow;
            XAU_AnStates[index].emaH1Fast     = XAU_AnSignalContext.emaH1Fast;
            XAU_AnStates[index].emaH1Slow     = XAU_AnSignalContext.emaH1Slow;
            XAU_AnStates[index].trendDir      = XAU_AnSignalContext.trendDir;
            XAU_AnStates[index].m15Sep        = XAU_AnSignalContext.m15Sep;
            XAU_AnStates[index].h1Sep         = XAU_AnSignalContext.h1Sep;
            XAU_AnStates[index].m15Slope      = XAU_AnSignalContext.m15Slope;
            XAU_AnStates[index].h1Slope       = XAU_AnSignalContext.h1Slope;
            XAU_AnStates[index].m15Atr        = XAU_AnSignalContext.m15Atr;
            XAU_AnStates[index].h1Atr         = XAU_AnSignalContext.h1Atr;
            XAU_AnStates[index].volState      = XAU_AnSignalContext.volState;
            XAU_AnStates[index].volRatio      = XAU_AnSignalContext.volRatio;
         }
         else
         {
            XAU_AnStates[index].ctxValid = 0;

            Print("[ANALYTICS] WARNING: signal context rejected for posId=",
                  IntegerToString(posId),
                  " (bar=", TimeToString(XAU_AnSignalContext.barTime, TIME_DATE | TIME_SECONDS),
                  " age=", IntegerToString(ctxAge), "s).",
                  " The entry is recorded with its market context missing.");
         }
      }

      // Execution facts: expected price, requested stops, spread, volume and
      // the money risked at the requested stop. A zero risk stays flagged as
      // unknown instead of being replaced by an estimate.
      if(XAU_AnStates[index].expectedEntry <= 0.0 &&
         XAU_AnEntryExecution.valid == 1 &&
         XAU_AnEntryExecution.signal == XAU_AnStates[index].dir)
      {
         XAU_AnStates[index].expectedEntry  = XAU_AnEntryExecution.expectedEntry;
         XAU_AnStates[index].requestedSL    = XAU_AnEntryExecution.requestedSL;
         XAU_AnStates[index].requestedTP    = XAU_AnEntryExecution.requestedTP;
         XAU_AnStates[index].spreadPoints   = XAU_AnEntryExecution.spreadPoints;
         XAU_AnStates[index].volume         = XAU_AnEntryExecution.volume;
         XAU_AnStates[index].riskMoney      = XAU_AnEntryExecution.riskMoney;
         XAU_AnStates[index].entryRetcode   = XAU_AnEntryExecution.retcode;
         XAU_AnStates[index].entryLatencyMs = XAU_AnEntryExecution.latencyMs;
      }

      XAU_AnStateDirty              = true;

      Print("[ANALYTICS] ENTRY CAPTURED | PosId=", IntegerToString(posId),
            " | ", (XAU_AnStates[index].dir > 0 ? "BUY" : "SELL"),
            " | Volume=", DoubleToString(PositionGetDouble(POSITION_VOLUME), 2),
            " | Open=", DoubleToString(XAU_AnStates[index].openPrice, XAU_AnPriceDigits()),
            " | SL=", DoubleToString(XAU_AnStates[index].lastSL, XAU_AnPriceDigits()),
            " | OpenTime=", TimeToString(XAU_AnStates[index].openTime, TIME_DATE | TIME_MINUTES),
            " | Class=", XAU_AnClassName(XAU_AnStates[index].klass));
   }

   // The one-shot contexts are consumed: clearing them guarantees that a
   // later position cannot inherit this entry's signal or execution facts.
   XAU_AnSignalContext.valid = 0;
   XAU_AnEntryExecution.valid = 0;

   // The entry context must survive a restart, so it is written immediately.
   XAU_AnSaveState();
}

//+------------------------------------------------------------------+
//| Observe open EA positions: keep the latest stop-loss evidence    |
//+------------------------------------------------------------------+
void XAU_AnObservePositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(!XAU_AnSymbolMatches(PositionGetString(POSITION_SYMBOL)))
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != XAU_AnMagic)
         continue;

      long posId = (long)PositionGetInteger(POSITION_IDENTIFIER);

      if(posId <= 0)
         continue;

      int index = XAU_AnFindState(posId);

      if(index < 0)
      {
         index = XAU_AnCreateState(posId);

         if(index < 0)
            continue;

         XAU_AnStates[index].openTime  = (datetime)PositionGetInteger(POSITION_TIME);
         XAU_AnStates[index].openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
         XAU_AnStates[index].dir       = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE)
                                          == POSITION_TYPE_BUY) ? 1 : -1;
         XAU_AnStates[index].klass     = 5;
         XAU_AnStates[index].captured  = 0;
         XAU_AnStateDirty              = true;

         Print("[ANALYTICS] WARNING: position ", IntegerToString(posId),
               " was found without an entry capture (restart or mid-flight start).",
               " Its market classification is reported as UNKNOWN instead of",
               " being inferred from the current market state.");
      }

      double stopLoss = PositionGetDouble(POSITION_SL);

      if(MathAbs(stopLoss - XAU_AnStates[index].lastSL) > 1e-8)
      {
         // Observed changes are counted only after the broker-confirmed
         // initial stops were finalised: before that, the difference is the
         // initial application and not a modification.
         if(XAU_AnStates[index].stopsFinalised == 1 &&
            XAU_AnStates[index].lastSL > 0.0)
            XAU_AnStates[index].stopMods++;

         XAU_AnStates[index].lastSL = stopLoss;
         XAU_AnStateDirty = true;
      }
   }
}

//+------------------------------------------------------------------+
//| Count EA positions that are still open                            |
//+------------------------------------------------------------------+
int XAU_AnCountOpenPositions()
{
   int count = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(!XAU_AnSymbolMatches(PositionGetString(POSITION_SYMBOL)))
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != XAU_AnMagic)
         continue;

      count++;
   }

   return count;
}

//+------------------------------------------------------------------+
//| Report section: overall performance                              |
//+------------------------------------------------------------------+
void XAU_AnPrintOverall()
{
   int total = ArraySize(XAU_AnTrades);
   int buys = 0;
   int sells = 0;
   int wins = 0;
   int losses = 0;
   int breakeven = 0;
   double netSum = 0.0;
   double grossProfit = 0.0;
   double grossLoss = 0.0;
   double winSum = 0.0;
   double lossSum = 0.0;
   double largestWin = 0.0;
   double largestLoss = 0.0;

   for(int i = 0; i < total; i++)
   {
      XAU_AnTradeRec rec = XAU_AnTrades[i];

      netSum += rec.net;

      if(rec.dir > 0)
         buys++;
      else if(rec.dir < 0)
         sells++;

      if(MathAbs(rec.net) <= InpAnalyticsBreakevenTolerance)
      {
         breakeven++;
      }
      else if(rec.net > 0.0)
      {
         wins++;
         winSum += rec.net;
         grossProfit += rec.net;

         if(rec.net > largestWin)
            largestWin = rec.net;
      }
      else
      {
         losses++;
         lossSum += rec.net;
         grossLoss += rec.net;

         if(rec.net < largestLoss)
            largestLoss = rec.net;
      }
   }

   string winRate = XAU_AnHistoryComplete
                    ? XAU_AnPercentText(wins, total)
                    : "n/a (history incomplete)";
   string lossRate = XAU_AnHistoryComplete
                     ? XAU_AnPercentText(losses, total)
                     : "n/a (history incomplete)";

   Print("----- OVERALL PERFORMANCE -----");
   Print("Total Trades: ", total);
   Print("BUY Trades: ", buys);
   Print("SELL Trades: ", sells);
   Print("Winning Trades: ", wins);
   Print("Losing Trades: ", losses);
   Print("Breakeven Trades: ", breakeven);
   Print("Win Rate: ", winRate);
   Print("Loss Rate: ", lossRate);
   Print("Net P/L: ", XAU_AnMoney(netSum));
   Print("Gross Profit: ", XAU_AnMoney(grossProfit));
   Print("Gross Loss: ", XAU_AnMoney(grossLoss));
   Print("Profit Factor: ",
         (grossLoss < 0.0 ? DoubleToString(grossProfit / MathAbs(grossLoss), 2)
                          : "n/a (no losing trades)"));
   Print("Average Win: ",
         (wins > 0 ? XAU_AnMoney(winSum / (double)wins) : "n/a"));
   Print("Average Loss: ",
         (losses > 0 ? XAU_AnMoney(lossSum / (double)losses) : "n/a"));
   Print("Largest Win: ", XAU_AnMoney(largestWin));
   Print("Largest Loss: ", XAU_AnMoney(largestLoss));
}

//+------------------------------------------------------------------+
//| Report section: BUY and SELL performance                         |
//+------------------------------------------------------------------+
void XAU_AnPrintSide(const string label, const int direction)
{
   int total = 0;
   int wins = 0;
   int losses = 0;
   int breakeven = 0;
   double netSum = 0.0;
   double winSum = 0.0;
   double lossSum = 0.0;

   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
   {
      XAU_AnTradeRec rec = XAU_AnTrades[i];

      if(rec.dir != direction)
         continue;

      total++;
      netSum += rec.net;

      if(MathAbs(rec.net) <= InpAnalyticsBreakevenTolerance)
      {
         breakeven++;
      }
      else if(rec.net > 0.0)
      {
         wins++;
         winSum += rec.net;
      }
      else
      {
         losses++;
         lossSum += rec.net;
      }
   }

   Print("----- ", label, " PERFORMANCE -----");
   Print("Trades: ", total);
   Print("Wins: ", wins);
   Print("Losses: ", losses);
   Print("Breakeven: ", breakeven);
   Print("Win Rate: ",
         (XAU_AnHistoryComplete ? XAU_AnPercentText(wins, total)
                                : "n/a (history incomplete)"));
   Print("Net P/L: ", XAU_AnMoney(netSum));
   Print("Average Win: ", (wins > 0 ? XAU_AnMoney(winSum / (double)wins) : "n/a"));
   Print("Average Loss: ", (losses > 0 ? XAU_AnMoney(lossSum / (double)losses) : "n/a"));
}

//+------------------------------------------------------------------+
//| Report section: exit-reason summary                              |
//+------------------------------------------------------------------+
void XAU_AnPrintExits()
{
   int counts[XAU_ANALYTICS_EXIT_COUNT];
   double netByExit[XAU_ANALYTICS_EXIT_COUNT];

   ArrayInitialize(counts, 0);
   ArrayInitialize(netByExit, 0.0);

   int total = ArraySize(XAU_AnTrades);
   int fromPrice = 0;
   int unproven = 0;
   int stopOuts = 0;

   for(int i = 0; i < total; i++)
   {
      XAU_AnTradeRec rec = XAU_AnTrades[i];

      if(rec.exitCode >= 0 && rec.exitCode < XAU_ANALYTICS_EXIT_COUNT)
      {
         counts[rec.exitCode]++;
         netByExit[rec.exitCode] += rec.net;
      }

      if(rec.exitCode == XAU_AN_EXIT_SL)
      {
         if((rec.flags & XAU_AN_FLAG_SL_FROM_PRICE) != 0)
            fromPrice++;

         if(rec.slOrigin == XAU_AN_SL_ORIGIN_UNKNOWN)
            unproven++;
      }

      if((rec.flags & XAU_AN_FLAG_STOPOUT) != 0)
         stopOuts++;
   }

   Print("----- EXIT REASON SUMMARY -----");
   Print("TP Hits: ", counts[XAU_AN_EXIT_TP],
         " (", XAU_AnRateText(counts[XAU_AN_EXIT_TP], total), ")",
         " | Net P/L: ", XAU_AnMoney(netByExit[XAU_AN_EXIT_TP]));
   Print("SL Hits: ", counts[XAU_AN_EXIT_SL],
         " (", XAU_AnRateText(counts[XAU_AN_EXIT_SL], total), ")",
         " | Net P/L: ", XAU_AnMoney(netByExit[XAU_AN_EXIT_SL]));
   Print("Break-Even Exits: ", counts[XAU_AN_EXIT_BE],
         " (", XAU_AnRateText(counts[XAU_AN_EXIT_BE], total), ")",
         " | Net P/L: ", XAU_AnMoney(netByExit[XAU_AN_EXIT_BE]));
   Print("Trailing Stop Exits: ", counts[XAU_AN_EXIT_TRAIL],
         " (", XAU_AnRateText(counts[XAU_AN_EXIT_TRAIL], total), ")",
         " | Net P/L: ", XAU_AnMoney(netByExit[XAU_AN_EXIT_TRAIL]));
   Print("Other/Unknown Exits: ", counts[XAU_AN_EXIT_OTHER],
         " (", XAU_AnRateText(counts[XAU_AN_EXIT_OTHER], total), ")",
         " | Net P/L: ", XAU_AnMoney(netByExit[XAU_AN_EXIT_OTHER]));
   Print("Broker Stop-Out Exits: ", stopOuts);
   Print("SL exits without an observed stop level: ", fromPrice);
   Print("SL exits with unproven stop origin: ", unproven);
   Print("SL stop-origin evidence: last observed position stop level",
         " (one observation per server second); nothing is inferred from",
         " the deal execution price.");
}

//+------------------------------------------------------------------+
//| Report section: daily performance (Bahrain trading days)         |
//+------------------------------------------------------------------+
int XAU_AnFindDay(const datetime day)
{
   for(int i = 0; i < ArraySize(XAU_AnDays); i++)
   {
      if(XAU_AnDays[i].day == day)
         return i;
   }

   return -1;
}

void XAU_AnPrintDaily()
{
   ArrayResize(XAU_AnDays, 0);

   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
   {
      XAU_AnTradeRec rec = XAU_AnTrades[i];

      int index = XAU_AnFindDay(rec.bahrainDay);

      if(index < 0)
      {
         int size = ArraySize(XAU_AnDays);

         if(size >= XAU_ANALYTICS_MAX_DAYS)
            continue;

         if(ArrayResize(XAU_AnDays, size + 1) != size + 1)
            continue;

         XAU_AnDays[size].day       = rec.bahrainDay;
         XAU_AnDays[size].total     = 0;
         XAU_AnDays[size].buys      = 0;
         XAU_AnDays[size].sells     = 0;
         XAU_AnDays[size].wins      = 0;
         XAU_AnDays[size].losses    = 0;
         XAU_AnDays[size].breakeven = 0;
         XAU_AnDays[size].exitTp    = 0;
         XAU_AnDays[size].exitSl    = 0;
         XAU_AnDays[size].exitBe    = 0;
         XAU_AnDays[size].exitTrail = 0;
         XAU_AnDays[size].exitOther = 0;
         XAU_AnDays[size].net       = 0.0;

         index = size;
      }

      XAU_AnDays[index].total++;
      XAU_AnDays[index].net += rec.net;

      if(rec.dir > 0)
         XAU_AnDays[index].buys++;
      else if(rec.dir < 0)
         XAU_AnDays[index].sells++;

      if(MathAbs(rec.net) <= InpAnalyticsBreakevenTolerance)
         XAU_AnDays[index].breakeven++;
      else if(rec.net > 0.0)
         XAU_AnDays[index].wins++;
      else
         XAU_AnDays[index].losses++;

      switch(rec.exitCode)
      {
         case XAU_AN_EXIT_TP:
            XAU_AnDays[index].exitTp++;
            break;
         case XAU_AN_EXIT_SL:
            XAU_AnDays[index].exitSl++;
            break;
         case XAU_AN_EXIT_BE:
            XAU_AnDays[index].exitBe++;
            break;
         case XAU_AN_EXIT_TRAIL:
            XAU_AnDays[index].exitTrail++;
            break;
         default:
            XAU_AnDays[index].exitOther++;
            break;
      }
   }

   // Ascending date order so the report reads chronologically.
   for(int i = 1; i < ArraySize(XAU_AnDays); i++)
   {
      for(int j = ArraySize(XAU_AnDays) - 1; j >= i; j--)
      {
         if(XAU_AnDays[j - 1].day > XAU_AnDays[j].day)
         {
            XAU_AnDayAgg daySwap = XAU_AnDays[j - 1];
            XAU_AnDays[j - 1] = XAU_AnDays[j];
            XAU_AnDays[j] = daySwap;
         }
      }
   }

   Print("----- DAILY PERFORMANCE (Bahrain UTC+", XAU_AnBahrainHours, ") -----");

   if(ArraySize(XAU_AnDays) == 0)
   {
      Print("No completed trades recorded. Days without completed trades are omitted.");
      return;
   }

   Print("BahrainDate | Completed | BUY | SELL | Wins | Losses | BE | Win Rate | TP | SL | BE | Trailing | Other | Net P/L");

   for(int i = 0; i < ArraySize(XAU_AnDays); i++)
   {
      Print(TimeToString(XAU_AnDays[i].day, TIME_DATE),
            " | ", XAU_AnDays[i].total,
            " | ", XAU_AnDays[i].buys,
            " | ", XAU_AnDays[i].sells,
            " | ", XAU_AnDays[i].wins,
            " | ", XAU_AnDays[i].losses,
            " | ", XAU_AnDays[i].breakeven,
            " | ", (XAU_AnHistoryComplete
                    ? XAU_AnPercentText(XAU_AnDays[i].wins, XAU_AnDays[i].total)
                    : "n/a"),
            " | ", XAU_AnDays[i].exitTp,
            " | ", XAU_AnDays[i].exitSl,
            " | ", XAU_AnDays[i].exitBe,
            " | ", XAU_AnDays[i].exitTrail,
            " | ", XAU_AnDays[i].exitOther,
            " | ", XAU_AnMoney(XAU_AnDays[i].net));
   }
}

//+------------------------------------------------------------------+
//| Report section: market classification performance                |
//+------------------------------------------------------------------+
void XAU_AnPrintClasses()
{
   Print("----- MARKET CLASSIFICATION PERFORMANCE -----");
   Print("Classification | Trades | Wins | Losses | Win Rate | Net P/L");

   for(int state = 0; state < XAU_ANALYTICS_CLASS_COUNT; state++)
   {
      int total = 0;
      int wins = 0;
      int losses = 0;
      double netSum = 0.0;

      for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
      {
         XAU_AnTradeRec rec = XAU_AnTrades[i];

         if(rec.klass != state)
            continue;

         total++;
         netSum += rec.net;

         if(MathAbs(rec.net) <= InpAnalyticsBreakevenTolerance)
            continue;

         if(rec.net > 0.0)
            wins++;
         else
            losses++;
      }

      Print(XAU_AnClassName(state),
            " | ", total,
            " | ", wins,
            " | ", losses,
            " | ", (XAU_AnHistoryComplete ? XAU_AnPercentText(wins, total) : "n/a"),
            " | ", XAU_AnMoney(netSum));
   }
}

//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Report section: measurement coverage and quality                 |
//|                                                                  |
//| Measured values are separated from legacy and unmeasured rows.    |
//| Averages are computed only over the rows that carry the           |
//| measurement, and R-multiples exclude every row without a          |
//| broker-confirmed initial stop.                                    |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Stop-exit slippage grouped by the stop that closed the position   |
//|                                                                  |
//| DEAL_REASON_SL covers the initial stop, the break-even stop and   |
//| the trailing stop, so one combined average would mix protection   |
//| exits with genuine stop-outs. Rows are grouped by the stop level  |
//| observed at exit time (rec.slOrigin), never by the sign of the    |
//| profit. Pre-schema-2 rows and rows whose slippage could not be    |
//| measured are excluded and counted, so an unavailable value never  |
//| enters an average. Every exit is counted in exactly one bucket.   |
//+------------------------------------------------------------------+
void XAU_AnPrintStopSlipByOrigin()
{
   int    counts[XAU_AN_SLIP_CATEGORY_COUNT];
   double sums[XAU_AN_SLIP_CATEGORY_COUNT];
   int    unavailable = 0;
   int    usedRows    = 0;

   ArrayInitialize(counts, 0);
   ArrayInitialize(sums, 0.0);

   for(int i = 0; i < ArraySize(XAU_AnTrades); i++)
   {
      XAU_AnTradeRec rec = XAU_AnTrades[i];

      // Only a stop-reason exit carries a stop origin and an exit slippage.
      if(rec.schema < XAU_AN_SCHEMA_VERSION)
         continue;

      if(rec.dealReason != DEAL_REASON_SL)
         continue;

      if((rec.flags & XAU_AN_FLAG_SLIP_UNAVAILABLE) != 0)
      {
         unavailable++;
         continue;
      }

      int origin = rec.slOrigin;

      if(origin < 0 || origin >= XAU_AN_SLIP_CATEGORY_COUNT)
         origin = XAU_AN_SL_ORIGIN_UNKNOWN;

      counts[origin]++;
      sums[origin] += rec.exitSlipPts;
      usedRows++;
   }

   if(usedRows > 0)
   {
      Print("Stop-exit slippage by stop origin (points, + = adverse)");

      for(int origin = 0; origin < XAU_AN_SLIP_CATEGORY_COUNT; origin++)
      {
         if(counts[origin] <= 0)
            continue;

         Print("  ", XAU_AnStopOriginLabel(origin),
               " | Exits=", counts[origin],
               " | Average=", DoubleToString(sums[origin] / (double)counts[origin], 1));
      }
   }
   else if(ArraySize(XAU_AnTrades) > 0)
      Print("Stop-exit slippage by stop origin: n/a (no measured stop exit)");

   if(unavailable > 0)
      Print("Stop exits with unavailable slippage measurement (excluded): ",
            unavailable);
}

void XAU_AnPrintMeasurements()
{
   int total = ArraySize(XAU_AnTrades);
   int withStops = 0;
   int legacyRows = 0;
   int ctxRows = 0;
   int riskRows = 0;
   int mfeRows = 0;
   int slipRows = 0;
   int slExitRows = 0;
   int partialRows = 0;
   int rRows = 0;

   double slipSum = 0.0;
   double exitSlipSum = 0.0;
   double mfeSum = 0.0;
   double maeSum = 0.0;
   double mfeRSum = 0.0;
   double maeRSum = 0.0;
   double stopModSum = 0.0;
   double timeSum = 0.0;

   for(int i = 0; i < total; i++)
   {
      XAU_AnTradeRec rec = XAU_AnTrades[i];

      bool legacy = (rec.schema < XAU_AN_SCHEMA_VERSION);

      if(legacy)
         legacyRows++;

      if(rec.initialSL > 0.0)
         withStops++;

      if(!legacy && (rec.flags & XAU_AN_FLAG_ENTRY_CTX_MISSING) == 0)
         ctxRows++;

      if(rec.riskMoney > 0.0)
         riskRows++;

      if(!legacy && (rec.flags & XAU_AN_FLAG_MFE_UNAVAILABLE) == 0)
      {
         mfeRows++;
         mfeSum += rec.mfePts;
         maeSum += rec.maePts;

         if(!legacy && rec.initialSL > 0.0)
         {
            rRows++;
            mfeRSum += rec.mfeR;
            maeRSum += rec.maeR;
         }
      }

      if(!legacy && (rec.flags & XAU_AN_FLAG_SLIP_UNAVAILABLE) == 0)
      {
         slipRows++;
         slipSum += rec.entrySlipPts;
      }

      if(!legacy && rec.dealReason == DEAL_REASON_SL && (rec.flags & XAU_AN_FLAG_SLIP_UNAVAILABLE) == 0)
      {
         slExitRows++;
         exitSlipSum += rec.exitSlipPts;
      }

      if(rec.partialCount > 0)
         partialRows++;

      stopModSum += (double)rec.stopMods;
      timeSum += (double)rec.timeInTradeSec;
   }

   Print("----- MEASUREMENT COVERAGE (ledger schema ",
         IntegerToString(XAU_AN_SCHEMA_VERSION), ") -----");
   Print("Records: ", total,
         " | With broker-confirmed initial stop: ", withStops,
         " | Pre-schema-2 legacy rows: ", legacyRows);
   Print("Signal context recorded: ", XAU_AnRateText(ctxRows, total));
   Print("Risk amount known: ", XAU_AnRateText(riskRows, total));
   Print("MFE/MAE available: ", XAU_AnRateText(mfeRows, total));
   Print("Entry slippage available: ", XAU_AnRateText(slipRows, total));
   Print("Positions with partial closes: ", partialRows);
   Print("Rows usable for R-multiples: ", rRows);

   if(total <= 0)
      return;

   if(slipRows > 0)
      Print("Average entry slippage (points, + = adverse): ",
            DoubleToString(slipSum / (double)slipRows, 1));

   if(slExitRows > 0)
   {
      XAU_AnPrintStopSlipByOrigin();
      Print("Combined stop-reason exit slippage, all stop types (points, + = adverse): ",
            DoubleToString(exitSlipSum / (double)slExitRows, 1));
   }

   if(mfeRows > 0)
      Print("Average MFE (points): ",
            DoubleToString(mfeSum / (double)mfeRows, 1),
            " | Average MAE (points): ",
            DoubleToString(maeSum / (double)mfeRows, 1));

   if(rRows > 0)
      Print("Average MFE (initial-risk multiples): ",
            DoubleToString(mfeRSum / (double)rRows, 2),
            " | Average MAE (initial-risk multiples): ",
            DoubleToString(maeRSum / (double)rRows, 2));
   else
      Print("R-multiple averages: n/a (no row with a broker-confirmed",
            " initial stop)");

   Print("Average stop modifications per position: ",
         DoubleToString(stopModSum / (double)MathMax(1, total - legacyRows), 2),
         " | Average time in trade (minutes): ",
         DoubleToString(timeSum / (double)MathMax(1, total - legacyRows) / 60.0, 1));
   Print("Note: MFE/MAE are measured from completed M1 bars, so they are",
         " bar extremes, not tick extremes. Exit slippage is reported only",
         " for stop-loss exits with an observed stop level and does not by",
         " itself prove a broker fault.");
}

//+------------------------------------------------------------------+
//| Full analytics report                                            |
//+------------------------------------------------------------------+
void XAU_AnalyticsPrintReport()
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled)
      return;

   Print("========== TRADE ANALYTICS REPORT ==========");
   Print("[ANALYTICS] Scope: Symbol=", XAU_AnSymbol,
         " Magic=", IntegerToString((long)XAU_AnMagic),
         " Records=", ArraySize(XAU_AnTrades),
         " LookbackDays=", InpAnalyticsLookbackDays,
         " BreakevenTolerance=", DoubleToString(InpAnalyticsBreakevenTolerance, 2));
   Print("[ANALYTICS] Time base: server-GMT offset=", XAU_AnServerGmtSeconds,
         "s (single current offset; historical server DST not modelled)",
         " | Bahrain offset=UTC+", XAU_AnBahrainHours);
   Print("[ANALYTICS] History read: ",
         (XAU_AnHistoryComplete ? "COMPLETE" : "UNAVAILABLE OR INCOMPLETE"));
   Print("[ANALYTICS] Open EA positions not counted yet: ",
         XAU_AnCountOpenPositions());

   if(XAU_AnPartialSkipped > 0)
   {
      Print("[ANALYTICS] WARNING: ", XAU_AnPartialSkipped,
            " position(s) had closing deals without an attributed entry",
            " inside the scan window and were NOT counted.");
   }

   if(XAU_AnDedupeUnavailable)
      Print("[ANALYTICS] DATA QUALITY: restart de-duplication was unavailable;",
            " the counts and percentages below are NOT confirmed and may",
            " include trades already recorded in an earlier session.");

   if(XAU_AnDedupeNotDurable)
      Print("[ANALYTICS] DATA QUALITY: CSV output is disabled; trades completed",
            " in this session are not persisted, so this report cannot be",
            " de-duplicated against a later restart.");

   XAU_AnPrintOverall();
   XAU_AnPrintExits();
   XAU_AnPrintSide("BUY", 1);
   XAU_AnPrintSide("SELL", -1);
   XAU_AnPrintDaily();
   XAU_AnPrintClasses();
   XAU_AnPrintMeasurements();
   // Persistence health is reported with the same report so a failed state or
   // ledger write is visible instead of silent.
   XAU_AnPrintPersistence();

   Print("[ANALYTICS] Ledger file: ",
         (XAU_AnCommonStorage ? "Common folder" : "MQL5 Files"),
         " -> ", XAU_AnTradesFile);
   Print("========== END TRADE ANALYTICS REPORT ==========");
}

//+------------------------------------------------------------------+
//| Bahrain day rollover: report on request only                     |
//+------------------------------------------------------------------+
void XAU_AnCheckDayRollover()
{
   datetime day = XAU_AnBahrainDayStart(TimeTradeServer());

   if(day == 0)
      return;

   if(XAU_AnLastReportDay == 0)
   {
      XAU_AnLastReportDay = day;
      return;
   }

   if(day != XAU_AnLastReportDay)
   {
      Print("[ANALYTICS] Bahrain trading day changed: ",
            TimeToString(XAU_AnLastReportDay, TIME_DATE), " -> ",
            TimeToString(day, TIME_DATE));

      XAU_AnLastReportDay = day;
   }
}

//+------------------------------------------------------------------+
//| Initialise the analytics module                                  |
//|                                                                  |
//| Parameters are passed in so this module has no dependency on the  |
//| declaration order of the trading modules.                        |
//| Returns false only for configuration problems; the caller must    |
//| never let analytics block trading.                               |
//+------------------------------------------------------------------+
bool XAU_AnalyticsInitialize(const string symbol,
                             const ulong magic,
                             const double breakEvenOffsetPoints,
                             const double initialStopPoints,
                             const int bahrainOffsetHours)
{
   if(XAU_AnInitialized)
      return true;

   if(!InpAnalyticsEnabled)
   {
      Print("[ANALYTICS] Disabled by input. No analytics output will be produced.");
      return true;
   }

   XAU_AnSymbol = (StringLen(symbol) > 0 ? symbol : _Symbol);
   XAU_AnMagic = magic;
   XAU_AnBreakEvenOffset = breakEvenOffsetPoints;
   XAU_AnInitialStopPoints = initialStopPoints;
   XAU_AnBahrainHours = bahrainOffsetHours;

   if(XAU_AnBahrainHours < -12 || XAU_AnBahrainHours > 14)
   {
      Print("[ANALYTICS] WARNING: invalid Bahrain offset ", XAU_AnBahrainHours,
            ". Falling back to the configured default of 3.");
      XAU_AnBahrainHours = 3;
   }

   // Server-to-GMT offset used to place a deal on the Bahrain clock. The
   // platform clock is not guaranteed to the second, so the value is rounded
   // to the nearest quarter hour and logged.
   long difference = (long)TimeTradeServer() - (long)TimeGMT();
   difference = (long)(MathRound((double)difference / 900.0) * 900.0);

   if(difference < -12 * 3600 || difference > 14 * 3600)
      difference = 0;

   XAU_AnServerGmtSeconds = (int)difference;

   string accountKey = XAU_AnAccountKey();

   // --- Storage isolation (R4 Step 1b) --------------------------------
   XAU_AnTesterMode       = (bool)MQLInfoInteger(MQL_TESTER);
   XAU_AnOptimizationMode = (bool)MQLInfoInteger(MQL_OPTIMIZATION);
   XAU_AnCommonStorage    = XAU_AnTesterMode;

   // A tester run names its files after the tested period (the model start
   // time the tester supplies) plus the real computer clock, so two monthly
   // runs never share a file even when they are started on the same day,
   // and a repeated run of the same period truncates only its own file.
   // The live file name carries no suffix, so this path can never reach it.
   string runKey = "";

   if(XAU_AnTesterMode)
   {
      string stamp = XAU_AnRunStamp();

      runKey = "_TESTER_" + stamp;

      // A name that already exists belongs to another run: it is never
      // reused, so a running backtest cannot be truncated by a new one.
      for(int attempt = 2; attempt <= 50; attempt++)
      {
         string candidate = "XAU_TradeAnalytics_Trades_" + accountKey +
                            runKey + ".csv";

         if(!FileIsExist(candidate, FILE_COMMON))
            break;

         runKey = "_TESTER_" + stamp + "_" + IntegerToString(attempt);
      }
   }

   XAU_AnTradesFile = "XAU_TradeAnalytics_Trades_" + accountKey + runKey + ".csv";
   XAU_AnStateFile  = "XAU_TradeAnalytics_State_" + accountKey + runKey + ".csv";

   // Two generations plus the temporary file of an interrupted save. They
   // live in the same folder as the state file, so FileMove() never crosses
   // a directory boundary.
   XAU_AnStateFileTmp = XAU_AnStateFile + XAU_AN_STATE_SUFFIX_TMP;
   XAU_AnStateFileBak = XAU_AnStateFile + XAU_AN_STATE_SUFFIX_BAK;

   XAU_AnStatePrimaryValid  = false;
   XAU_AnStateWriteFailed   = false;
   XAU_AnStateSaveOk        = 0;
   XAU_AnStateSaveFail      = 0;
   XAU_AnLedgerWriteOk      = 0;
   XAU_AnLedgerWriteFail    = 0;
   XAU_AnLedgerPending      = 0;
   XAU_AnDuplicateBlocked   = 0;
   XAU_AnRecoveryCount      = 0;
   XAU_AnForeignRowsKept    = 0;
   XAU_AnLastAppendOk       = false;
   XAU_AnSourceStateFile    = "";
   XAU_AnSourceStateRecords = 0;

   XAU_AnInitialized = true;

   bool testerMode = XAU_AnTesterMode;

   if(XAU_AnOptimizationMode)
      Print("[ANALYTICS] Optimisation mode: every analytics file write is",
            " disabled. Records stay in memory for this pass only.");

   if(testerMode)
   {
      // A tester run starts with an empty ledger: position identifiers of a
      // previous run must never suppress this run's records.
      ArrayResize(XAU_AnTrades, 0);
      XAU_AnResetLedgerFile();
   }
   else
   {
      XAU_AnLoadLedger();

      // Without CSV output nothing can be persisted, so the de-duplication
      // chain is broken for trades completed after this point.
      if(!InpAnalyticsWriteCsv)
      {
         XAU_AnDedupeNotDurable = true;

         Print("[ANALYTICS] WARNING: CSV output is disabled. Trades completed in",
               " this session are not persisted, so a later restart cannot",
               " de-duplicate them and may count them again.");
      }
   }

   // A tester run never inherits an open-position state file: position
   // identifiers repeat between runs, so a stale entry context would supply
   // a wrong classification and a wrong stop level.
   if(!testerMode)
      XAU_AnLoadState();

   Print("[ANALYTICS] Initialized. Symbol=", XAU_AnSymbol,
         " Magic=", IntegerToString((long)XAU_AnMagic),
         " BreakEvenOffsetPoints=", DoubleToString(XAU_AnBreakEvenOffset, 1),
         " InitialStopPoints=", DoubleToString(XAU_AnInitialStopPoints, 1),
         " Bahrain=UTC+", XAU_AnBahrainHours,
         " ServerGmtOffsetSeconds=", XAU_AnServerGmtSeconds,
         " Mode=", (testerMode ? "TESTER (ledger in the shared Common folder)"
                             : "LIVE (ledger persisted)"),
         " LedgerFile=", XAU_AnTradesFile);

   XAU_AnalyticsScanHistory();

   XAU_AnLastReportDay = XAU_AnBahrainDayStart(TimeTradeServer());

   return true;
}

//+------------------------------------------------------------------+
//| Per-tick entry point (called from the trade manager)             |
//+------------------------------------------------------------------+
void XAU_AnalyticsOnTick(const string symbol)
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled)
      return;

   // An optimisation pass keeps no analytics and must not rescan history.
   if(XAU_AnOptimizationMode)
      return;

   datetime now = TimeCurrent();

   // Set when an EA position disappears, which means its completed volume is
   // already in the deal history.
   bool closedSinceLastPass = false;

   // Stop-loss evidence only changes when the position manager changes it,
   // so one observation per server second is enough and keeps the per-tick
   // cost negligible.
   if(now != XAU_AnLastObserve)
   {
      XAU_AnLastObserve = now;

      XAU_AnObservePositions();

      // An EA position that has just disappeared is reported immediately,
      // because its closing deals are already in the history. The periodic
      // scan below is only a safety net, so a busy tick stream never repeats
      // a full history read on every pass.
      int openNow = XAU_AnCountOpenPositions();

      if(openNow < XAU_AnLastOpenCount)
         closedSinceLastPass = true;

      XAU_AnLastOpenCount = openNow;
   }

   if(!closedSinceLastPass &&
      XAU_AnLastScan != 0 &&
      now - XAU_AnLastScan < XAU_ANALYTICS_SCAN_SECONDS)
      return;

   XAU_AnLastScan = now;

   XAU_AnalyticsScanHistory();
   XAU_AnCheckDayRollover();
}

//+------------------------------------------------------------------+
//| Shutdown entry point: final catch-up and report                  |
//+------------------------------------------------------------------+
void XAU_AnalyticsOnShutdown()
{
   if(!XAU_AnInitialized || !InpAnalyticsEnabled)
      return;

   // An optimisation pass has nothing to persist and must not rescan.
   if(XAU_AnOptimizationMode)
      return;

   // A position may have closed after the last throttled scan.
   XAU_AnalyticsScanHistory();
   XAU_AnObservePositions();

   if(XAU_AnStateDirty)
      XAU_AnSaveState();

   // Final retry of a ledger row that is still pending, so the report below
   // reflects what is actually durable. A duplicate is impossible: the retry
   // is keyed by position identifier and the ledger contains no such row yet.
   XAU_AnRetryPendingLedger();

   XAU_AnalyticsPrintReport();
}

#endif
