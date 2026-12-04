// MT5 port of the gold trend-compounding simulator rules. Acts once per closed bar.
#property strict
#include <Trade/Trade.mqh>

input double RiskPct      = 1.0;   // % of balance risked per trade
input double MinLotMaxRiskPct = 10.0; // if RiskPct is too small for the minimum lot, still trade it up to this risk %
input double StopK        = 15;    // stop = StopK x volatility
input double Band         = 2;     // trend filter, x volatility
input bool   LockOn       = true;  // profit lock
input double LockStart    = 1.0;   // lock after profit of N x stop
input double LockTrail    = 0.5;   // then trail at N x stop
input int    FastEMA      = 80;
input int    SlowEMA      = 250;
input int    VolN         = 100;
input int    CooldownBars = 6;
input long   Magic        = 420250;

CTrade   trade;
int      hF, hS;
datetime lastBar  = 0;
int      cooldown = 0;
bool     hadPos   = false;

string DistKey() { return "TC_dist_" + _Symbol + "_" + (string)Magic; }

int OnInit()
{
   hF = iMA(_Symbol, _Period, FastEMA, 0, MODE_EMA, PRICE_CLOSE);
   hS = iMA(_Symbol, _Period, SlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   if(hF == INVALID_HANDLE || hS == INVALID_HANDLE) return INIT_FAILED;
   trade.SetExpertMagicNumber(Magic);
   trade.SetTypeFillingBySymbol(_Symbol);   // default fill policy is rejected on some brokers
   return INIT_SUCCEEDED;
}

// average absolute close-to-close move over the last VolN closed bars
double Volatility()
{
   double c[];
   if(CopyClose(_Symbol, _Period, 1, VolN + 1, c) != VolN + 1) return 0;
   double s = 0;
   for(int i = 1; i <= VolN; i++) s += MathAbs(c[i] - c[i - 1]);
   return s / VolN;
}

ulong FindPosition()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t && PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == Magic) return t;
   }
   return 0;
}

void OnTick()
{
   datetime bar = iTime(_Symbol, _Period, 0);
   if(bar == lastBar) return;          // act once per closed bar
   lastBar = bar;
   if(Bars(_Symbol, _Period) < SlowEMA + 50) return;

   double f[1], s[1];
   if(CopyBuffer(hF, 0, 1, 1, f) != 1 || CopyBuffer(hS, 0, 1, 1, s) != 1) return;
   double vol = Volatility();
   if(vol <= 0) return;
   double diff = f[0] - s[0], thr = Band * vol;
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   ulong ticket = FindPosition();
   if(!ticket && hadPos) cooldown = CooldownBars;   // position closed since last bar
   else if(cooldown > 0) cooldown--;
   hadPos = (ticket != 0);

   if(ticket)
   {
      int    dir   = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      double px    = dir > 0 ? bid : ask;
      // the initial stop distance survives restarts in a terminal global variable
      double dist  = GlobalVariableCheck(DistKey()) ? GlobalVariableGet(DistKey())
                                                    : MathAbs(entry - sl);

      if(diff * dir < -thr) { trade.PositionClose(ticket); return; }   // trend flipped

      if(LockOn && dist > 0 && (px - entry) * dir >= LockStart * dist)
      {
         double ns     = NormalizeDouble(px - dir * LockTrail * dist, _Digits);
         double minGap = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
         if((ns - sl) * dir > 0 && MathAbs(px - ns) > minGap)
            trade.PositionModify(ticket, ns, 0);
      }
      return;
   }

   if(cooldown > 0) return;
   int dir = diff > thr ? 1 : diff < -thr ? -1 : 0;
   if(!dir) return;

   double dist     = StopK * vol;
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double step     = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minLot   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(tickVal <= 0 || tickSize <= 0 || step <= 0) return;

   double lossPerLot = dist / tickSize * tickVal;
   double lot = AccountInfoDouble(ACCOUNT_BALANCE) * RiskPct / 100.0 / lossPerLot;
   lot = MathMin(MathFloor(lot / step + 1e-9) * step, maxLot);
   if(lot < minLot)
   {
      // small account: fall back to the minimum lot, as the simulator does, within a risk cap
      double bal     = AccountInfoDouble(ACCOUNT_BALANCE);
      double riskMin = bal > 0 ? minLot * lossPerLot / bal * 100.0 : 1e9;
      if(riskMin > MinLotMaxRiskPct)
      {
         static datetime lastWarn = 0;
         if(bar - lastWarn >= 86400)
         {
            lastWarn = bar;
            PrintFormat("Signal skipped: minimum lot %.2f would risk %.1f%% of balance (stop distance %.2f). "
                        "Use a larger deposit, a lower timeframe, a cent account, or raise MinLotMaxRiskPct.",
                        minLot, riskMin, dist);
         }
         return;
      }
      lot = minLot;
   }

   double price = dir > 0 ? ask : bid, margin;
   ENUM_ORDER_TYPE type = dir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   if(!OrderCalcMargin(type, _Symbol, lot, price, margin) ||
      margin > AccountInfoDouble(ACCOUNT_MARGIN_FREE))
   {
      Print("Signal skipped: not enough free margin for ", DoubleToString(lot, 2), " lot");
      return;
   }

   double sl = NormalizeDouble(price - dir * dist, _Digits);
   bool ok = dir > 0 ? trade.Buy(lot, _Symbol, 0, sl, 0)
                     : trade.Sell(lot, _Symbol, 0, sl, 0);
   if(ok) { GlobalVariableSet(DistKey(), dist); hadPos = true; }
   else Print("Order failed: ", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
}
