
#ifndef XAUUSD_LOGGER_MQH
#define XAUUSD_LOGGER_MQH

void XAU_LogInfo(const string message)
{
   Print("[XAUUSD EA] [INFO] ", message);
}

void XAU_LogWarning(const string message)
{
   Print("[XAUUSD EA] [WARNING] ", message);
}

void XAU_LogError(const string message)
{
   Print("[XAUUSD EA] [ERROR] ", message);
}

#endif
