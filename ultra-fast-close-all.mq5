//+------------------------------------------------------------------+
//| Ultra Fast Close All - one-shot asynchronous position closer     |
//| Captures position identifiers at click time; never targets new   |
//| positions. Pending orders are left untouched.                    |
//+------------------------------------------------------------------+
#property strict
#property version "1.00"

input uint InpDeviationPoints = 30;
input int  InpMaxAttempts = 3;
input int  InpRetryDelayMs = 500;
input int  InpTimeoutSeconds = 30;

#define BUTTON_NAME "UFCA_CLOSE_ALL"
struct Target
{
   ulong identifier;
   ulong ticket;
   string symbol;
   int attempts;
   ulong sent_ms;
   bool awaiting;
   bool done;
   bool failed;
};
Target targets[];
bool active=false;
ulong started_ms=0;

int OnInit()
{
   if(InpMaxAttempts<1 || InpRetryDelayMs<100 || InpTimeoutSeconds<1)
      return INIT_PARAMETERS_INCORRECT;
   if(!ObjectCreate(0,BUTTON_NAME,OBJ_BUTTON,0,0,0)) return INIT_FAILED;
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_CORNER,CORNER_LEFT_UPPER);
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_XDISTANCE,15);
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_YDISTANCE,25);
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_XSIZE,160);
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_YSIZE,42);
   ObjectSetString(0,BUTTON_NAME,OBJPROP_TEXT,"CLOSE ALL");
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_BGCOLOR,clrFireBrick);
   ObjectSetInteger(0,BUTTON_NAME,OBJPROP_COLOR,clrWhite);
   EventSetMillisecondTimer(100);
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectDelete(0,BUTTON_NAME);
}

// Find an open position using its immutable POSITION_IDENTIFIER.
// This avoids closing a different position if a ticket is replaced.
bool Locate(const ulong identifier,ulong &ticket,string &symbol,double &volume,ENUM_POSITION_TYPE &type)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong t=PositionGetTicket(i);
      if(t==0) continue;
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)!=identifier) continue;
      ticket=t;
      symbol=PositionGetString(POSITION_SYMBOL);
      volume=PositionGetDouble(POSITION_VOLUME);
      type=(ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      return true;
   }
   return false;
}

ENUM_ORDER_TYPE_FILLING Filling(const string symbol)
{
   long mode=SymbolInfoInteger(symbol,SYMBOL_FILLING_MODE);
   long execution=SymbolInfoInteger(symbol,SYMBOL_TRADE_EXEMODE);
   if((mode & SYMBOL_FILLING_IOC)!=0) return ORDER_FILLING_IOC;
   if((mode & SYMBOL_FILLING_FOK)!=0) return ORDER_FILLING_FOK;
   if(execution!=SYMBOL_TRADE_EXECUTION_MARKET) return ORDER_FILLING_RETURN;
   return ORDER_FILLING_FOK; // broker may reject if neither FOK nor IOC is offered
}

void SendClose(const int i)
{
   if(targets[i].done || targets[i].failed || targets[i].awaiting) return;
   ulong ticket=0;
   string symbol="";
   double volume=0;
   ENUM_POSITION_TYPE type=POSITION_TYPE_BUY;
   if(!Locate(targets[i].identifier,ticket,symbol,volume,type))
   {
      targets[i].done=true;
      return;
   }
   if(targets[i].attempts>=InpMaxAttempts)
   {
      targets[i].failed=true;
      return;
   }
   targets[i].attempts++;
   targets[i].ticket=ticket;
   targets[i].symbol=symbol;
   targets[i].sent_ms=GetTickCount64();
   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0 || tick.ask<=0)
   {
      PrintFormat("Close %I64u: no valid quote",ticket);
      return;
   }
   MqlTradeRequest req={};
   MqlTradeResult result={};
   req.action=TRADE_ACTION_DEAL;
   req.position=ticket;
   req.symbol=symbol;
   req.volume=volume;
   req.type=(type==POSITION_TYPE_BUY ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
   req.price=(type==POSITION_TYPE_BUY ? tick.bid : tick.ask);
   req.deviation=InpDeviationPoints;
   req.type_filling=Filling(symbol);
   req.comment="UltraFastCloseAll";
   ResetLastError();
   bool accepted=OrderSendAsync(req,result);
   if(accepted && (result.retcode==TRADE_RETCODE_PLACED || result.retcode==TRADE_RETCODE_DONE))
   {
      targets[i].awaiting=true;
   }
   else
   {
      PrintFormat("Close %I64u send failed: retcode=%u error=%d",ticket,result.retcode,GetLastError());
   }
}

void StartClose()
{
   if(active) return;
   ArrayResize(targets,0);
   int total=PositionsTotal();
   for(int p=total-1;p>=0;p--)
   {
      ulong ticket=PositionGetTicket(p);
      if(ticket==0) continue;
      int n=ArraySize(targets);
      ArrayResize(targets,n+1);
      targets[n].identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
      targets[n].ticket=ticket;
      targets[n].symbol=PositionGetString(POSITION_SYMBOL);
      targets[n].attempts=0;
      targets[n].sent_ms=0;
      targets[n].awaiting=false;
      targets[n].done=false;
      targets[n].failed=false;
   }
   if(ArraySize(targets)==0)
   {
      Print("Close All: no open positions");
      return;
   }
   active=true;
   started_ms=GetTickCount64();
   ObjectSetString(0,BUTTON_NAME,OBJPROP_TEXT,"CLOSING...");
   PrintFormat("Close All: snapshot of %d positions",ArraySize(targets));
   for(int i=0;i<ArraySize(targets);i++) SendClose(i);
}

void OnChartEvent(const int id,const long &lparam,const double &dparam,const string &sparam)
{
   if(id==CHARTEVENT_OBJECT_CLICK && sparam==BUTTON_NAME)
   {
      ObjectSetInteger(0,BUTTON_NAME,OBJPROP_STATE,false);
      StartClose();
   }
}

void OnTradeTransaction(const MqlTradeTransaction &trans,const MqlTradeRequest &request,const MqlTradeResult &result)
{
   if(!active) return;
   // OnTradeTransaction is used to promptly trigger reconciliation.
   // Do not assume transaction order or treat a server acceptance as execution.
   if(trans.type!=TRADE_TRANSACTION_DEAL_ADD && trans.type!=TRADE_TRANSACTION_REQUEST)
      return;
   for(int i=0;i<ArraySize(targets);i++)
   {
      if(targets[i].done || targets[i].failed) continue;
      ulong t=0; string s=""; double v=0; ENUM_POSITION_TYPE pt=POSITION_TYPE_BUY;
      if(!Locate(targets[i].identifier,t,s,v,pt)) targets[i].done=true;
   }
}

void OnTimer()
{
   if(!active) return;
   ulong now=GetTickCount64();
   int done=0,failed=0;
   bool timeout=(now-started_ms >= (ulong)InpTimeoutSeconds*1000);
   for(int i=0;i<ArraySize(targets);i++)
   {
      if(targets[i].done) {done++;continue;}
      if(targets[i].failed) {failed++;continue;}
      ulong t=0; string s=""; double v=0; ENUM_POSITION_TYPE pt=POSITION_TYPE_BUY;
      if(!Locate(targets[i].identifier,t,s,v,pt))
      {
         targets[i].done=true;
         done++;
         continue;
      }
      if(timeout)
      {
         targets[i].failed=true;
         failed++;
         continue;
      }
      if(now-targets[i].sent_ms < (ulong)InpRetryDelayMs) continue;
      // An async request can remain unresolved. To avoid overlapping closes,
      // reconcile via trade history/order state before retrying.
      if(targets[i].awaiting)
      {
         // Do not submit a second close while the first is unconfirmed.
         // It will be reported as unresolved on timeout.
         continue;
      }
      SendClose(i);
   }
   if(done+failed==ArraySize(targets))
   {
      active=false;
      ObjectSetString(0,BUTTON_NAME,OBJPROP_TEXT,"CLOSE ALL");
      PrintFormat("Close All finished: closed=%d unresolved=%d elapsed=%I64u ms",done,failed,now-started_ms);
   }
}
