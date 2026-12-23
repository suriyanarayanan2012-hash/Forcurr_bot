
#ifndef XAUUSD_RECOVERY_MANAGER_MQH
#define XAUUSD_RECOVERY_MANAGER_MQH

// Persistent emergency lock shared by this EA's instances
// on the same MT5 account and Magic Number.

#include <EAConfig.mqh>

string XAU_RecoveryPrefix()
{
   return "XAU_REC_" +
          IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)) +
          "_" +
          IntegerToString((long)InpRiskMagicNumber);
}

string XAU_RecoveryEmergencyKey()
{
   return XAU_RecoveryPrefix() + "_EMERGENCY";
}

string XAU_RecoveryLockDayKey()
{
   return XAU_RecoveryPrefix() + "_LOCK_DAY";
}

string XAU_RecoveryCleanupKey()
{
   return XAU_RecoveryPrefix() + "_CLEANUP_DONE";
}

// Marker that identifies a lock created by the demo test switches. A lock
// is only ever cleared by a test when this marker is present, so a genuine
// daily-loss emergency lock can never be removed by enabling a demo switch.
string XAU_RecoveryTestLockKey()
{
   return XAU_RecoveryPrefix() + "_TEST_LOCK";
}


bool XAU_RecoveryInitialize()
{
   if(AccountInfoInteger(ACCOUNT_LOGIN) <= 0)
   {
      Print("[RECOVERY] Invalid account login.");
      return false;
   }

   Print("[RECOVERY] Recovery module initialized.");
   Print("[RECOVERY] Prefix: ", XAU_RecoveryPrefix());

   string key = XAU_RecoveryEmergencyKey();

   if(GlobalVariableCheck(key))
   {
      double lockValue = GlobalVariableGet(key);

      if(lockValue > 0.5)
      {
         Print("[RECOVERY] ACTIVE emergency lock detected. Value=",
               lockValue,
               " Lock day=",
               XAU_RecoveryGetLockDay());
      }
      else
      {
         Print("[RECOVERY] No active emergency lock. Value=",
               lockValue);
      }
   }
   else
   {
      Print("[RECOVERY] No previous emergency lock found.");
   }

   return true;
}


bool XAU_RecoveryIsLocked()
{
   string key = XAU_RecoveryEmergencyKey();

   if(!GlobalVariableCheck(key))
      return false;

   return GlobalVariableGet(key) > 0.5;
}

void XAU_RecoverySetLock(const int dayKey)
{
   GlobalVariableSet(XAU_RecoveryEmergencyKey(), 1.0);
   GlobalVariableSet(XAU_RecoveryLockDayKey(), (double)dayKey);
   GlobalVariableSet(XAU_RecoveryCleanupKey(), 0.0);

   GlobalVariablesFlush();

   Print("[RECOVERY] Emergency lock persisted. Day=", dayKey);
}

void XAU_RecoverySetCleanupComplete()
{
   GlobalVariableSet(XAU_RecoveryCleanupKey(), 1.0);
   GlobalVariablesFlush();

   Print("[RECOVERY] Liquidation completion persisted.");
}

bool XAU_RecoveryCleanupIsComplete()
{
   string key = XAU_RecoveryCleanupKey();

   if(!GlobalVariableCheck(key))
      return false;

   return GlobalVariableGet(key) > 0.5;
}

int XAU_RecoveryGetLockDay()
{
   string key = XAU_RecoveryLockDayKey();

   if(!GlobalVariableCheck(key))
      return 0;

   return (int)GlobalVariableGet(key);
}

// Persist the marker that proves the active lock originated from a test.
// Called before the lock itself is written so that a lock can never exist
// without its origin being recorded.
void XAU_RecoverySetTestLock()
{
   GlobalVariableSet(XAU_RecoveryTestLockKey(), 1.0);
   GlobalVariablesFlush();
}

bool XAU_RecoveryIsTestLock()
{
   string key = XAU_RecoveryTestLockKey();

   if(!GlobalVariableCheck(key))
      return false;

   return GlobalVariableGet(key) > 0.5;
}

void XAU_RecoveryClearLock()
{
   GlobalVariableSet(XAU_RecoveryEmergencyKey(), 0.0);

   // A cleared lock must not leave its test marker behind: the marker
   // describes the lock, so both are removed together.
   GlobalVariableSet(XAU_RecoveryTestLockKey(), 0.0);
   GlobalVariableSet(XAU_RecoveryCleanupKey(), 0.0);
   GlobalVariablesFlush();

   // The lock day must not survive the lock itself: a stale day key would
   // be read back by the next reconciliation cycle.
   GlobalVariableSet(XAU_RecoveryLockDayKey(), 0.0);
   GlobalVariablesFlush();

   Print("[RECOVERY] Previous-day emergency lock cleared.");
}

void XAU_RecoveryShutdown()
{
   // Never clear an emergency lock during shutdown.
   GlobalVariablesFlush();

   Print("[RECOVERY] Recovery module shutdown.");
}

#endif
