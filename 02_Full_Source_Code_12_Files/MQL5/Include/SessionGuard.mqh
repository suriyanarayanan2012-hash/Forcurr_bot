//+------------------------------------------------------------------+
//| SessionGuard.mqh                                                 |
//| 04B-3O-R6 - broker-aware market session protection               |
//|                                                                  |
//| Responsibilities                                                 |
//|  * Resolve the broker's published schedule in SERVER time through |
//|    SymbolInfoSessionTrade() and SymbolInfoSessionQuote().         |
//|  * Block NEW ENTRIES inside the pre-close cutoff, outside a       |
//|    published session, when the schedule is unknown, when quotes   |
//|    are stale or invalid, or when the spread is dislocated.        |
//|  * Close EA-OWNED positions before a scheduled close and on a     |
//|    confirmed unexpected quote cessation, with controlled retry    |
//|    and terminal-confirmed results.                                |
//|                                                                  |
//| Boundaries                                                       |
//|  * Never opens a position, never modifies a stop, never changes   |
//|    risk state, never touches pending orders.                     |
//|  * Never manages manual, foreign-magic or other-symbol positions. |
//|  * Never reads or writes risk-controller Global Variables, so     |
//|    lock-before-liquidation is untouched.                         |
//|  * Scheduling uses TimeTradeServer() only. TimeCurrent() is the   |
//|    last tick stamp and freezes when a symbol stops quoting.       |
//|  * The published session OPEN is treated as "not earlier than":   |
//|    real fresh quotes are still required before entries resume.    |
//|                                                                  |
//| Include order: EAConfig.mqh must precede this file (inputs).      |
//| This module declares its own CTrade instance and uses no other    |
//| project module.                                                   |
//+------------------------------------------------------------------+
#ifndef XAUUSD_SESSION_GUARD_MQH
#define XAUUSD_SESSION_GUARD_MQH

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| Fixed capacities                                                 |
//+------------------------------------------------------------------+
#define XAU_SESS_MAX_SESSIONS_PER_DAY 12
#define XAU_SESS_MAX_WINDOWS          128
#define XAU_SESS_HORIZON_DAYS         8
#define XAU_SESS_MAX_TRACKED          8
#define XAU_SESS_LOG_INTERVAL_SECONDS 300

// A spread this far beyond the reopening threshold is treated as a
// dislocation worth a protective exit. It is a multiple of the configured
// reopening limit, not a separate hardcoded price level.
#define XAU_SESS_DANGEROUS_SPREAD_MULTIPLE 4

// A dislocation must persist this long before a protective exit is sent,
// so a single bad print never closes a position.
#define XAU_SESS_DANGER_CONFIRM_SECONDS 10

// Diagnostic identifiers. Kept as plain constants so they can size arrays.
#define XAU_SESS_LOG_OPEN          0
#define XAU_SESS_LOG_CUTOFF        1
#define XAU_SESS_LOG_WARNING       2
#define XAU_SESS_LOG_STARTED       3
#define XAU_SESS_LOG_CONFIRMED     4
#define XAU_SESS_LOG_FAILED        5
#define XAU_SESS_LOG_UNKNOWN       6
#define XAU_SESS_LOG_REOPEN_WAIT   7
#define XAU_SESS_LOG_REOPEN_OK     8
#define XAU_SESS_LOG_SPREAD        9
#define XAU_SESS_LOG_STALE         10
#define XAU_SESS_LOG_CLOSED        11
#define XAU_SESS_LOG_COUNT         12

//+------------------------------------------------------------------+
//| One absolute session window in server time                       |
//+------------------------------------------------------------------+
struct XAU_SessionWindow
{
   datetime start;
   datetime end;
   int      dow;
   bool     crossesMidnight;
};

//+------------------------------------------------------------------+
//| Resolved state for the current instant                           |
//+------------------------------------------------------------------+
struct XAU_SessionSnapshot
{
   bool     scheduleKnown;
   bool     insideSession;
   int      minutesToClose;      // -1 when outside every session
   int      closeBufferMinutes;  // weekend aware
   int      entryCutoffMinutes;
   int      dow;                 // weekday the current window started on
   datetime sessionStart;
   datetime sessionEnd;
   datetime nextOpen;
   int      minutesToOpen;       // -1 when no further opening is projected
};

//+------------------------------------------------------------------+
//| Quote health snapshot                                            |
//+------------------------------------------------------------------+
struct XAU_SessionQuote
{
   bool     ok;             // SymbolInfoTick succeeded
   bool     valid;          // bid > 0, ask >= bid, point > 0
   bool     fresh;          // age <= InpSessionTickMaxAgeSeconds
   double   bid;
   double   ask;
   double   spreadPoints;
   datetime tickTime;
   long     ageSeconds;
};

//+------------------------------------------------------------------+
//| Module state                                                     |
//+------------------------------------------------------------------+
CTrade   XAU_SessTrade;

bool     XAU_SessEnabled          = false;
bool     XAU_SessInitialised      = false;
string   XAU_SessSymbol           = "";

bool     XAU_SessCacheValid       = false;
datetime XAU_SessCacheBuilt       = 0;
bool     XAU_SessScheduleKnown    = false;
int      XAU_SessWeekSessions     = 0;
int      XAU_SessWindowCount      = 0;
datetime XAU_SessLastFingerprint  = 0;
int      XAU_SessLastWeekSessions = -1;

XAU_SessionWindow XAU_SessWindows[];

// Reopening confirmation accumulator.
datetime XAU_SessReopenSince      = 0;
bool     XAU_SessReopenConfirmed  = false;

// Dangerous-spread confirmation accumulator.
datetime XAU_SessDangerSince      = 0;

// Per-ticket close tracking: prevents repeated submissions and forces the
// previous result to be re-checked before a new request is sent.
ulong    XAU_SessTrackTicket[XAU_SESS_MAX_TRACKED];
datetime XAU_SessTrackLastTry[XAU_SESS_MAX_TRACKED];
int      XAU_SessTrackAttempts[XAU_SESS_MAX_TRACKED];

// Diagnostic throttling per message class.
datetime XAU_SessLogTime[XAU_SESS_LOG_COUNT];
string   XAU_SessLogText[XAU_SESS_LOG_COUNT];

// State-transition throttling per message class. The stored value is a key
// that identifies the state only, never a value that moves between ticks.
datetime XAU_SessLogStateTime[XAU_SESS_LOG_COUNT];
string   XAU_SessLogStateText[XAU_SESS_LOG_COUNT];

// Counters for the shutdown summary.
int      XAU_SessEntryBlocks    = 0;
int      XAU_SessCloseAttempts  = 0;
int      XAU_SessCloseConfirmed = 0;
int      XAU_SessCloseFailed    = 0;

//+------------------------------------------------------------------+
//| Day name                                                         |
//+------------------------------------------------------------------+
string XAU_SessDayName(const int dow)
{
   switch(dow)
   {
      case 0: return "Sunday";
      case 1: return "Monday";
      case 2: return "Tuesday";
      case 3: return "Wednesday";
      case 4: return "Thursday";
      case 5: return "Friday";
      case 6: return "Saturday";
   }

   return "Unknown";
}

//+------------------------------------------------------------------+
//| Throttled diagnostic output                                      |
//|                                                                  |
//| A message is printed when its text changes or when the interval    |
//| has elapsed, so an unchanged state never floods the journal.      |
//| intervalSeconds <= 0 marks an event message: it prints on a text    |
//| change and is otherwise limited to one print per standard interval.|
//+------------------------------------------------------------------+
void XAU_SessLog(const int id, const string message, const int intervalSeconds)
{
   if(id < 0 || id >= XAU_SESS_LOG_COUNT)
      return;

   datetime now = TimeTradeServer();

   bool textChanged = (XAU_SessLogText[id] != message);

   // Event messages (intervalSeconds <= 0) are throttled by text change and
   // by the standard interval, so a persisting identical condition cannot
   // print on every tick while a genuinely new event still prints at once.
   int effectiveInterval = (intervalSeconds > 0) ? intervalSeconds
                                                 : XAU_SESS_LOG_INTERVAL_SECONDS;

   bool intervalElapsed = (XAU_SessLogTime[id] == 0) ||
                          // time == 0 means this class never printed yet.
                          ((long)now - (long)XAU_SessLogTime[id] >= (long)effectiveInterval);

   if(!textChanged && !intervalElapsed)
      return;

   XAU_SessLogText[id] = message;
   XAU_SessLogTime[id] = now;

   Print("[SESSION GUARD] ", message);
}

//+------------------------------------------------------------------+
//| State-transition output, then runtime-state reset                |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| State-transition diagnostic output                               |
//|                                                                  |
//| stateKey must identify the state only: any diagnostic value that  |
//| moves between ticks belongs in detail. The line is printed when   |
//| the state key changes and afterwards at most once per interval,   |
//| so a genuine transition is never suppressed while a persisting    |
//| state cannot flood the journal. intervalSeconds <= 0 limits the   |
//| output to state changes only.                                    |
//+------------------------------------------------------------------+
void XAU_SessLogState(const int id, const string stateKey, const string detail,
                      const int intervalSeconds)
{
   if(id < 0 || id >= XAU_SESS_LOG_COUNT)
      return;

   datetime now = TimeTradeServer();

   bool stateChanged = (XAU_SessLogStateText[id] != stateKey);

   bool intervalElapsed = (intervalSeconds > 0) &&
                          (XAU_SessLogStateTime[id] == 0 ||
                           (long)now - (long)XAU_SessLogStateTime[id] >=
                              (long)intervalSeconds);

   if(!stateChanged && !intervalElapsed)
      return;

   XAU_SessLogStateText[id] = stateKey;
   XAU_SessLogStateTime[id] = now;

   Print("[SESSION GUARD] ", stateKey, detail);
}

void XAU_SessResetRuntimeState()
{
   for(int i = 0; i < XAU_SESS_LOG_COUNT; i++)
   {
      XAU_SessLogTime[i] = 0;
      XAU_SessLogText[i] = "";
      XAU_SessLogStateTime[i] = 0;
      XAU_SessLogStateText[i] = "";
   }

   for(int i = 0; i < XAU_SESS_MAX_TRACKED; i++)
   {
      XAU_SessTrackTicket[i]   = 0;
      XAU_SessTrackLastTry[i]  = 0;
      XAU_SessTrackAttempts[i] = 0;
   }

   XAU_SessReopenSince     = 0;
   XAU_SessReopenConfirmed = false;
   XAU_SessDangerSince     = 0;
   XAU_SessCacheValid      = false;
   XAU_SessCacheBuilt      = 0;
}

//+------------------------------------------------------------------+
//| Configuration validation                                         |
//+------------------------------------------------------------------+
bool XAU_SessionValidateConfiguration()
{
   if(!InpEnableSessionProtection)
   {
      Print("[SESSION GUARD] Session protection disabled",
            " (InpEnableSessionProtection=false). Only session-based entry",
            " blocking and the pre-close exit are off; daily loss limit,",
            " emergency lock, recovery, stop management and the news filter",
            " remain active.");
      return true;
   }

   bool valid = true;

   if(InpSessionEntryCutoffMinutes < 0 || InpSessionEntryCutoffMinutes > 240)
   {
      Print("[SESSION GUARD] Invalid InpSessionEntryCutoffMinutes=",
            InpSessionEntryCutoffMinutes, ". Allowed range 0..240.");
      valid = false;
   }

   if(InpSessionCloseBufferMinutes < 0 ||
      InpSessionCloseBufferMinutes >= InpSessionEntryCutoffMinutes)
   {
      Print("[SESSION GUARD] Invalid InpSessionCloseBufferMinutes=",
            InpSessionCloseBufferMinutes,
            ". It must be >= 0 and smaller than InpSessionEntryCutoffMinutes=",
            InpSessionEntryCutoffMinutes, ".");
      valid = false;
   }

   if(InpSessionWeekendCloseBufferMinutes < 0 ||
      InpSessionWeekendCloseBufferMinutes > 240)
   {
      Print("[SESSION GUARD] Invalid InpSessionWeekendCloseBufferMinutes=",
            InpSessionWeekendCloseBufferMinutes, ". Allowed range 0..240.");
      valid = false;
   }

   if(InpSessionReopenConfirmSeconds < 0 || InpSessionReopenConfirmSeconds > 3600)
   {
      Print("[SESSION GUARD] Invalid InpSessionReopenConfirmSeconds=",
            InpSessionReopenConfirmSeconds, ". Allowed range 0..3600.");
      valid = false;
   }

   if(InpSessionReopenMaxSpreadPoints < 1 || InpSessionReopenMaxSpreadPoints > 1000)
   {
      Print("[SESSION GUARD] Invalid InpSessionReopenMaxSpreadPoints=",
            InpSessionReopenMaxSpreadPoints,
            ". Allowed range 1..1000. This limit is independent of",
            " InpScalpMaxSpreadPoints; it only has to be stricter.");
      valid = false;
   }

   if(InpSessionTickMaxAgeSeconds < 1 || InpSessionTickMaxAgeSeconds > 3600)
   {
      Print("[SESSION GUARD] Invalid InpSessionTickMaxAgeSeconds=",
            InpSessionTickMaxAgeSeconds, ". Allowed range 1..3600.");
      valid = false;
   }

   if(InpSessionNoTickWarnSeconds < InpSessionTickMaxAgeSeconds)
   {
      Print("[SESSION GUARD] Invalid InpSessionNoTickWarnSeconds=",
            InpSessionNoTickWarnSeconds,
            ". It must not be smaller than InpSessionTickMaxAgeSeconds=",
            InpSessionTickMaxAgeSeconds, ".");
      valid = false;
   }

   if(InpSessionCacheSeconds < 5 || InpSessionCacheSeconds > 600)
   {
      Print("[SESSION GUARD] Invalid InpSessionCacheSeconds=",
            InpSessionCacheSeconds, ". Allowed range 5..600.");
      valid = false;
   }

   if(InpSessionCloseRetrySeconds < 5)
   {
      Print("[SESSION GUARD] Invalid InpSessionCloseRetrySeconds=",
            InpSessionCloseRetrySeconds, ". Minimum 5.");
      valid = false;
   }

   if(InpSessionCloseMaxAttempts < 1)
   {
      Print("[SESSION GUARD] Invalid InpSessionCloseMaxAttempts=",
            InpSessionCloseMaxAttempts, ". Minimum 1.");
      valid = false;
   }

   return valid;
}

//+------------------------------------------------------------------+
//| Build absolute windows for the projection horizon                |
//|                                                                  |
//| to >  from : same-day session                                    |
//| to <  from : session crosses midnight, ends on the next day      |
//| to == from : CLOSED zero-length entry, skipped (not a 24h day)   |
//+------------------------------------------------------------------+
bool XAU_SessBuildWindows(const string symbol, const datetime refTime,
                          XAU_SessionWindow &out[], int &countOut,
                          int &weekSessions)
{
   countOut     = 0;
   weekSessions = 0;

   ArrayResize(out, 0);

   MqlDateTime refStruct;

   if(!TimeToStruct(refTime, refStruct))
      return false;

   MqlDateTime dayStruct = refStruct;
   dayStruct.hour = 0;
   dayStruct.min  = 0;
   dayStruct.sec  = 0;

   datetime dayStart = StructToTime(dayStruct);

   for(int d = 0; d < XAU_SESS_HORIZON_DAYS; d++)
   {
      datetime base = (datetime)((long)dayStart + (long)d * 86400L);

      MqlDateTime dayInfo;

      if(!TimeToStruct(base, dayInfo))
         continue;

      int dow = (int)dayInfo.day_of_week;

      for(int idx = 0; idx < XAU_SESS_MAX_SESSIONS_PER_DAY; idx++)
      {
         datetime rawFrom = 0;
         datetime rawTo   = 0;

         if(!SymbolInfoSessionTrade(symbol, (ENUM_DAY_OF_WEEK)dow,
                                    (uint)idx, rawFrom, rawTo))
            break;

         long startSec = (long)rawFrom % 86400;
         long endSec   = (long)rawTo % 86400;

         // A zero-length pair means the weekday is closed.
         if(endSec == startSec)
            continue;

         long endOff = (endSec < startSec) ? (86400 + endSec) : endSec;

         // The first seven projected days cover every weekday exactly once,
         // so this counts the published sessions of one full week.
         if(d < 7)
            weekSessions++;

         int size = ArraySize(out);

         if(size >= XAU_SESS_MAX_WINDOWS)
            break;

         ArrayResize(out, size + 1);

         out[size].start           = (datetime)((long)base + startSec);
         out[size].end             = (datetime)((long)base + endOff);
         out[size].dow             = dow;
         out[size].crossesMidnight = (endSec < startSec);
      }
   }

   int total = ArraySize(out);

   // Ascending insertion sort by start time.
   for(int i = 1; i < total; i++)
   {
      XAU_SessionWindow key = out[i];
      int j = i - 1;

      while(j >= 0 && out[j].start > key.start)
      {
         out[j + 1] = out[j];
         j--;
      }

      out[j + 1] = key;
   }

   // Merge/trim overlaps so a midnight-crossing session is never counted twice.
   int writeIndex = 0;

   for(int i = 0; i < total; i++)
   {
      if(writeIndex > 0 && out[i].start < out[writeIndex - 1].end)
      {
         if(out[i].end <= out[writeIndex - 1].end)
            continue;

         out[i].start = out[writeIndex - 1].end;
      }

      out[writeIndex] = out[i];
      writeIndex++;
   }

   countOut = writeIndex;

   return true;
}

//+------------------------------------------------------------------+
//| Refresh the cached schedule (default lifetime 60 seconds)        |
//+------------------------------------------------------------------+
bool XAU_SessRefreshCache(const string symbol, const datetime nowServer)
{
   bool rebuild = false;

   if(!XAU_SessCacheValid)
      rebuild = true;
   else if((long)nowServer < (long)XAU_SessCacheBuilt)
      rebuild = true;                                     // clock ran backwards
   else if((long)nowServer - (long)XAU_SessCacheBuilt >= (long)InpSessionCacheSeconds)
      rebuild = true;

   if(!rebuild)
      return XAU_SessScheduleKnown;

   XAU_SessCacheBuilt = nowServer;
   XAU_SessCacheValid = true;

   int count        = 0;
   int weekSessions = 0;

   bool built = XAU_SessBuildWindows(symbol, nowServer, XAU_SessWindows,
                                     count, weekSessions);

   XAU_SessWindowCount   = count;
   XAU_SessWeekSessions  = weekSessions;
   XAU_SessScheduleKnown = (built && weekSessions > 0 && count > 0);

   datetime fingerprint = (count > 0) ? XAU_SessWindows[0].start : 0;

   if(fingerprint != XAU_SessLastFingerprint ||
      weekSessions != XAU_SessLastWeekSessions)
   {
      Print("[SESSION GUARD] Schedule resolved: publishedSessionsPerWeek=",
            weekSessions, " absoluteWindows=", count,
            " firstWindow=",
            (count > 0 ? TimeToString(XAU_SessWindows[0].start,
                                     TIME_DATE | TIME_MINUTES) : "none"));

      XAU_SessLastFingerprint  = fingerprint;
      XAU_SessLastWeekSessions = weekSessions;
   }

   if(!XAU_SessScheduleKnown)
      Print("[SESSION GUARD] SESSION_UNKNOWN. The terminal reports no usable",
            " trading session for ", symbol,
            ". New entries stay blocked; position management continues.");

   return XAU_SessScheduleKnown;
}

//+------------------------------------------------------------------+
//| Resolve the current instant against the cached windows           |
//+------------------------------------------------------------------+
XAU_SessionSnapshot XAU_SessMakeSnapshot(const string symbol,
                                         const datetime nowServer)
{
   XAU_SessionSnapshot snap;

   snap.scheduleKnown      = XAU_SessScheduleKnown;
   snap.insideSession      = false;
   snap.minutesToClose     = -1;
   snap.closeBufferMinutes = InpSessionCloseBufferMinutes;
   snap.entryCutoffMinutes = InpSessionEntryCutoffMinutes;
   snap.dow                = -1;
   snap.sessionStart       = 0;
   snap.sessionEnd         = 0;
   snap.nextOpen           = 0;
   snap.minutesToOpen      = -1;

   for(int i = 0; i < XAU_SessWindowCount; i++)
   {
      if(nowServer >= XAU_SessWindows[i].start &&
         nowServer <  XAU_SessWindows[i].end)
      {
         snap.insideSession  = true;
         snap.dow            = XAU_SessWindows[i].dow;
         snap.sessionStart   = XAU_SessWindows[i].start;
         snap.sessionEnd     = XAU_SessWindows[i].end;
         snap.minutesToClose = (int)(((long)snap.sessionEnd - (long)nowServer) / 60);

         // The Friday session is followed by the weekly closure.
         if(snap.dow == 5)
            snap.closeBufferMinutes = InpSessionWeekendCloseBufferMinutes;

         break;
      }
   }

   for(int i = 0; i < XAU_SessWindowCount; i++)
   {
      if(XAU_SessWindows[i].start > nowServer)
      {
         snap.nextOpen       = XAU_SessWindows[i].start;
         snap.minutesToOpen  = (int)(((long)snap.nextOpen - (long)nowServer) / 60);
         break;
      }
   }

   if(symbol == "")
      snap.scheduleKnown = false;

   return snap;
}

//+------------------------------------------------------------------+
//| Quote health                                                     |
//+------------------------------------------------------------------+
XAU_SessionQuote XAU_SessReadQuote(const string symbol,
                                   const datetime nowServer)
{
   XAU_SessionQuote quote;

   quote.ok           = false;
   quote.valid        = false;
   quote.fresh        = false;
   quote.bid          = 0.0;
   quote.ask          = 0.0;
   quote.spreadPoints = 0.0;
   quote.tickTime     = 0;
   quote.ageSeconds   = -1;

   MqlTick tick;

   if(!SymbolInfoTick(symbol, tick))
      return quote;

   quote.ok       = true;
   quote.bid      = tick.bid;
   quote.ask      = tick.ask;
   quote.tickTime = tick.time;

   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);

   quote.valid = (point > 0.0 && tick.bid > 0.0 && tick.ask >= tick.bid);

   if(quote.valid)
      quote.spreadPoints = (tick.ask - tick.bid) / point;

   long age = (long)nowServer - (long)tick.time;

   if(age < 0)
      age = 0;

   quote.ageSeconds = age;
   quote.fresh      = (quote.ok && quote.valid &&
                       age <= (long)InpSessionTickMaxAgeSeconds);

   return quote;
}

//+------------------------------------------------------------------+
//| Trading permission for outbound requests                         |
//+------------------------------------------------------------------+
bool XAU_SessTradingPermitted()
{
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
      return false;

   if(!MQLInfoInteger(MQL_TRADE_ALLOWED))
      return false;

   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))
      return false;

   return true;
}

//+------------------------------------------------------------------+
//| Per-ticket close tracking                                        |
//+------------------------------------------------------------------+
int XAU_SessTrackFind(const ulong ticket)
{
   for(int i = 0; i < XAU_SESS_MAX_TRACKED; i++)
   {
      if(XAU_SessTrackTicket[i] == ticket)
         return i;
   }

   return -1;
}

int XAU_SessTrackAdd(const ulong ticket, const datetime nowServer)
{
   for(int i = 0; i < XAU_SESS_MAX_TRACKED; i++)
   {
      if(XAU_SessTrackTicket[i] == 0)
      {
         XAU_SessTrackTicket[i]   = ticket;
         XAU_SessTrackLastTry[i]  = nowServer;
         XAU_SessTrackAttempts[i] = 0;
         return i;
      }
   }

   // Capacity is exhausted. Before refusing, release slots whose ticket is no
   // longer a live position: a ticket closed by another route (stop, target,
   // partial-close manager) must not hold a retry slot for the rest of the
   // session and slowly starve protective closure. A slot whose position is
   // still listed is never taken, so no live retry state is ever discarded.
   // Capacity itself is deliberately unchanged; only dead slots are reclaimed.
   int released = 0;

   for(int i = 0; i < XAU_SESS_MAX_TRACKED; i++)
   {
      if(XAU_SessTrackTicket[i] == 0)
         continue;

      if(!XAU_SessPositionGone(XAU_SessTrackTicket[i]))
         continue;

      XAU_SessTrackTicket[i]   = 0;
      XAU_SessTrackLastTry[i]  = 0;
      XAU_SessTrackAttempts[i] = 0;
      released++;
   }

   if(released > 0)
   {
      Print("[SESSION GUARD] Retry tracking released ", released,
            " slot(s) whose positions no longer exist.",
            " No live retry state was discarded.");

      for(int i = 0; i < XAU_SESS_MAX_TRACKED; i++)
      {
         if(XAU_SessTrackTicket[i] != 0)
            continue;

         XAU_SessTrackTicket[i]   = ticket;
         XAU_SessTrackLastTry[i]  = nowServer;
         XAU_SessTrackAttempts[i] = 0;
         return i;
      }
   }

   return -1;
}

void XAU_SessTrackClear(const ulong ticket)
{
   int slot = XAU_SessTrackFind(ticket);

   if(slot < 0)
      return;

   XAU_SessTrackTicket[slot]   = 0;
   XAU_SessTrackLastTry[slot]  = 0;
   XAU_SessTrackAttempts[slot] = 0;
}

//+------------------------------------------------------------------+
//| Confirmed-closure test: the ticket is no longer in the position  |
//| list. Used only after an accepted close request.                 |
//+------------------------------------------------------------------+
bool XAU_SessPositionGone(const ulong ticket)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong listed = PositionGetTicket(i);

      if(listed == 0)
         continue;

      if(listed == ticket)
         return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Does this EA hold a position on the configured symbol?           |
//+------------------------------------------------------------------+
bool XAU_SessionHasOwnedPosition(const string symbol)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0)
         continue;

      if(!PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpRiskMagicNumber)
         continue;

      return true;
   }

   return false;
}

//+------------------------------------------------------------------+
//| Controlled closure of EA-owned positions                         |
//|                                                                  |
//| Only positions whose symbol string equals the configured trading  |
//| symbol AND whose magic equals InpRiskMagicNumber are considered.  |
//| Manual positions, foreign EAs and other symbols are never        |
//| selected or modified.                                            |
//|                                                                  |
//| Return contract                                                  |
//|  true  : no owned position for this symbol remains in the        |
//|          terminal position list after the attempt. The outcome   |
//|          is re-read from the terminal, never inferred.           |
//|  false : an owned position still exists, a position-list entry   |
//|          could not be inspected, or nothing could be sent.       |
//| An accepted trade request alone is never reported as success.    |
//+------------------------------------------------------------------+
bool XAU_SessCloseOwned(const string symbol, const string reason,
                        const datetime nowServer,
                        const XAU_SessionQuote &quote,
                        const bool deadlineMode)
{
   if(!XAU_SessTradingPermitted())
   {
      XAU_SessLog(XAU_SESS_LOG_FAILED,
                  "SESSION_CLOSE_FAILED | Reason=" + reason +
                  " | Trading permission denied, request not sent.",
                  0);
      return false;
   }

   // Read-only countdown for the diagnostic line only: the same snapshot
   // helper used by the entry gates, so the reported value is the real
   // distance to the session deadline instead of a placeholder.
   XAU_SessionSnapshot closeSnap = XAU_SessMakeSnapshot(symbol, nowServer);

   int  ownedFound   = 0;
   bool listVerified = true;   // false when a position entry cannot be read

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0)
      {
         Print("[SESSION GUARD] Position ticket selection failed at index ",
               i, ". Error=", GetLastError(),
               ". Closure cannot be confirmed for this entry.");
         listVerified = false;
         continue;
      }

      if(!PositionSelectByTicket(ticket))
      {
         Print("[SESSION GUARD] PositionSelectByTicket failed. Ticket=",
               (long)ticket, " Error=", GetLastError(),
               ". Closure cannot be confirmed for this entry.");
         listVerified = false;
         continue;
      }

      string posSymbol = PositionGetString(POSITION_SYMBOL);
      ulong  posMagic  = (ulong)PositionGetInteger(POSITION_MAGIC);

      // Ownership test: exact symbol string plus the configured magic.
      if(posSymbol != symbol || posMagic != InpRiskMagicNumber)
         continue;

      ownedFound++;
      // The outcome is verified from the terminal position list at the end.

      int slot = XAU_SessTrackFind(ticket);

      if(slot < 0)
         slot = XAU_SessTrackAdd(ticket, nowServer);

      if(slot < 0)
      {
         XAU_SessLog(XAU_SESS_LOG_FAILED,
                     "SESSION_CLOSE_FAILED | Reason=" + reason +
                     " | Ticket=" + (string)(long)ticket +
                     " | Retry tracking capacity exhausted; no request sent.",
                     0);
         continue;
      }

      // Re-check the previous result before a new request is sent.
      if(XAU_SessTrackAttempts[slot] > 0)
      {
         long sinceLast = (long)nowServer - (long)XAU_SessTrackLastTry[slot];

         if(sinceLast < (long)InpSessionCloseRetrySeconds)
            continue;

         if(!deadlineMode &&
            XAU_SessTrackAttempts[slot] >= InpSessionCloseMaxAttempts)
         {
            XAU_SessLog(XAU_SESS_LOG_FAILED,
                        "SESSION_CLOSE_FAILED | Reason=" + reason +
                        " | Ticket=" + (string)(long)ticket +
                        " | Soft attempt limit reached (" +
                        (string)InpSessionCloseMaxAttempts +
                        "); waiting for the deadline phase.",
                        XAU_SESS_LOG_INTERVAL_SECONDS);
            continue;
         }
      }

      long tradeMode = SymbolInfoInteger(symbol, SYMBOL_TRADE_MODE);

      if(tradeMode == SYMBOL_TRADE_MODE_DISABLED)
      {
         XAU_SessLog(XAU_SESS_LOG_FAILED,
                     "SESSION_CLOSE_FAILED | Reason=" + reason +
                     " | Ticket=" + (string)(long)ticket +
                     " | SYMBOL_TRADE_MODE=DISABLED, closing is not permitted.",
                     0);
         continue;
      }

      // Pricing executability. Outside the deadline phase a stale or
      // invalid quote blocks the request: a stale quote is not evidence
      // that a position can be closed safely.
      if(!quote.ok || !quote.valid || (!quote.fresh && !deadlineMode))
      {
         XAU_SessLog(XAU_SESS_LOG_STALE,
                     "SESSION_STALE_TICK | Reason=" + reason +
                     " | Ticket=" + (string)(long)ticket +
                     " | Closing deferred: pricing not executable" +
                     " (tickOk=" + (quote.ok ? "true" : "false") +
                     " valid=" + (quote.valid ? "true" : "false") +
                     ").",
                     XAU_SESS_LOG_INTERVAL_SECONDS);
         continue;
      }

      double volume = PositionGetDouble(POSITION_VOLUME);

      XAU_SessLog(XAU_SESS_LOG_STARTED,
                  "SESSION_CLOSE_STARTED | Reason=" + reason +
                  " | Ticket=" + (string)(long)ticket +
                  " | Volume=" + DoubleToString(volume, 2) +
                  " | Attempt=" + (string)(XAU_SessTrackAttempts[slot] + 1) +
                  " | MinutesToClose=" + (string)closeSnap.minutesToClose +
                  " | SpreadPoints=" + DoubleToString(quote.spreadPoints, 1) +
                  " | DeadlineMode=" + (deadlineMode ? "true" : "false"),
                  0);

      XAU_SessTrackAttempts[slot]++;
      XAU_SessTrackLastTry[slot] = nowServer;
      XAU_SessCloseAttempts++;

      bool sent = XAU_SessTrade.PositionClose(ticket);

      uint retcode = XAU_SessTrade.ResultRetcode();

      bool accepted = sent &&
                      (retcode == TRADE_RETCODE_DONE ||
                       retcode == TRADE_RETCODE_PLACED ||
                       retcode == TRADE_RETCODE_DONE_PARTIAL);

      if(!accepted)
      {
         XAU_SessCloseFailed++;

         Print("[SESSION GUARD] SESSION_CLOSE_FAILED | Reason=", reason,
               " | Ticket=", (long)ticket,
               " | Retcode=", retcode,
               " (", XAU_SessTrade.ResultRetcodeDescription(), ")",
               " | Comment=", XAU_SessTrade.ResultComment());

         continue;
      }

      // Terminal-confirmed result: the ticket must disappear from the
      // position list. An accepted request alone is not recorded as success.
      if(XAU_SessPositionGone(ticket))
      {
         XAU_SessCloseConfirmed++;
         XAU_SessTrackClear(ticket);

         XAU_SessLog(XAU_SESS_LOG_CONFIRMED,
                     "SESSION_CLOSE_CONFIRMED | Reason=" + reason +
                     " | Ticket=" + (string)(long)ticket +
                     " | Volume=" + DoubleToString(volume, 2) +
                     " | Retcode=" + (string)retcode,
                     0);
      }
      else
      {
         XAU_SessCloseFailed++;

         Print("[SESSION GUARD] SESSION_CLOSE_FAILED | Reason=", reason,
               " | Ticket=", (long)ticket,
               " | Retcode=", retcode,
               " | Accepted but the position is still listed.",
               " State uncertain, the result will be re-checked before",
               " another request.");
      }
   }

   if(ownedFound == 0)
      return true;

   // Verify the outcome instead of inferring it. A closed position must no
   // longer be listed by the terminal, so the success signal is the same
   // ownership predicate the protective path uses: a confirmed closure
   // reports success, a surviving or unreadable book reports failure.
   if(!listVerified)
      return false;

   return !XAU_SessionHasOwnedPosition(symbol);
}

//+------------------------------------------------------------------+
//| One-time published schedule dump                                 |
//|                                                                  |
//| This is the operator record of the broker's real schedule and is  |
//| the reason no clock time is hardcoded anywhere in this module.    |
//+------------------------------------------------------------------+
void XAU_SessPrintWeekTable(const string symbol)
{
   Print("[SESSION GUARD] ===== PUBLISHED SESSION SCHEDULE (",
         symbol, ", server time) =====");

   int total = 0;

   for(int dow = 0; dow <= 6; dow++)
   {
      int dayCount = 0;

      for(int idx = 0; idx < XAU_SESS_MAX_SESSIONS_PER_DAY; idx++)
      {
         datetime rawFrom = 0;
         datetime rawTo   = 0;

         if(!SymbolInfoSessionTrade(symbol, (ENUM_DAY_OF_WEEK)dow,
                                    (uint)idx, rawFrom, rawTo))
            break;

         long startSec = (long)rawFrom % 86400;
         long endSec   = (long)rawTo % 86400;

         string note = "same day";

         if(endSec == startSec)
            note = "zero length: CLOSED";
         else if(endSec < startSec)
            note = "crosses midnight";

         Print("[SESSION GUARD] ", XAU_SessDayName(dow),
               "(dow=", dow, ") index=", idx,
               " from=", StringFormat("%02d:%02d", (int)(startSec / 3600),
                                      (int)((startSec % 3600) / 60)),
               " to=", StringFormat("%02d:%02d", (int)(endSec / 3600),
                                    (int)((endSec % 3600) / 60)),
               " | ", note);

         if(endSec != startSec)
            total++;

         dayCount++;
      }

      if(dayCount == 0)
         Print("[SESSION GUARD] ", XAU_SessDayName(dow),
               "(dow=", dow, ") index=- no published session");
   }

   Print("[SESSION GUARD] Published sessions per week = ", total,
         ". Quote sessions are resolved separately and are not used to",
         " authorise entries.");
}

//+------------------------------------------------------------------+
//| Initialise                                                       |
//+------------------------------------------------------------------+
bool XAU_SessionGuardInitialize(const string symbol)
{
   XAU_SessSymbol      = symbol;
   XAU_SessEnabled     = InpEnableSessionProtection;
   XAU_SessInitialised = true;

   XAU_SessResetRuntimeState();

   if(!XAU_SessEnabled)
   {
      Print("[SESSION GUARD] Session protection inactive.",
            " Daily loss limit, emergency lock, recovery, stop management",
            " and the news filter are unaffected.");
      return true;
   }

   XAU_SessTrade.SetExpertMagicNumber(InpRiskMagicNumber);
   XAU_SessTrade.SetDeviationInPoints(InpRiskDeviationPoints);
   XAU_SessTrade.SetAsyncMode(false);
   XAU_SessTrade.SetTypeFillingBySymbol(symbol);

   datetime nowServer = TimeTradeServer();

   bool known = XAU_SessRefreshCache(symbol, nowServer);

   XAU_SessPrintWeekTable(symbol);

   XAU_SessionSnapshot snap = XAU_SessMakeSnapshot(symbol, nowServer);

   if(!known)
   {
      Print("[SESSION GUARD] SESSION_UNKNOWN at startup: new entries are",
            " blocked until a usable schedule is published.");
      return true;
   }

   Print("[SESSION GUARD] Startup state: insideSession=",
         (snap.insideSession ? "true" : "false"),
         " minutesToClose=", snap.minutesToClose,
         " closeBufferMinutes=", snap.closeBufferMinutes,
         " entryCutoffMinutes=", snap.entryCutoffMinutes,
         " nextOpen=",
         (snap.nextOpen > 0 ? TimeToString(snap.nextOpen,
                                           TIME_DATE | TIME_MINUTES) : "none"));

   return true;
}

//+------------------------------------------------------------------+
//| Shutdown summary                                                 |
//+------------------------------------------------------------------+
void XAU_SessionGuardShutdown()
{
   if(!XAU_SessInitialised)
      return;

   Print("[SESSION GUARD] Shutdown summary: entryBlocks=",
         XAU_SessEntryBlocks,
         " closeAttempts=", XAU_SessCloseAttempts,
         " closeConfirmed=", XAU_SessCloseConfirmed,
         " closeFailed=", XAU_SessCloseFailed);
}

//+------------------------------------------------------------------+
//| Entry permission                                                 |
//|                                                                  |
//| Returns true when a NEW entry must be blocked. It only ever       |
//| removes permission: it is ANDed after the existing risk, TP and   |
//| news gates and never overrides them.                              |
//+------------------------------------------------------------------+
bool XAU_SessionEntriesBlocked(const string symbol)
{
   if(!XAU_SessEnabled)
      return false;

   datetime nowServer = TimeTradeServer();

   if(!XAU_SessRefreshCache(symbol, nowServer))
   {
      XAU_SessEntryBlocks++;

      XAU_SessLog(XAU_SESS_LOG_UNKNOWN,
                  "SESSION_UNKNOWN | No usable published schedule for " +
                  symbol + ". New entries blocked (fail-closed).",
                  XAU_SESS_LOG_INTERVAL_SECONDS);

      XAU_SessReopenSince     = 0;
      XAU_SessReopenConfirmed = false;

      return true;
   }

   XAU_SessionSnapshot snap  = XAU_SessMakeSnapshot(symbol, nowServer);
   XAU_SessionQuote    quote = XAU_SessReadQuote(symbol, nowServer);

   if(!snap.insideSession)
   {
      XAU_SessEntryBlocks++;

      XAU_SessLog(XAU_SESS_LOG_CLOSED,
                  "SESSION_CLOSED | Outside every published trading session." +
                  " Next open=" +
                  (snap.nextOpen > 0
                      ? TimeToString(snap.nextOpen, TIME_DATE | TIME_MINUTES) +
                        ""
                      : "none projected") +
                  ". New entries blocked.",
                  XAU_SESS_LOG_INTERVAL_SECONDS);

      XAU_SessReopenSince     = 0;
      XAU_SessReopenConfirmed = false;

      return true;
   }

   if(snap.minutesToClose >= 0 &&
      snap.minutesToClose <= snap.entryCutoffMinutes)
   {
      XAU_SessEntryBlocks++;

      XAU_SessLog(XAU_SESS_LOG_CUTOFF,
                  "SESSION_ENTRY_CUTOFF | Session ends " +
                  TimeToString(snap.sessionEnd, TIME_DATE | TIME_MINUTES) +
                  ", minutesToClose=" + (string)snap.minutesToClose +
                  ", cutoff=" + (string)snap.entryCutoffMinutes +
                  ". New entries blocked.",
                  XAU_SESS_LOG_INTERVAL_SECONDS);

      XAU_SessReopenSince     = 0;
      XAU_SessReopenConfirmed = false;

      return true;
   }

   if(!quote.ok || !quote.valid)
   {
      XAU_SessEntryBlocks++;

      XAU_SessLog(XAU_SESS_LOG_STALE,
                  "SESSION_STALE_TICK | Quote unusable" +
                  string(quote.ok ? " (invalid bid/ask)" : " (no tick)") +
                  ". New entries blocked.",
                  XAU_SESS_LOG_INTERVAL_SECONDS);

      XAU_SessReopenSince     = 0;
      XAU_SessReopenConfirmed = false;

      return true;
   }

   if(!quote.fresh)
   {
      XAU_SessEntryBlocks++;

      XAU_SessLog(XAU_SESS_LOG_STALE,
                  "SESSION_STALE_TICK | Tick age exceeds the configured limit of" +
                  " " +
                  (string)InpSessionTickMaxAgeSeconds +
                  "s. New entries blocked.",
                  XAU_SESS_LOG_INTERVAL_SECONDS);

      XAU_SessReopenSince     = 0;
      XAU_SessReopenConfirmed = false;

      return true;
   }

   if(quote.spreadPoints > (double)InpSessionReopenMaxSpreadPoints)
   {
      XAU_SessEntryBlocks++;

      XAU_SessLog(XAU_SESS_LOG_SPREAD,
                  "SESSION_SPREAD_BLOCK | Spread exceeds the reopening limit of" +
                  " " +
                  (string)InpSessionReopenMaxSpreadPoints +
                  " points" +
                  ". New entries blocked.",
                  XAU_SESS_LOG_INTERVAL_SECONDS);

      XAU_SessReopenSince     = 0;
      XAU_SessReopenConfirmed = false;

      return true;
   }

   // Reopening confirmation: every gate above has passed, so accumulate
   // clean time. Any interruption resets the accumulator above.
   if(!XAU_SessReopenConfirmed)
   {
      if(XAU_SessReopenSince == 0)
      {
         XAU_SessReopenSince = nowServer;

         XAU_SessLog(XAU_SESS_LOG_REOPEN_WAIT,
                     "SESSION_REOPEN_WAIT | Clean quotes detected, requiring " +
                     (string)InpSessionReopenConfirmSeconds +
                     "s of confirmation. New entries blocked meanwhile.",
                     XAU_SESS_LOG_INTERVAL_SECONDS);
      }

      if((long)nowServer - (long)XAU_SessReopenSince <
         (long)InpSessionReopenConfirmSeconds)
      {
         XAU_SessEntryBlocks++;
         return true;
      }

      XAU_SessReopenConfirmed = true;

      XAU_SessLog(XAU_SESS_LOG_REOPEN_OK,
                  "SESSION_REOPEN_CONFIRMED | Confirmation complete after " +
                  (string)InpSessionReopenConfirmSeconds +
                  "s of clean quotes. Entries may resume if other gates pass.",
                  0);
   }

   // The state key holds no value that moves between ticks, so a changing
   // spread or countdown can no longer defeat the throttle.
   XAU_SessLogState(XAU_SESS_LOG_OPEN,
                    "SESSION_OPEN | Session gates satisfied, entries permitted.",
                    " minutesToClose=" +
               (string)snap.minutesToClose +
               " cutoff=" + (string)snap.entryCutoffMinutes +
               " spreadPoints=" + DoubleToString(quote.spreadPoints, 1) +
               " sessionEnd=" +
               TimeToString(snap.sessionEnd, TIME_DATE | TIME_MINUTES) + ".",
               XAU_SESS_LOG_INTERVAL_SECONDS);

   return false;
}

//+------------------------------------------------------------------+
//| Per-tick driver: quote health, warnings and controlled closure   |
//|                                                                  |
//| Called before the entry gates so that position protection keeps   |
//| working when new entries are blocked.                            |
//+------------------------------------------------------------------+
void XAU_SessionGuardOnTick(const string symbol)
{
   if(!XAU_SessEnabled)
      return;

   datetime nowServer = TimeTradeServer();

   bool known = XAU_SessRefreshCache(symbol, nowServer);

   XAU_SessionSnapshot snap  = XAU_SessMakeSnapshot(symbol, nowServer);
   XAU_SessionQuote    quote = XAU_SessReadQuote(symbol, nowServer);

   bool hasOwned = XAU_SessionHasOwnedPosition(symbol);

   // Independent quote-health diagnostic. The published schedule is not
   // proof that a symbol is quoting.
   if(known && snap.insideSession && !quote.fresh)
   {
      XAU_SessLog(XAU_SESS_LOG_STALE,
                  "SESSION_STALE_TICK | Session is published open but pricing is not executable" +
                  string(quote.ok ? " (stale quote)" : " (no tick)") +
                  ".",
                  XAU_SESS_LOG_INTERVAL_SECONDS);
   }

   if(!known)
   {
      // Fail-closed on entries, no closure attempt: without a schedule the
      // pre-close window cannot be computed, and a stale quote is not
      // evidence that a position can be closed safely.
      if(hasOwned)
      {
         XAU_SessLog(XAU_SESS_LOG_UNKNOWN,
                     "SESSION_UNKNOWN | Owned position present but the" +
                     " schedule is unavailable. Position management and" +
                     " stop protection continue; no session exit scheduled.",
                     XAU_SESS_LOG_INTERVAL_SECONDS);
      }

      return;
   }

   // ------------------------------------------------------------------
   // Scheduled pre-close handling
   // ------------------------------------------------------------------
   if(snap.insideSession && snap.minutesToClose >= 0)
   {
      int warningAt = snap.closeBufferMinutes + 15;

      if(snap.minutesToClose <= warningAt &&
         snap.minutesToClose >  snap.closeBufferMinutes)
      {
         XAU_SessLogState(XAU_SESS_LOG_WARNING,
                     "SESSION_CLOSE_WARNING | Scheduled close window approaching.",
                     " minutesToClose=" + (string)snap.minutesToClose + " min at " +
                     TimeToString(snap.sessionEnd, TIME_DATE | TIME_MINUTES) +
                     ", closeBuffer=" + (string)snap.closeBufferMinutes +
                     " min" +
                     (snap.dow == 5 ? " (weekly closure)" : "") + ".",
                     XAU_SESS_LOG_INTERVAL_SECONDS);
      }

      if(snap.minutesToClose <= snap.closeBufferMinutes)
      {
         if(!hasOwned)
         {
            XAU_SessLogState(XAU_SESS_LOG_WARNING,
                        "SESSION_CLOSE_WARNING | Inside the close buffer with" +
                        " no owned position. Entries remain blocked.",
                        "",
                        XAU_SESS_LOG_INTERVAL_SECONDS);
            return;
         }

         XAU_SessCloseOwned(symbol, "SESSION_CLOSE", nowServer, quote, true);

         return;
      }
   }

   // ------------------------------------------------------------------
   // Unexpected closure: the schedule says closed but we still hold.
   // ------------------------------------------------------------------
   if(!snap.insideSession && hasOwned)
   {
      if(quote.ok && quote.valid && quote.fresh)
      {
         XAU_SessCloseOwned(symbol, "UNEXPECTED_CLOSURE", nowServer, quote, false);
      }
      else
      {
         XAU_SessLog(XAU_SESS_LOG_STALE,
                     "SESSION_STALE_TICK | Outside a published session with an" +
                     " owned position, but pricing is not executable" +
                     " (no usable quote)" +
                     "). Protective close deferred; no closure is assumed.",
                     XAU_SESS_LOG_INTERVAL_SECONDS);
      }

      return;
   }

   // ------------------------------------------------------------------
   // Dangerous spread while holding a position, sustained for a while.
   // ------------------------------------------------------------------
   if(hasOwned && quote.fresh)
   {
      double dangerLimit =
         (double)InpSessionReopenMaxSpreadPoints * XAU_SESS_DANGEROUS_SPREAD_MULTIPLE;

      if(quote.spreadPoints >= dangerLimit)
      {
         if(XAU_SessDangerSince == 0)
         {
            XAU_SessDangerSince = nowServer;

            XAU_SessLog(XAU_SESS_LOG_SPREAD,
                        "SESSION_SPREAD_DISLOCATION | Dangerous spread detected, protective close pending." +
                        " " +
                        "Confirming for " +
                        (string)XAU_SESS_DANGER_CONFIRM_SECONDS +
                        "s (limit " + DoubleToString(dangerLimit, 1) + " points).",
                        XAU_SESS_LOG_INTERVAL_SECONDS);
         }
         else if((long)nowServer - (long)XAU_SessDangerSince >=
                 (long)XAU_SESS_DANGER_CONFIRM_SECONDS)
         {
            XAU_SessCloseOwned(symbol, "SPREAD_DISLOCATION", nowServer, quote, false);
         }
      }
      else
      {
         XAU_SessDangerSince = 0;
      }
   }
   else
   {
      XAU_SessDangerSince = 0;
   }
}

#endif // XAUUSD_SESSION_GUARD_MQH
//+------------------------------------------------------------------+
