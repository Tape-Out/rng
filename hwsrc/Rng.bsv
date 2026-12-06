package Rng;

import FIFOF::*;
import RegIf::*;
import RngRegs::*;
import RngHealth::*;

typedef struct {
  Bool fifo;
} RngCfg;

interface RngPins;
  (* always_ready, always_enabled, prefix = "" *)
  method Action noise((* port = "noise_i" *) Bit#(1) b);
endinterface

interface RngIfc#(numeric type aw, numeric type dw, numeric type hTenths);
  interface RegIf#(aw, dw) regs;
  interface RngPins        pins;
  (* always_ready *) method Bool irq;
endinterface

module mkRng#(RngCfg cfg)(RngIfc#(aw, dw, hTenths))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_a, 8, aw), Add#(_b, 1, dw),
              Add#(_c, 16, dw), Add#(_d, 32, dw), Add#(_e, 3, dw));

  RngRegsIfc#(aw, dw) r <- mkRngRegs(RngRegsCfg { fifo: cfg.fifo });

  Integer rctC = rctCutoff(valueOf(hTenths));
  Integer aptC = aptCutoff(valueOf(hTenths));

  Wire#(Bit#(1)) noiseIn <- mkBypassWire;
  Reg#(Bool) take[2]  <- mkCReg(2, False);
  Reg#(Bool) swSet[2] <- mkCReg(2, False);
  Reg#(Bool) swClr[2] <- mkCReg(2, False);

  FIFOF#(Bit#(32)) fifo <- mkUGSizedFIFOF(4);
  Reg#(Bit#(3))    fCnt <- mkReg(0);
  Wire#(Bit#(32))  fifoHead <- mkDWire(0);

  Reg#(Bool)            prevEn <- mkReg(False);
  Reg#(Bool)            first  <- mkReg(True);
  Reg#(Bit#(1))         rA     <- mkReg(0);
  Reg#(UInt#(8))        rB     <- mkReg(0);
  Reg#(Bit#(1))         aA     <- mkReg(0);
  Reg#(UInt#(11))       aB     <- mkReg(0);
  Reg#(UInt#(11))       aI     <- mkReg(0);
  Reg#(Bool)            rctF   <- mkReg(False);
  Reg#(Bool)            aptF   <- mkReg(False);
  Reg#(Bool)            ready  <- mkReg(False);
  Reg#(Maybe#(Bit#(1))) half   <- mkReg(tagged Invalid);
  Reg#(Bit#(32))        word   <- mkReg(0);
  Reg#(UInt#(6))        nbits  <- mkReg(0);
  Reg#(Bool)            valid  <- mkReg(False);
  Reg#(Bool)            swIrq  <- mkReg(False);

  Bool offer = (cfg.fifo ? fifo.notEmpty : valid) && !take[0];
  PulseWire offered <- mkPulseWire;

  rule drive_fifo_head (cfg.fifo && fifo.notEmpty);
    fifoHead <= fifo.first;
  endrule

  rule mark;
    if (r.data_rd && offered) take[1] <= True;
    if (r.irq_set_wr && r.irq_set_wr_val == 1) swSet[1] <= True;
    if (r.irq_clr_wr && r.irq_clr_wr_val == 1) swClr[1] <= True;
  endrule

  rule step;
    Bit#(1) x    = noiseIn;
    Bool    en   = r.ctrl_en == 1;
    Bool    rise = en && !prevEn;

    Bool            nFirst = first;
    Bit#(1)         nRA    = rA;
    UInt#(8)        nRB    = rB;
    Bit#(1)         nAA    = aA;
    UInt#(11)       nAB    = aB;
    UInt#(11)       nAI    = aI;
    Bool            nRctF  = rctF;
    Bool            nAptF  = aptF;
    Bool            nReady = ready;
    Maybe#(Bit#(1)) nHalf  = half;
    Bit#(32)        nWord  = word;
    UInt#(6)        nBits  = nbits;
    Bool            nValid = valid;
    Bool            doEnq  = False;

    if (!cfg.fifo && take[0] && valid) begin nValid = False; nBits = 0; end

    if (rise) begin
      nFirst = True; nAI = 0; nRctF = False; nAptF = False; nReady = False;
      nHalf = tagged Invalid; nBits = 0; nValid = False;
    end else if (en) begin
      if (first) begin
        nRA = x; nRB = 1; nFirst = False;
      end else if (x == rA) begin
        if (rB < fromInteger(rctC)) nRB = rB + 1;
        if (rB + 1 >= fromInteger(rctC)) nRctF = True;
      end else begin
        nRA = x; nRB = 1;
      end

      if (aI == 0) begin
        nAA = x; nAB = 1; nAI = 1;
      end else begin
        UInt#(11) b = aB + ((x == aA) ? 1 : 0);
        if (b >= fromInteger(aptC)) nAptF = True;
        nAB = b;
        if (aI == 1023) begin
          if (1024 - b >= fromInteger(aptC)) nAptF = True;
          nAI = 0;
          if (!rctF && !aptF && !nRctF && !nAptF) nReady = True;
        end else
          nAI = aI + 1;
      end

      Bool canCollect = ready && !nRctF && !nAptF && (cfg.fifo ? fifo.notFull : !nValid);
      if (canCollect) begin
        if (half matches tagged Valid .h) begin
          if (h != x) begin
            nWord = {word[30:0], h};
            if (nbits == 31) begin
              nBits = 0;
              if (cfg.fifo) doEnq = True;
              else nValid = True;
            end else nBits = nbits + 1;
          end
          nHalf = tagged Invalid;
        end else
          nHalf = tagged Valid x;
      end
      if (nRctF || nAptF) nValid = False;
    end

    if (cfg.fifo) begin
      if (rise || nRctF || nAptF) begin
        fifo.clear;
        fCnt <= 0;
      end else begin
        Bool doDeq = take[0] && fifo.notEmpty;
        if (doDeq) fifo.deq;
        if (doEnq) fifo.enq(nWord);
        if (doEnq && !doDeq) fCnt <= fCnt + 1;
        else if (!doEnq && doDeq) fCnt <= fCnt - 1;
      end
    end

    swIrq <= (swIrq && !swClr[0]) || swSet[0];
    swSet[0] <= False;
    swClr[0] <= False;

    prevEn <= en;
    take[0] <= False;
    first <= nFirst; rA <= nRA; rB <= nRB;
    aA <= nAA; aB <= nAB; aI <= nAI;
    rctF <= nRctF; aptF <= nAptF; ready <= nReady;
    half <= nHalf; word <= nWord; nbits <= nBits; valid <= nValid;
  endrule

  Bit#(8) h8 = fromInteger(valueOf(hTenths));
  rule show;
    if (offer) offered.send;
    r.status_valid_in(offer ? 1 : 0);
    r.status_ready_in(ready ? 1 : 0);
    r.status_rctfail_in(rctF ? 1 : 0);
    r.status_aptfail_in(aptF ? 1 : 0);
    r.data_in(offer ? (cfg.fifo ? fifoHead : word) : 0);
    r.cutoff_rct_in(fromInteger(rctC));
    r.cutoff_apt_in(fromInteger(aptC));
    r.arch_id_in(32'h0600_0019);
    r.cap_in({ 23'h0, pack(cfg.fifo), h8 });
    r.version_in(32'h0001_0000);
    if (cfg.fifo) begin
      r.fifo_sts_count_in(fCnt);
      r.fifo_sts_empty_in(pack(!fifo.notEmpty));
      r.fifo_sts_full_in(pack(!fifo.notFull));
    end
  endrule

  interface regs = r.regs;
  interface RngPins pins;
    method Action noise(Bit#(1) b);
      noiseIn <= b;
    endmethod
  endinterface
  method Bool irq = r.ctrl_ien == 1 && (offer || rctF || aptF || swIrq);
endmodule

endpackage
