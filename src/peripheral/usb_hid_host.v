// Usb_hid_host: A compact USB HID host core.
//
// nand2mario, 8/2023, based on work by hi631
// 
// This should support keyboard, mouse and gamepad input out of the box, over low-speed 
// USB (1.5Mbps). Just connect D+, D-, VBUS (5V) and GND, and two 15K resistors between 
// D+ and GND, D- and GND. Then provide a 12Mhz clock through usbclk.
//
// See https://github.com/nand2mario/usb_hid_host
//
// ============================================================================
//  VENDORED into ocbk. Upstream: https://github.com/nand2mario/usb_hid_host
//  (nand2mario, 8/2023, after hi631 and the UKP in FPGA pc8001). Re-sync from
//  upstream is fine, but re-apply the marked local hooks and re-run
//  sim/usb/run.sh afterwards.
//
//  HOW IT IS CLOCKED HERE. usbclk is cpu_clkgen's usb_clk: a 50% duty 12.08 MHz
//  fabric clock, 96.6477/8, i.e. the spec's 12 MHz +0.674% - the design's usual
//  error and far inside low-speed's +/-1.5% tolerance. It is a CLOCK and not
//  the spare dot_ena enable strobe at the same rate because this core's Fmax on
//  the EP1C12Q240C8 measures 79.4 MHz: as a clock-enabled block in sys_clk it
//  would have put a -2.25 ns path into the 96.65 MHz domain. In its own domain
//  it closes with ~63 ns of slack instead. See doc/dev/peripherals.md.
//
//  usbrst_n is vid_rst_n - POWER-ON ONLY. A warm reset must not drop the USB
//  link and force the device to re-enumerate; hot-plug is handled by ukp's own
//  watchdog (conct), not by a reset.
//
//  LOCAL HOOKS - all mechanical, no logic change, each marked at its site:
//    H1  usb_hid_host_rom's microcode path is a parameter (see that file)
//    H2  dbg_regs is upstream's own commented-out export, made real
//    H3  dev_connected exports ukp's connect flag
//    H4  dpi/dmi/ukprdyd/nakd moved above their uses (Icarus rejects
//        declaration-after-use; Quartus accepts it)
//    H5  power-up initialisers for the wrapper's un-reset output registers
//    H6  the hard-coded 12001-cycle "1 ms" tick lifted to a parameter
//
//  TWO UPSTREAM PROPERTIES DELIBERATELY LEFT ALONE:
//
//   1. ukp samples the pads with a SINGLE flop (`dpi <= usb_dp; dmi <= usb_dm`)
//      - no metastability hardening on an asynchronous input. A second stage is
//      NOT a safe blind fix: it would shift the sample point relative to the
//      `timing` counter that positions the mid-bit strobe, so it has to be
//      added together with a re-tuned `sample` constant and re-measured.
//      Upstream is field-proven on several boards and the port enumerates
//      keyboards and mice here, so this is documented, not "fixed".
//
//   2. `ug <= 9;` on a 1-bit reg (in ukp, the op=4 branch) is an upstream typo
//      that means `ug <= 1`. Harmless. Left verbatim so a re-sync diff stays
//      clean - do not "correct" it into something that changes behaviour.
//
//  DEVICE SUPPORT IS LOW-SPEED ONLY, and that is a real limitation rather than
//  a detail: a low-speed device announces itself with a 1.5k pull-up on D-, a
//  full-speed one pulls up D+ instead, and this core only ever watches D-. A
//  full-speed device is therefore not misclassified but INVISIBLE - `connected`
//  never asserts. Measured here: a Sony pad (054c:0cda) is full-speed and does
//  not appear at all, while USB keyboards and mice enumerate normally. There is
//  no hub support either (also needs full speed).
// ============================================================================

// LOCAL HOOK H6: MS_TICKS is upstream's hard-coded 12001-cycle "1 ms" tick,
// lifted to a parameter. The default is the real value and the build uses it; a
// testbench scales it down so the microcode's 200 ms attach wait plus its
// 10 ms + 40 ms bus reset do not cost a quarter-second of simulated time per
// leg (~3M clocks). sim/usb runs its functional legs scaled and keeps ONE slow
// leg at the real value to pin the tick itself.
module usb_hid_host #(parameter MS_TICKS = 12001) (
    input  usbclk,		            // 12MHz clock
    input  usbrst_n,	            // reset
    inout  usb_dm, usb_dp,          // USB D- and D+

    output reg [1:0] typ,           // device type. 0: no device, 1: keyboard, 2: mouse, 3: gamepad
    output reg report,              // pulse after report received from device. 
                                    // key_*, mouse_*, game_* valid depending on typ
    output conerr,                  // connection or protocol error

    // keyboard
    output reg [7:0] key_modifiers,
    output reg [7:0] key1, key2, key3, key4,

    // mouse
    output reg [7:0] mouse_btn,     // {5'bx, middle, right, left}
    output reg signed [7:0] mouse_dx,      // signed 8-bit, cleared after `report` pulse
    output reg signed [7:0] mouse_dy,      // signed 8-bit, cleared after `report` pulse

    // gamepad 
    output reg game_l, game_r, game_u, game_d,  // left right up down
    output reg game_a, game_b, game_x, game_y, game_sel, game_sta,
    // LOCAL HOOK H9 (ocbk): the shoulder triggers. Byte 6 carries them in its
    // low two bits, which upstream ignores entirely - it reads only [5:4] for
    // START/SELECT. Measured on the reference pad (081f:e401): L sends byte 6 =
    // 0x01, R sends 0x02, with the rest of the frame unchanged.
    output reg game_tl, game_tr,    // shoulder triggers: left, right  // buttons

    // debug
    output [63:0] dbg_hid_report,	// last HID report

    // LOCAL HOOKS (ocbk): two observability outputs for hardware bring-up.
    // dbg_regs is upstream's own `// assign dbg_regs = regs;` line made real
    // (an unpacked array cannot be assigned whole in Verilog, hence the
    // concatenation below); dev_connected exposes ukp's connect flag so a
    // dead port is distinguishable from a device that attached but failed to
    // enumerate. Neither carries any logic change.
    output [55:0] dbg_regs,		// {protocol,subclass,class,PID_H,PID_L,VID_H,VID_L}
    output        dev_connected
);

wire data_rdy;          // data ready
wire data_strobe;       // data strobe for each byte
wire [7:0] ukpdat;		// actual data
reg [7:0] regs [7];     // 0 (VID_L), 1 (VID_H), 2 (PID_L), 3 (PID_H), 4 (INTERFACE_CLASS), 5 (INTERFACE_SUBCLASS), 6 (INTERFACE_PROTOCOL)
wire save;			    // save dat[b] to output register r
wire [3:0] save_r;      // which register to save to
wire [3:0] save_b;      // dat[b]
wire connected;

wire [2:0] ukpidx;          // hook H8: the byte's position, from bitadr
ukp #(.MS_TICKS(MS_TICKS)) ukp(
    .usbrst_n(usbrst_n), .usbclk(usbclk),
    .usb_dp(usb_dp), .usb_dm(usb_dm), .usb_oe(),
    .ukprdy(data_rdy), .ukpstb(data_strobe), .ukpdat(ukpdat), .save(save), .save_r(save_r), .save_b(save_b),
    .connected(connected), .conerr(conerr), .ukpidx(ukpidx));

reg  data_strobe_r, data_rdy_r;	// delayed data_strobe and data_rdy
reg  [7:0] dat[8];		// data in last response
assign dbg_hid_report = {dat[7], dat[6], dat[5], dat[4], dat[3], dat[2], dat[1], dat[0]};
// LOCAL HOOK (ocbk): upstream's commented `assign dbg_regs = regs;`, made real.
assign dbg_regs     = {regs[6], regs[5], regs[4], regs[3], regs[2], regs[1], regs[0]};
assign dev_connected = connected;

// Gamepad types, see response_recognition below
// localparam D_GENERIC = 0;
// localparam D_GAMEPAD = 1;			
// localparam D_DS2_ADAPTER = 2;
// reg [3:0] dev = D_GENERIC;			// device type recognized through VID/PID
// assign dbg_dev = dev;

reg valid = 0;		    // whether current gamepad report is valid

// LOCAL HOOK H5: power-up values for the wrapper's output registers. The two
// wrapper always blocks have NO reset - upstream relies on the FPGA powering
// registers up at 0, which Cyclone I does, so this is not a logic change and
// adds no reset cone. Without it every one of these simulates as X until the
// first enumeration, and `typ` in particular would poison any consumer that
// muxes on it - X that a board would never show. Same hook class as
// ym2149.sv's group C.
initial begin
    typ = 2'd0; report = 1'b0;
    key_modifiers = 8'h00; key1 = 8'h00; key2 = 8'h00; key3 = 8'h00; key4 = 8'h00;
    mouse_btn = 8'h00; mouse_dx = 8'sh00; mouse_dy = 8'sh00;
    game_l = 0; game_r = 0; game_u = 0; game_d = 0;
    game_a = 0; game_b = 0; game_x = 0; game_y = 0; game_sel = 0; game_sta = 0;
    game_tl = 0; game_tr = 0;                                   // hook H9
end

always @(posedge usbclk) begin : process_in_data
    data_rdy_r <= data_rdy; data_strobe_r <= data_strobe;
    report <= 0;                    // ensure pulse
    if (report == 1) begin
        // clear mouse movement for later
        mouse_dx <= 0; mouse_dy <= 0;
    end
    if(data_rdy) begin
        if(data_strobe && ~data_strobe_r) begin  // rising edge of ukp data strobe
            dat[ukpidx] <= ukpdat;

            if (typ == 1) begin     // keyboard
                case (ukpidx)
                0: key_modifiers <= ukpdat;
                2: key1 <= ukpdat;
                3: key2 <= ukpdat;
                4: key3 <= ukpdat;
                5: key4 <= ukpdat;
                endcase
            end else if (typ == 2) begin    // mouse
                case (ukpidx)
                0: mouse_btn <= ukpdat;
                1: mouse_dx <= ukpdat;
                2: mouse_dy <= ukpdat;
                endcase
            end else if (typ == 3) begin    // gamepad
                // A typical report layout:
                // - d[3] is X axis (0: left, 255: right)
                // - d[4] is Y axis
                // - d[5][7:4] is buttons YBAX
                // - d[6][5:4] is buttons START,SELECT
                // Variations:
                // - Some gamepads uses d[0] and d[1] for X and Y axis.
                // - Some transmits a different set when d[0][1:0] is 2 (a dualshock adapater)
                case (ukpidx)
                0: begin
                    if (ukpdat[1:0] != 2'b10) begin
                        // for DualShock2 adapter, 2'b10 marks an irrelevant record
                        valid <= 1;
                        game_l <= 0; game_r <= 0; game_u <= 0; game_d <= 0;
                    end else
                        valid <= 0;
                    if (ukpdat==8'h00) {game_l, game_r} <= 2'b10;
                    if (ukpdat==8'hff) {game_l, game_r} <= 2'b01;
                end
                1: begin
                    if (ukpdat==8'h00) {game_u, game_d} <= 2'b10;
                    if (ukpdat==8'hff) {game_u, game_d} <= 2'b01;
                end
                3: if (valid) begin 
                    if (ukpdat[7:6]==2'b00) {game_l, game_r} <= 2'b10;
                    if (ukpdat[7:6]==2'b11) {game_l, game_r} <= 2'b01;
                end
                4: if (valid) begin 
                    if (ukpdat[7:6]==2'b00) {game_u, game_d} <= 2'b10;
                    if (ukpdat[7:6]==2'b11) {game_u, game_d} <= 2'b01;
                end
                5: if (valid) begin
                    game_x <= ukpdat[4];
                    game_a <= ukpdat[5];
                    game_b <= ukpdat[6];
                    game_y <= ukpdat[7];
                end
                6: if (valid) begin
                    game_sel <= ukpdat[4];
                    game_sta <= ukpdat[5];
                    game_tl  <= ukpdat[0];      // hook H9
                    game_tr  <= ukpdat[1];
                end
                endcase
                // TODO: add any special handling if needed 
                // (using the detected controller type in 'dev')                
            end
        end
    end
    if(~data_rdy && data_rdy_r && typ != 0)    // falling edge of ukp data ready
        report <= 1;
end

reg save_delayed;
reg connected_r;
always @(posedge usbclk) begin : response_recognition
    save_delayed <= save;
    if (save) begin
        regs[save_r] <= dat[save_b];
    end else if (save_delayed && ~save && save_r == 6) begin     
        // falling edge of save for bInterfaceProtocol
        if (regs[4] == 3) begin  // bInterfaceClass. 3: HID, other: non-HID
            if (regs[5] == 1)    // bInterfaceSubClass. 1: Boot device
                typ <= regs[6] == 1 ? 1 : 2;     // bInterfaceProtocol. 1: keyboard, 2: mouse
            else
                typ <= 3;       // gamepad
        end else
            typ <= 0;                   
    end
    connected_r <= connected;
    if (~connected & connected_r) typ <= 0;   // clear device type on disconnect
end

endmodule

module ukp #(parameter MS_TICKS = 12001) (
    input usbrst_n,
    input usbclk,				// 12MHz clock
    inout usb_dp, usb_dm,		// D+, D-
    output usb_oe,
    output reg ukprdy, 			// data frame is outputing
    output ukpstb,				// strobe for a byte within the frame
    output [2:0] ukpidx,		// hook H8: WHICH byte, from bitadr (see below)
    output reg [7:0] ukpdat,	// output data when ukpstb=1
    output reg save,			// save: regs[save_r] <= dat[save_b]
    output reg [3:0] save_r, save_b,
    output reg connected,
    output conerr
);

    parameter S_OPCODE = 0;
    parameter S_LDI0 = 1;
    parameter S_LDI1 = 2;
    parameter S_B0 = 3;
    parameter S_B1 = 4;
    parameter S_B2 = 5;
    parameter S_S0 = 6;
    parameter S_S1 = 7;
    parameter S_S2 = 8;
    parameter S_TOGGLE0 = 9;
    parameter S_TOGGLE1 = 10;

    wire [3:0] inst;
    reg  [3:0] insth;
    wire sample;						// 1: an IN sample is available
    // reg connected = 0;
    reg inst_ready = 0, up = 0, um = 0, cond = 0, nak = 0, dmis = 0;
    reg ug, ugw, nrzon;					// ug=1: output enabled, 0: hi-Z
    reg dpi, dmi;						// hook H4: moved up from the module foot
    reg ukprdyd;						// (Icarus rejects declaration-after-use)
    reg nakd;
    reg bank = 0, record1 = 0;
    reg [1:0] mbit = 0;					// 1: out4/outb is transmitting
    reg [3:0] state = 0, stated;
    reg [7:0] wk = 0;					// W register
    reg [7:0] sb = 0;					// out value
    reg [3:0] sadr;						// out4/outb write ptr
    reg [13:0] pc = 0, wpc;				// program counter, wpc = next pc
    reg [2:0] timing = 0;				// T register (0~7)
    reg [3:0] lb4 = 0, lb4w;
    reg [13:0] interval = 0;
    reg [6:0] bitadr = 0;				// 0~127
    reg [7:0] data = 0;					// received data

    reg [2:0] nrztxct, nrzrxct;			// NRZI trans/recv count for bit stuffing
    wire interval_cy = interval == MS_TICKS;   // hook H6
    wire next = ~(state == S_OPCODE & (
        inst ==2 & dmi |								// start
        (inst==4 || inst==5) & timing != 0 |			// out0/hiz
        inst ==13 & (~sample | (dpi | dmi) & wk != 1) |	// in 
        inst ==14 & ~interval_cy						// wait
    ));
    wire branch = state == S_B1 & cond;
    wire retpc  = state == S_OPCODE && inst==7  ? 1 : 0;
    wire jmppc  = state == S_OPCODE && inst==15 ? 1 : 0;
    wire dbit   = sb[7-sadr[2:0]];
    wire record;
    reg  dmid;
    reg [23:0] conct;
    assign conerr = conct[23] || ~usbrst_n;

    usb_hid_host_rom ukprom(.clk(usbclk), .adr(pc), .data(inst));

    always @(posedge usbclk) begin
        if(~usbrst_n) begin 
            pc <= 0; connected <= 0; cond <= 0; inst_ready <= 0; state <= S_OPCODE; timing <= 0; 
            mbit <= 0; bitadr <= 0; nak <= 1; ug <= 0;
        end else begin
            dpi <= usb_dp; dmi <= usb_dm;   // single-flop pad sample - see the
                                            // header note 1 before touching
            save <= 0;		// ensure pulse
            if (inst_ready) begin
                // Instruction decoding
                case(state)
                    S_OPCODE: begin
                        insth <= inst;
                        if(inst==1) state <= S_LDI0;						// op=ldi
                        if(inst==3) begin sadr <= 3; state <= S_S0; end		// op=out4
                        if(inst==4) begin ug <= 9; up <= 0; um <= 0; end // 9 on a
                                            // 1-bit reg = 1: upstream typo, left
                                            // verbatim (header note 2)
                        if(inst==5) begin ug <= 0; end
                        if(inst==6) begin sadr <= 7; state <= S_S0; end		// op=outb
                        if (inst[3:2]==2'b10) begin							// op=10xx(BZ,BC,BNAK,DJNZ)
                            state <= S_B0;
                            case (inst[1:0])
                                2'b00: cond <= ~dmi;
                                2'b01: cond <= connected;
                                2'b10: cond <= nak;
                                2'b11: cond <= wk != 1;
                            endcase
                        end
                        if(inst==11 | inst==13 & sample) wk <= wk - 8'd1;	// op=DJNZ,IN
                        if(inst==15) begin state <= S_B2; cond <= 1; end	// op=jmp
                        if(inst==12) state <= S_TOGGLE0;
                    end
                    // Instructions with operands
                    // ldi
                    S_LDI0: begin	wk[3:0] <= inst; state <= S_LDI1;	end
                    S_LDI1: begin	wk[7:4] <= inst; state <= S_OPCODE; end
                    // branch/jmp
                    S_B2: begin lb4w <= inst; state <= S_B0; end
                    S_B0: begin lb4  <= inst; state <= S_B1; end
                    S_B1: state <= S_OPCODE;
                    // out
                    S_S0: begin sb[3:0] <= inst; state <= S_S1; end
                    S_S1: begin sb[7:4] <= inst; state <= S_S2; mbit <= 1; end
                    // toggle and save
                    S_TOGGLE0: begin 
                        if (inst == 15) connected <= ~connected;// toggle
                        else save_r <= inst;                    // save
                        state <= S_TOGGLE1;
                      end
                    S_TOGGLE1: begin
                        if (inst != 15) begin
                            save_b <= inst;
                            save <= 1;
                        end
                        state <= S_OPCODE;
                    end
                endcase
                // pc control
                if (mbit==0) begin 
                    if(jmppc) wpc <= pc + 4;
                    if (next | branch | retpc) begin
                        if(retpc) pc <= wpc;					// ret
                        else if(branch)
                            if(insth==15)						// jmp
                                pc <= { inst, lb4, lb4w, 2'b00 };
                            else								// branch
                                pc <= { 4'b0000, inst, lb4, 2'b00 };
                        else	pc <= pc + 1;					// next
                        inst_ready <= 0;
                    end
                end
            end
            else inst_ready <= 1;
            // bit transmission (out4/outb)
            if (mbit==1 && timing == 0) begin
                if(ug==0) nrztxct <= 0;
                else
                    if(dbit) nrztxct <= nrztxct + 1;
                    else     nrztxct <= 0;
                if(insth == 4'd6) begin
                    if(nrztxct!=6) begin up <= dbit ?  up : ~up; um <= dbit ? ~up :  up; end
                    else           begin up <= ~up; um <= up; nrztxct <= 0; end
                end else begin
                    up <=  sb[{1'b1,sadr[1:0]}]; um <= sb[sadr[2:0]];
                end
                ug <= 1'b1; 
                if(nrztxct!=6) sadr <= sadr - 4'd1;
                if(sadr==0) begin mbit <= 0; state <= S_OPCODE; end
            end
            // start instruction
            dmid <= dmi;
            if (inst_ready & state == S_OPCODE & inst == 4'b0010) begin // op=start 
                bitadr <= 0; nak <= 1; nrzrxct <= 0;
            end else 
                if(ug==0 && dmi!=dmid) timing <= 1;
                else                   timing <= timing + 1;
            // IN instruction
            if (sample) begin
                if (bitadr == 8) nak <= dmi;
                if(nrzrxct!=6) begin
                    data[6:0] <= data[7:1]; 
                    data[7] <= dmis ~^ dmi;		    // ~^/^~ is XNOR, testing bit equality
                    bitadr <= bitadr + 1; nrzon <= 0;
                end else nrzon <= 1;
                dmis <= dmi;
                if(dmis ~^ dmi) nrzrxct <= nrzrxct + 1;
                else           nrzrxct <= 0;
                if (~dmi && ~dpi) ukprdy <= 0;      // SE0: packet is finished. Mouses send length 4 reports.
            end
            if (ug==0) begin
                if(bitadr==24) ukprdy <= 1;			// ignore first 3 bytes
                if(bitadr==88) ukprdy <= 0;			// output next 8 bytes
            end
            if ((bitadr>11 & bitadr[2:0] == 3'b000) & (timing == 2)) ukpdat <= data;
            // Timing
            interval <= interval_cy ? 0 : interval + 1;
            record1 <= record;
            if (~record & record1) bank <= ~bank;
            // Connection status & WDT
            ukprdyd <= ukprdy;
            nakd <= nak;
            if (ukprdy && ~ukprdyd || inst_ready && state == S_OPCODE && inst == 4'b0010) 
                conct <= 0;     // reset watchdog on data received or START instruction
            else begin 
                if(conct[23:22]!=2'b11) conct <= conct + 1;
                else begin pc <= 0; conct <= 0; end		// !! WDT ON
            end 
        end
    end

    assign usb_dp = ug ? up : 1'bZ;
    assign usb_dm = ug ? um : 1'bZ;
    assign usb_oe = ug;
    assign sample = inst_ready & state == S_OPCODE & inst == 4'b1101 & timing == 4; // IN
    assign record = connected & ~nak;
    // The byte strobe. Two things about it were investigated and are NOT bugs -
    // recorded so they are not re-investigated (2026-08-16):
    //  * a STUFF BIT at this bit position does not double-strobe. bitadr does
    //    freeze across a stuff bit, so the condition is visited twice, but
    //    ~nrzon suppresses exactly one of the two visits: nrzon is still 0
    //    during the stuff bit (so the strobe fires there) and is set at that
    //    bit's sample (so it is suppressed for the following real bit). One
    //    strobe either way. sim/usb's `stuffdup` leg pins this with a payload
    //    whose stuffing lands exactly here.
    //  * a DEVICE AT THE EDGE OF ITS BIT-RATE TOLERANCE does not either. The
    //    `skew_*` legs run the device at +/-1.5%, the full low-speed spec
    //    allowance, and the strobe stays one-per-byte.
    assign ukpstb = ~nrzon & ukprdy & (bitadr[2:0] == 3'b100) & (timing == 2);

    // LOCAL HOOK H8 (ocbk): the byte's POSITION, derived from bitadr instead of
    // counted by the consumer.
    //
    // Upstream's wrapper counted strobes (rcvct++ per strobe), which makes the
    // capture depend on the strobe firing exactly once per byte. On the board it
    // does not: a frame arrives with a byte DUPLICATED at index 3 or 4, so every
    // later byte lands one slot late. That was confirmed with a sticky
    // signature on the LEDs - byte 6 goes non-zero, which is only reachable by
    // a one-byte-late shift, with no re-enumeration and byte 2 still clean.
    // A temporary CRC16 check passed on the board. The shipped host has no
    // CRC check. The duplicate strobe is a byte-capture fault.
    //
    // bitadr is authoritative: the strobe for payload byte i is always at
    // bitadr == 28 + 8i, so bitadr[6:3] == 3 + i. Addressing the byte by that
    // makes a duplicate strobe write the SAME slot twice - harmless - instead of
    // advancing a counter. It is immune to a lost strobe for the same reason.
    // ukprdy bounds bitadr to 28..84 here, i.e. i to 0..7.
    //
    // This is deliberately NOT a fix for whatever produces the extra strobe -
    // three candidate mechanisms were tested in sim and all three are ruled out
    // (packet corruption, a stuff bit on the strobe, the device at +/-1.5%).
    // Addressing by position removes the dependence on knowing.
    wire [3:0] ukpidx4 = bitadr[6:3] - 4'd3;
    assign ukpidx = ukpidx4[2:0];
    // LOCAL HOOK H4: dpi/dmi/ukprdyd/nakd were DECLARED HERE, after their uses
    // above. Quartus accepts that; Icarus does not ("declaration after use"), so
    // the four moved up to the other reg declarations at the head of ukp. Purely
    // a move - no logic change, and the same hook class ym2149.sv needed.
endmodule

