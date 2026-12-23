
#ifndef XAU_CALENDAR_PROVIDER_PHASE1_MQH
#define XAU_CALENDAR_PROVIDER_PHASE1_MQH

//+------------------------------------------------------------------+
//| News event structure                                             |
//+------------------------------------------------------------------+
struct XAU_NEWS_EVENT
{
   ulong  eventId;
   string eventName;
   string currency;
   datetime eventTime;

   ENUM_CALENDAR_EVENT_IMPORTANCE importance;

   long actualValue;
   long forecastValue;
   long previousValue;
};

//+------------------------------------------------------------------+
//| Get high-impact USD news events                                  |
//| Returns: -1 = error, 0 = no matching events, >0 = events found   |
//+------------------------------------------------------------------+
int XAU_CalendarGetHighImpactEvents(
   const datetime fromTime,
   const datetime toTime,
   XAU_NEWS_EVENT &events[])
{
   ArrayResize(events, 0);

   // Validate requested time range.
   if(fromTime <= 0 || toTime <= fromTime)
   {
      Print("[CALENDAR ERROR] Invalid time range.");
      return -1;
   }

   // Validate broker server time.
   datetime serverTime = TimeTradeServer();

   if(serverTime <= 0)
   {
      Print("[CALENDAR ERROR] Unable to get trade server time.");
      return -1;
   }

   // Get current broker server day (used only for log de-duplication).
   datetime dayStart = StringToTime(
      TimeToString(serverTime, TIME_DATE)
   );

   // The retrieval window follows the CALLER's window, padded by one day on
   // each side. The previous fixed [dayStart, dayStart + 86400) window made
   // every event that straddled server midnight invisible to the news
   // protection filter. The caller's window is applied as the precise
   // post-filter below.
   datetime queryFrom = fromTime - 86400;
   datetime queryTo   = toTime + 86400;

   MqlCalendarValue values[];

   ResetLastError();

   // Retrieve USD calendar events for the padded window.
   int total = CalendarValueHistory(
      values,
      queryFrom,
      queryTo,
      NULL,
      "USD"
   );

   // Calendar retrieval failure.
   if(total < 0)
   {
      int errorCode = GetLastError();

      Print("[CALENDAR ERROR] Retrieval failed. Error=",
            errorCode);

      return -1;
   }

   int added = 0;

   // Event details are printed only once per server day.
   static datetime lastDebugDay = 0;

   bool printDebug = (lastDebugDay != dayStart);

   if(printDebug)
      Print("[CALENDAR DEBUG] Raw USD events returned: ", total);

   // Process retrieved calendar events.
   for(int i = 0; i < total; i++)
   {
      MqlCalendarEvent calendarEvent;

      ResetLastError();

      if(!CalendarEventById(
            values[i].event_id,
            calendarEvent))
      {
         // Importance cannot be determined, and it must not be assumed to be
         // low impact: the filtered high-impact list would be incomplete.
         Print("[CALENDAR ERROR] Unable to retrieve event details. ID: ",
               values[i].event_id,
               " | Error: ", GetLastError(),
               " | Importance unknown: failing closed.");

         // Importance is unknown here, so a high-impact event may be missing
         // from the filtered list. The list cannot be trusted: clear it and
         // fail closed. The news engine blocks entries on -1.
         ArrayResize(events, 0);

         return -1;
      }

      // Diagnostic information for all retrieved USD events.
      if(printDebug)
      {
         Print("[CALENDAR DEBUG] Event: ",
               calendarEvent.name,
               " | Importance: ",
               (int)calendarEvent.importance,
               " | Time: ",
               TimeToString(values[i].time));
      }

      // Only high-impact USD events.
      if(calendarEvent.importance != CALENDAR_IMPORTANCE_HIGH)
         continue;

      // Keep only events inside the requested protection window.
      if(values[i].time < fromTime ||
         values[i].time > toTime)
         continue;

      XAU_NEWS_EVENT news;

      news.eventId       = values[i].event_id;
      news.eventName     = calendarEvent.name;
      news.currency      = "USD";
      news.eventTime     = values[i].time;
      news.importance    = calendarEvent.importance;

      news.actualValue   = values[i].actual_value;
      news.forecastValue = values[i].forecast_value;
      news.previousValue = values[i].prev_value;

      // Add event to output array.
      if(ArrayResize(events, added + 1) < 0)
      {
         Print("[CALENDAR ERROR] Unable to resize event array.");
         ArrayResize(events, 0);
         return -1;
      }

      events[added] = news;

      added++;
   }

   if(printDebug)
      lastDebugDay = dayStart;

   // One summary line per state change, not one per refresh.
   static int lastReportedAdded = -1;

   if(printDebug || added != lastReportedAdded)
   {
      lastReportedAdded = added;

      Print("[CALENDAR] High-impact USD events: ", added,
            " | Server time: ", TimeToString(serverTime),
            " | Window: ", TimeToString(fromTime),
            " .. ", TimeToString(toTime));
   }

   return added;
}

//+------------------------------------------------------------------+
//| Initialize calendar provider                                     |
//+------------------------------------------------------------------+
bool XAU_CalendarInitialize()
{
   Print("[CALENDAR] Calendar provider initialized.");

   return true;
}

//+------------------------------------------------------------------+
//| Shutdown calendar provider                                       |
//+------------------------------------------------------------------+
void XAU_CalendarShutdown()
{
   Print("[CALENDAR] Calendar provider stopped.");
}

#endif
