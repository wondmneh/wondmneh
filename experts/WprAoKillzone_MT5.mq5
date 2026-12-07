//+------------------------------------------------------------------+
//|                                           WprAoKillzone_MT5.mq5  |
//|  Williams %R + Awesome Oscillator entries, traded only inside    |
//|  the London / New York kill zones (SAST), with spread and ATR    |
//|  filters, break-even, trailing stop and an on-chart panel.       |
//+------------------------------------------------------------------+
#property version   "1.00"
#property description "Williams %R + Awesome Oscillator kill-zone EA"

#include <Trade/Trade.mqh>

//==================== Inputs ====================
input group "Trade"
input double Lots                   = 0.10;
input int    Slippage               = 3;       // max deviation, points
input long   Magic                  = 987654;
input bool   UseStopLoss            = true;
input int    StopLoss               = 300;     // points
input bool   UseTakeProfit          = true;
input int    TakeProfit             = 300;     // points
input int    TradesPerSignal        = 1;       // orders sent per signal (same direction only)
input bool   OneTradePerBar         = false;   // true = no re-entry on the bar that already traded

input group "Signal"
input int    WPRPeriod              = 14;
input double WPRBuyLevel            = -80.0;   // buy when %R is below this and AO > 0
input double WPRSellLevel           = -20.0;   // sell when %R is above this and AO < 0
input int    SignalShift            = 0;       // 0 = forming bar, 1 = last closed bar

input group "Trailing stop"
input bool   UseTrailingStop        = false;
input int    TrailingStop           = 150;     // points
input int    TrailingStep           = 50;      // points
input bool   UseAccountPercentTrail = true;    // trail by a share of balance instead of TrailingStop
input double TrailingAccountPercent = 25.0;    // % of balance the trail distance is worth

input group "Break-even"
input bool   UseBreakEven           = true;
input int    BreakEvenTriggerPips   = 50;
input int    BreakEvenOffsetPips    = 0;

input group "Filters"
input bool   UseSpreadFilter        = true;
input double MaxSpreadPips          = 30.0;
input bool   UseATRFilter           = true;
input double MinATRPips             = 20.0;

input group "Sessions (South African time, GMT+2)"
input bool   UseSessionFilter       = true;
input bool   UseLondonKillZone      = true;
input int    LondonStartHourSAST    = 9;
input int    LondonStartMinuteSAST  = 0;
input int    LondonEndHourSAST      = 11;
input int    LondonEndMinuteSAST    = 0;
input bool   UseNewYorkKillZone     = true;
input int    NewYorkStartHourSAST   = 15;
input int    NewYorkStartMinuteSAST = 30;
input int    NewYorkEndHourSAST     = 17;
input int    NewYorkEndMinuteSAST   = 30;
input int    TesterServerGMTOffset  = 0;       // broker server GMT offset, used in backtests only

input group "Panel"
input bool   ShowPanel              = true;

//==================== Globals ====================
#define PFX        "WAK_"
#define PANEL_BG   "WAK_BG"
#define BTN_CLOSE  "WAK_CLOSE_ALL"
#define PANEL_ROWS 10

CTrade   trade;
int      hWPR = INVALID_HANDLE, hAO = INVALID_HANDLE, hATR = INVALID_HANDLE;
datetime lastEntryBar = 0;

const string rowKeys[PANEL_ROWS] = {"Balance", "Equity", "Free margin", "Drawdown", "Open P/L",
                                    "Position", "Today P/L", "ATR(14)", "Spread", "Session"};

//==================== Helpers ====================
int PipFactor()
  {
   return (_Digits == 3 || _Digits == 5) ? 10 : 1;
  }

double PipSize()
  {
   return PipFactor() * _Point;
  }

double SpreadPips()
  {
   return (double)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) / PipFactor();
  }

double ReadBuffer(const int handle, const int shift)
  {
   double buf[];
   if(handle == INVALID_HANDLE || CopyBuffer(handle, 0, shift, 1, buf) != 1)
      return EMPTY_VALUE;
   return buf[0];
  }

double ATRPips()
  {
   double atr = ReadBuffer(hATR, 0);
   if(atr == EMPTY_VALUE || atr <= 0.0)
      return 0.0;
   return atr / PipSize();
  }

double NormalizeLot(double lot)
  {
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0)
      step = minLot;
   if(lot < minLot)
      lot = minLot;
   if(lot > maxLot)
      lot = maxLot;
   int steps = (int)MathFloor((lot - minLot) / step + 1e-9);
   return NormalizeDouble(minLot + steps * step, 8);
  }

// Selects the position at index i and tells whether it belongs to this EA.
bool SelectOwnPosition(const int i, ulong &ticket)
  {
   ticket = PositionGetTicket(i);
   if(ticket == 0)
      return false;
   return PositionGetString(POSITION_SYMBOL) == _Symbol &&
          PositionGetInteger(POSITION_MAGIC) == Magic;
  }

int CountOwnPositions()
  {
   int n = 0;
   ulong ticket;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(SelectOwnPosition(i, ticket))
         n++;
   return n;
  }

//==================== Filters ====================
int MinutesNowSAST()
  {
// In the tester TimeGMT() returns server time, so the broker offset is removed by hand.
   datetime gmt = (MQLInfoInteger(MQL_TESTER) != 0) ? TimeCurrent() - TesterServerGMTOffset * 3600 : TimeGMT();
   MqlDateTime t;
   TimeToStruct(gmt + 2 * 3600, t);
   return t.hour * 60 + t.min;
  }

bool InTimeWindow(const int nowMin, const int sh, const int sm, const int eh, const int em)
  {
   int startMin = sh * 60 + sm;
   int endMin   = eh * 60 + em;
   if(startMin <= endMin)
      return nowMin >= startMin && nowMin <= endMin;
   return nowMin >= startMin || nowMin <= endMin;   // window crossing midnight
  }

bool InLondon(const int nowMin)
  {
   return UseLondonKillZone && InTimeWindow(nowMin, LondonStartHourSAST, LondonStartMinuteSAST,
                                            LondonEndHourSAST, LondonEndMinuteSAST);
  }

bool InNewYork(const int nowMin)
  {
   return UseNewYorkKillZone && InTimeWindow(nowMin, NewYorkStartHourSAST, NewYorkStartMinuteSAST,
                                             NewYorkEndHourSAST, NewYorkEndMinuteSAST);
  }

bool PassSessionFilter()
  {
   if(!UseSessionFilter)
      return true;
   int nowMin = MinutesNowSAST();
   return InLondon(nowMin) || InNewYork(nowMin);
  }

bool PassSpreadFilter()
  {
   return !UseSpreadFilter || SpreadPips() <= MaxSpreadPips;
  }

bool PassATRFilter()
  {
   return !UseATRFilter || ATRPips() >= MinATRPips;
  }

bool CanOpenNewTrade()
  {
   return PassSpreadFilter() && PassATRFilter() && PassSessionFilter();
  }

//==================== Orders ====================
bool OpenTrade(const bool isBuy)
  {
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double sl = 0.0, tp = 0.0;

   if(isBuy)
     {
      if(UseStopLoss)
         sl = NormalizeDouble(bid - StopLoss * _Point, _Digits);
      if(UseTakeProfit)
         tp = NormalizeDouble(bid + TakeProfit * _Point, _Digits);
      return trade.Buy(NormalizeLot(Lots), _Symbol, 0.0, sl, tp, "WprAo buy");
     }

   if(UseStopLoss)
      sl = NormalizeDouble(ask + StopLoss * _Point, _Digits);
   if(UseTakeProfit)
      tp = NormalizeDouble(ask - TakeProfit * _Point, _Digits);
   return trade.Sell(NormalizeLot(Lots), _Symbol, 0.0, sl, tp, "WprAo sell");
  }

// Moves the stop only when the broker's minimum stop distance allows it.
void MoveStop(const ulong ticket, const long type, double newSL, const double tp)
  {
   newSL = NormalizeDouble(newSL, _Digits);
   double minDist = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
   if(type == POSITION_TYPE_BUY && SymbolInfoDouble(_Symbol, SYMBOL_BID) - newSL < minDist)
      return;
   if(type == POSITION_TYPE_SELL && newSL - SymbolInfoDouble(_Symbol, SYMBOL_ASK) < minDist)
      return;
   trade.PositionModify(ticket, newSL, tp);
  }

void CloseAllPositionsAndOrders()
  {
   ulong ticket;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(SelectOwnPosition(i, ticket))
         trade.PositionClose(ticket);

   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ticket = OrderGetTicket(i);
      if(ticket > 0 && OrderGetString(ORDER_SYMBOL) == _Symbol && OrderGetInteger(ORDER_MAGIC) == Magic)
         trade.OrderDelete(ticket);
     }
  }

//==================== Trade management ====================
void ApplyBreakEven()
  {
   if(!UseBreakEven)
      return;

   double trigger = BreakEvenTriggerPips * PipSize();
   double offset  = BreakEvenOffsetPips * PipSize();
   ulong ticket;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(!SelectOwnPosition(i, ticket))
         continue;

      long   type      = PositionGetInteger(POSITION_TYPE);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl        = PositionGetDouble(POSITION_SL);
      double tp        = PositionGetDouble(POSITION_TP);

      if(type == POSITION_TYPE_BUY)
        {
         double beSL = NormalizeDouble(openPrice + offset, _Digits);
         if(SymbolInfoDouble(_Symbol, SYMBOL_BID) >= openPrice + trigger && (sl == 0.0 || sl < beSL))
            MoveStop(ticket, type, beSL, tp);
        }
      else
        {
         double beSL = NormalizeDouble(openPrice - offset, _Digits);
         if(SymbolInfoDouble(_Symbol, SYMBOL_ASK) <= openPrice - trigger && (sl == 0.0 || sl > beSL))
            MoveStop(ticket, type, beSL, tp);
        }
     }
  }

// Price distance at which the given volume would lose (or gain) moneyAmount.
double MoneyToPriceDistance(const double moneyAmount, const double volume)
  {
   if(moneyAmount <= 0.0 || volume <= 0.0)
      return 0.0;
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickValue <= 0.0 || tickSize <= 0.0)
      return 0.0;
   return moneyAmount / (tickValue * volume) * tickSize;
  }

void ApplyTrailingStop()
  {
   if(!UseTrailingStop)
      return;

   double stepPrice = TrailingStep * _Point;
   double beOffset  = BreakEvenOffsetPips * PipSize();
   ulong ticket;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(!SelectOwnPosition(i, ticket))
         continue;

      long   type      = PositionGetInteger(POSITION_TYPE);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl        = PositionGetDouble(POSITION_SL);
      double tp        = PositionGetDouble(POSITION_TP);
      double volume    = PositionGetDouble(POSITION_VOLUME);

      double distance = TrailingStop * _Point;
      if(UseAccountPercentTrail)
         distance = MoneyToPriceDistance(AccountInfoDouble(ACCOUNT_BALANCE) * TrailingAccountPercent / 100.0, volume);
      if(distance <= 0.0)
         continue;

      if(type == POSITION_TYPE_BUY)
        {
         double price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
         if(price <= openPrice)
            continue;
         double ts = price - distance;
         // once in profit the trail never sits below the break-even level
         if(UseBreakEven && ts < openPrice + beOffset)
            ts = openPrice + beOffset;
         if(sl == 0.0 || ts > sl + stepPrice)
            MoveStop(ticket, type, ts, tp);
        }
      else
        {
         double price = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
         if(price >= openPrice)
            continue;
         double ts = price + distance;
         if(UseBreakEven && ts > openPrice - beOffset)
            ts = openPrice - beOffset;
         if(sl == 0.0 || ts < sl - stepPrice)
            MoveStop(ticket, type, ts, tp);
        }
     }
  }

//==================== Panel ====================
void SetLabel(const string name, const string text, const int x, const int y, const color clr, const int size = 9)
  {
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
      ObjectSetString(0, name, OBJPROP_FONT, "Segoe UI");
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, size);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
     }
   ObjectSetString(0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
  }

void SetRow(const int row, const string value, const color clr = clrWhite)
  {
   int y = 40 + row * 18;
   SetLabel(PFX + "K" + IntegerToString(row), rowKeys[row], 20, y, clrSilver);
   SetLabel(PFX + "V" + IntegerToString(row), value, 120, y, clr);
  }

void CreatePanel()
  {
   int w = 270, h = 40 + PANEL_ROWS * 18 + 40;

   ObjectCreate(0, PANEL_BG, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_XDISTANCE, 10);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_YDISTANCE, 10);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_BGCOLOR, clrBlack);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_BORDER_TYPE, BORDER_FLAT);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_COLOR, clrDimGray);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, PANEL_BG, OBJPROP_BACK, false);

   SetLabel(PFX + "TITLE", "WPR + AO Kill Zone", 20, 16, clrGold, 10);

   ObjectCreate(0, BTN_CLOSE, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_XDISTANCE, 20);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_YDISTANCE, 40 + PANEL_ROWS * 18 + 6);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_XSIZE, w - 20);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_YSIZE, 24);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_BGCOLOR, clrTomato);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_COLOR, clrWhite);
   ObjectSetInteger(0, BTN_CLOSE, OBJPROP_FONTSIZE, 9);
   ObjectSetString(0, BTN_CLOSE, OBJPROP_TEXT, "CLOSE ALL");
  }

// Closed profit of this EA on this symbol since midnight server time.
double TodayProfit()
  {
   MqlDateTime md;
   TimeToStruct(TimeCurrent(), md);
   md.hour = 0;
   md.min  = 0;
   md.sec  = 0;

   double total = 0.0;
   if(!HistorySelect(StructToTime(md), TimeCurrent()))
      return 0.0;

   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong deal = HistoryDealGetTicket(i);
      if(deal == 0)
         continue;
      if(HistoryDealGetString(deal, DEAL_SYMBOL) != _Symbol || HistoryDealGetInteger(deal, DEAL_MAGIC) != Magic)
         continue;
      if(HistoryDealGetInteger(deal, DEAL_ENTRY) == DEAL_ENTRY_IN)
         continue;
      total += HistoryDealGetDouble(deal, DEAL_PROFIT) + HistoryDealGetDouble(deal, DEAL_SWAP) +
               HistoryDealGetDouble(deal, DEAL_COMMISSION);
     }
   return total;
  }

void UpdatePanel()
  {
   if(!ShowPanel)
      return;

   double bal  = AccountInfoDouble(ACCOUNT_BALANCE);
   double eq   = AccountInfoDouble(ACCOUNT_EQUITY);
   double free = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   double dd   = (bal > 0.0) ? MathMax(0.0, (bal - eq) / bal * 100.0) : 0.0;

   double netLots = 0.0, floatPL = 0.0;
   ulong ticket;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(!SelectOwnPosition(i, ticket))
         continue;
      double vol = PositionGetDouble(POSITION_VOLUME);
      netLots += (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? vol : -vol;
      floatPL += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
     }

   string posTxt = "Flat";
   if(netLots > 0.0)
      posTxt = StringFormat("Buy %.2f lots", netLots);
   else if(netLots < 0.0)
      posTxt = StringFormat("Sell %.2f lots", -netLots);

   int    nowMin  = MinutesNowSAST();
   string session = !UseSessionFilter ? "Always on" : InLondon(nowMin) ? "London" : InNewYork(nowMin) ? "New York" : "Closed";
   double todayPL = TodayProfit();
   double atrPips = ATRPips();
   double spread  = SpreadPips();

   SetRow(0, StringFormat("%.2f", bal));
   SetRow(1, StringFormat("%.2f", eq));
   SetRow(2, StringFormat("%.2f", free));
   SetRow(3, StringFormat("%.2f %%", dd), dd > 0.0 ? clrTomato : clrWhite);
   SetRow(4, StringFormat("%+.2f", floatPL), floatPL >= 0.0 ? clrAqua : clrTomato);
   SetRow(5, posTxt);
   SetRow(6, StringFormat("%+.2f", todayPL), todayPL >= 0.0 ? clrAqua : clrTomato);
   SetRow(7, StringFormat("%.1f pips", atrPips), PassATRFilter() ? clrWhite : clrTomato);
   SetRow(8, StringFormat("%.1f pips", spread), PassSpreadFilter() ? clrWhite : clrTomato);
   SetRow(9, session, PassSessionFilter() ? clrAqua : clrSilver);
   ChartRedraw(0);
  }

//==================== EA lifecycle ====================
int OnInit()
  {
   hWPR = iWPR(_Symbol, PERIOD_CURRENT, WPRPeriod);
   hAO  = iAO(_Symbol, PERIOD_CURRENT);
   hATR = iATR(_Symbol, PERIOD_CURRENT, 14);
   if(hWPR == INVALID_HANDLE || hAO == INVALID_HANDLE || hATR == INVALID_HANDLE)
     {
      Print("Failed to create indicator handles");
      return INIT_FAILED;
     }

   trade.SetExpertMagicNumber(Magic);
   trade.SetDeviationInPoints(Slippage);
   trade.SetTypeFillingBySymbol(_Symbol);

   if(ShowPanel)
     {
      CreatePanel();
      UpdatePanel();
      EventSetTimer(1);
     }
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   ObjectsDeleteAll(0, PFX);
   IndicatorRelease(hWPR);
   IndicatorRelease(hAO);
   IndicatorRelease(hATR);
  }

void OnTimer()
  {
   UpdatePanel();
  }

void OnTick()
  {
   double wpr = ReadBuffer(hWPR, SignalShift);
   double ao  = ReadBuffer(hAO, SignalShift);

   if(wpr != EMPTY_VALUE && ao != EMPTY_VALUE)
     {
      bool buySignal  = (wpr < WPRBuyLevel && ao > 0.0);
      bool sellSignal = (wpr > WPRSellLevel && ao < 0.0);
      datetime bar    = iTime(_Symbol, PERIOD_CURRENT, 0);
      bool barFree    = !OneTradePerBar || bar != lastEntryBar;

      // No hedging: a new signal is taken only when this EA is flat.
      if((buySignal || sellSignal) && barFree && CountOwnPositions() == 0 && CanOpenNewTrade())
        {
         for(int n = 0; n < TradesPerSignal; n++)
            if(OpenTrade(buySignal))
               lastEntryBar = bar;
        }
     }

   ApplyBreakEven();
   ApplyTrailingStop();
  }

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
  {
   if(id == CHARTEVENT_OBJECT_CLICK && sparam == BTN_CLOSE)
     {
      CloseAllPositionsAndOrders();
      ObjectSetInteger(0, BTN_CLOSE, OBJPROP_STATE, false);
      UpdatePanel();
     }
  }
//+------------------------------------------------------------------+
