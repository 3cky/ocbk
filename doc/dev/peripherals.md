# Peripherals — keyboard, joysticks and the USB HID host

`src/peripheral/` minus the SMK512 storage devices ([smk512.md](smk512.md)) and
`bk_evnt.sv` ([video.md](video.md)); sound devices live in
[audio.md](audio.md).

## Keyboard

- **Keyboard (Phase 6):** `ps2_rx` → `kbd_ps2bk` (translator, all on
  `cpu_clk`) → `bk_kbd014` (the 1801ВП1-014 bus equivalent at 177660–177663,
  decode = the 037's `PIN_nBS`, netlist-contract-validated — see
  `sim/ref014/README.md` for the full pinned contract). Key facts:
  - **the 014 readme's "nEC1 = РУС/ЛАТ" label is imprecise for the BK**: the
    schematic wires nEC1 to the trigger flipped by the ЗАГЛ/СТР keys (caps),
    while РУС/ЛАТ are ordinary matrix keys emitting 016/017 — mapped here as
    CapsLock = the ЗАГЛ/СТР trigger, LCtrl = РУС, Home = ЛАТ, Insert = СУ
    (held), either Shift = НР, either Alt = АР2, **Delete = СТОП**,
    **Print Screen = screen_mode toggle** and **F12 = turbo toggle** (both
    radial control outputs like СТОП, never a matrix code, power-on-only —
    see the screen_mode note and the turbo bullet; F12 is scancode 0x07,
    single byte, and its branch is `!got_e0`-guarded because the F-key rows
    in the code table are written E0-agnostic;
    Scroll Lock is now unused — CMT tape mode moved to **DIP 4**, see the
    tape note);
  - case algebra per BkEmu (`latin ^ (caps | shift)` on letters, СУ = `&037`
    on 01xx codes); the **silicon auto-274 code group**
    {0,1,2,4,5,6,7,011,013,021} vectors to 0274 without АР2 (measured over
    the netlist matrix scan — MiSTer's arrow flags were wrong);
  - **СТОП is trap-to-4 on a BK-0010 with BASIC** (per the schematic/user):
    nothing decodes 177674/177676, the HALT entry's PC/PSW stores bus-timeout
    (`qbto`, 56..63 clocks) and the CPU traps through RAM vector 4 — the
    160002 word is never used as a vector. `qbus_mem`'s I/O decode is the
    CPU's own nSEL1/nSEL2 pins (177716/177714 only — the registers whose read
    data `ad_oe` delegates externally; everything else in the I/O page,
    177674/76 included, is undecoded and bus-times-out, exactly as a real BK);
    never "helpfully" reply there. СТОП itself is a fixed 64-cpu_clk one-shot
    on nIRQ1. **Phase 7 (BK-0011M): 177716 write bit 12 = СТОП-block**
    (1 = blocked, write-only, `stop_block` in `qbus_mem` gating the one-shot
    launch in `ocbk_top`) — MiSTer's lane rule, matching the real board's
    WR1/WR2 byte-strobe registers: only a write that strobes the HIGH byte
    (word, or the 177717 odd byte) with the bit-11 lane clear touches it;
    low-byte writes never do (BkEmu's implicit re-enable there is a rejected
    emulator artifact). bk11-only (bk10 has no latch), **DCLO-only reset**
    (the map/662 exception: RESET must not re-enable СТОП). Pinned by
    `spk_capture_tb` + `sim/bk11` section 13; that oracle also documents
    that the aborted HALT entry pushes a mid-instruction PC — the trap-4
    frame is NOT RTI-able (real СТОП handlers never return);
  - `N_KBD`/`N_IAK` = 1 (the async chip replies within the strobe cycle) and
    the 177660 **write** reply is combinational (`wr_fast`) — both pinned by
    `golden_kbd.txt`; vm1 slaves must hold read data past DIN release (the
    IAK vector capture relies on it — bus-charge physics on the real board).

## Joysticks

**CONFIRMED ON HARDWARE 2026-08-02** — a two-player game runs off both pads on
the board, which is the acceptance that matters: it exercises the inversion, the
direction remap and *both* byte lanes at once, and a wrong bit anywhere would be
immediately visible as a stuck or crossed control.

The board's **two MSX DE-9 ports** are read as the BK's joystick word at
**0177714** (the CPU's nSEL2 register — the same address the Covox and the
TurboSound decode for *writes*). `src/peripheral/bk_joystick.sv` is a pure
level translator: no bus, no state the CPU can see, no reset. Oracle:
`sim/joystick/README.md` (device) + `sim/audio`'s `spk_capture_tb` section 10
(the bus side) + `sim/smk` section 2 (the gate, below).

- **The remap is the whole error surface.** MSX DE-9 order is U,D,L,R; the BK's
  is U,R,D,L — different permutations, so a pass-through is wrong in a way that
  still "works" for UP. Pads are **active low** (a passive switch to GND against
  the pads' weak pull-ups), the BK word is **active high**:

  | DE-9 pin | MSX index | control | BK bit | BK mask |
  |---|---|---|---|---|
  | 1 | `pJoy[0]` | UP | 0 | `0o001` |
  | 2 | `pJoy[1]` | DOWN | 2 | `0o004` |
  | 3 | `pJoy[2]` | LEFT | 3 | `0o010` |
  | 4 | `pJoy[3]` | RIGHT | 1 | `0o002` |
  | 6 | `pJoy[4]` | TRIGGER A | 5 | `0o040` |
  | 7 | `pJoy[5]` | TRIGGER B | 6 | `0o100` |

  Reference: BkEmu's `PeripheralPort.read()` (returns the state verbatim, **no**
  inversion — unlike the write-side devices, which each do their own `~value`)
  and `JoystickManager`'s masks. Pins: `pJoyA` = PIN_1/3/5/7/2/4, `pJoyB` =
  PIN_8/12/14/16/11/13, all with `WEAK_PULL_UP_RESISTOR` + `PCI_IO` (the 5 V
  clamp) — esemsx3's exact treatment.
- **DE-9 pin 8 (`pStrA`/`pStrB`, PIN_6/PIN_15) is driven LOW, constantly.**
  On the MSX it is a PSG output (R15 bit 4 = port A, bit 5 = port B), and some
  original MSX joysticks connect the common of their switches to **pin 8, not
  to pin 9 (GND)** — they operate only because the host holds pin 8 low. Until
  2026-09 these pins were left reserved-tristated, so on such a pad the common
  floated and no press was ever seen, while every GND-common pad worked. The
  MSX PSG resets R15 to 0, and esemsx3 drives `stra <= regb(4)` push-pull
  (`psg.vhd`), so pin 8 is low on the real machine and on esemsx3 alike. ocbk
  ties it to a constant 0 (4 mA, `PCI_IO`, no pull-up): no BK software can
  drive pin 8, so there is no register and no DIP. The constant is safe for
  every other DE-9 device class — a GND-common MSX pad leaves pin 8 open, and
  Atari/Sega/Amiga pads put GND on pin 8 themselves. It is a pad-only output
  with no internal fanout, so no oracle sees it (no testbench instantiates
  `ocbk_top`); the board is the acceptance. **CONFIRMED ON HARDWARE
  2026-09-11** — a pin-8-common MSX joystick that was dead before now works.
- **Joystick 2 is the UPPER byte**, same layout shifted by 8. BkEmu models one
  joystick and leaves `[15:8]` at 0, so nothing in the reference pins the high
  byte — but **real two-player BK software does read it**, which is what the
  2026-08-02 hardware run demonstrated, and that is the authority here rather
  than the emulator's single-pad model. The cost is explicit and worth knowing:
  software reading 0177714 **word-wide** (`TST`, not `TSTB`) sees player 2 as
  well as player 1.
- **START (bit 4) and SELECT (bit 7) are tied 0** — a DE-9 digital pad has no
  source for them. Deliberately *not* an A+B chord (a heuristic; the standing
  answer to those here is a hard user-selected mode, never a guess) and *not*
  PS/2 keys OR-ed in (phantom presses during ordinary typing).
- **The `!sel2_n` gate on the merge is load-bearing.** The read is a leg of
  `qbus_mem`'s `io_word`, and `io_word` is `rd_romio`, which is OR-ed into
  `rdata` at *every* reply point — including the SMK I/O-page overlay merge for
  the whole 0177600–0177777 page and the `sel_ide`/`sel_fdd` replies. An ungated
  else-leg leaks joystick bits into SMK BIOS and IDE task-file reads. This is
  the one fact a future editor will get wrong; `sim/smk` section 2 exists to
  catch it (0177714 = BIOS | joystick, 0177776 = BIOS **alone**).
- **The merge did not touch the reply/OE cone**, which is why it closed the
  deferred item cheaply: `sel_io` already replied at 0177714 in **both**
  directions, so `selected`, the `wcnt` load, `drive_data`, `ad_oe` and
  `mem_ready` are all unchanged. With the sticks idle the word is 0 — exactly
  what the address read before — so every timing golden stayed byte-identical.
- **No debounce.** The MSX PSG debounces nothing, BkEmu returns the state
  verbatim, and the BK's 0177714 is a passive buffer — there is no debouncing
  element in the real path. Games poll at frame rate and take a snapshot, so a
  bouncing contact costs at most one frame, as on real hardware. The two flops
  are a **metastability synchroniser** on `cpu_clk_n` (the clock `qbus_mem`'s
  read FSM runs on — the `tape_in` resync precedent in `ocbk_top`), not a
  debouncer.
- **No reset.** BkEmu's reset-to-0 is an artifact of a model that holds state;
  the hardware path is a buffer with no reset pin. Zeroing the sync chain is
  invisible (it reloads on the next edge) and would cost a 24-flop reset cone.
  Same class as the never-reset 0177714 write latch — one step further, since a
  joystick has no latch at all. The power-on word is pinned by the sync chain's
  declaration-time initial values, which is also what makes an **unplugged
  connector** read 0.
- **No enable DIP**, deliberately: with nothing plugged in the ports read 0, so
  there is nothing to disable. `pDip[6]` is the recorded escape hatch if
  hardware bring-up ever finds a conflict (see [open-items.md](open-items.md)).

## USB HID host

`src/peripheral/usb_hid_host.v` + `usb_hid_host_rom.v` (vendored from
[nand2mario/usb_hid_host](https://github.com/nand2mario/usb_hid_host)), a
CPU-less **low-speed** USB host: a 16-instruction microcode engine (`ukp`) plus a
668×4 microcode ROM in one M4K, classifying the device from
`bInterfaceClass/SubClass/Protocol` and exposing keyboard, mouse and gamepad
report fields. Oracle: `sim/usb/README.md`.

**CONFIRMED ON HARDWARE 2026-08-05** — a USB keyboard enumerates as `typ`=1 and
a mouse as `typ`=2 on the OneChipBook's side USB-A port. **Hook F1
(`SET_PROTOCOL`) CONFIRMED ON HARDWARE 2026-08-06** — the four mice below all
report correctly with it; before it, three of four were wrong in three different
ways.

- **The port was already wired as a real host**, it just never had firmware:
  D− on **PIN_238** (esemsx3's `pUsbN2`), D+ on **PIN_239** (`pUsbP2`), **10 kΩ
  pull-downs**, **33 Ω series resistors**, VBUS on +5 V. The other pair
  (PIN_236/237) has no connector on this board, so there is **one port** and
  therefore one device at a time — the core has no hub support.
  10 kΩ is outside the spec's 14.25–24.8 kΩ but harmless: against a device's
  1.5 kΩ pull-up, D− idles at ≈2.87 V (2.61 V worst case), far above LVTTL V<sub>IH</sub>.
- **These two pins must NOT get the `.qsf`'s usual weak pull-up** — the one place
  the convention is wrong, and the `.qsf` says so inline. The internal ~25 kΩ
  against the board's 10 kΩ idles the pin at ≈0.94 V, above LVTTL's 0.8 V
  V<sub>IL</sub> max, so an empty port would read indeterminate instead of the
  SE0 the core's connect detect and watchdog need.
- **Its own 12.08 MHz clock (`usb_clk`), not the same-rate `dot_ena` enable.**
  Measured standalone on this part, the core's **Fmax is 79.4 MHz** — as a
  clock-enabled block in `sys_clk` it would inject a −2.25 ns path into the
  96.65 MHz domain. In its own domain it closes with ~63 ns of slack, i.e. the
  USB core contributes nothing to the fast-domain critical path; its cost is
  placement pressure only (+261 LE, 71 % → 73 %, sys_clk +0.254 → +0.161).
  `usb_clk_r` is a toggle register in `cpu_clkgen` off the existing `divc`, so
  the SDC needs one `create_generated_clock` and **no exception** — one counter,
  one reset, edges coincident with `cpu_clk` every 8 (/16, /32) or 24 (/24)
  sys_clk. It takes a global line (it landed on GCLK3, displacing `dclo_n`'s
  promotion), and the design is now at 8/8 globals.
- **Reset is `vid_rst_n`, power-on only** — the audio/video precedent. A warm
  reset must not drop the USB link and force re-enumeration; hot-plug is the
  core's own watchdog.
- **LOW-SPEED ONLY, and that is a device-availability limitation, not a detail.**
  A low-speed device announces itself with a 1.5 kΩ pull-up on **D−**, a
  full-speed one pulls up **D+**, and this core only ever watches D−: a
  full-speed device is not misclassified but **invisible** (`connected` never
  asserts). Measured — a Sony pad (**054c:0cda**) does not appear at all, while
  keyboards and mice enumerate normally. Full-speed support is not a
  reparameterisation: 48 MHz sampling would fit under the 79 MHz Fmax, but every
  timing constant and the microcode assume 1.5 Mb/s.

  **This gated the gamepad consumer until a low-speed pad was found.** It has
  been: `081f:e401` enumerates at low speed and drives the joystick word — see
  the USB gamepad section below. The limitation still stands for *other* pads,
  and it is the first thing to check when one does not work: if `dev_connected`
  never asserts, the pad is full speed and nothing downstream is at fault.
- **The microcode is fully hard-coded** — every token and DATA0 packet is a
  literal byte string with a pre-computed CRC5/CRC16. The host never computes or
  checks a CRC. Its enumeration is: wait for the D− pull-up → 200 ms → bus reset
  → GET_DESCRIPTOR (configuration, wLength 24) drained by three IN(0,0)+ACK pairs
  which `save` the class/subclass/protocol bytes → bus reset → SET_ADDRESS(1) →
  SET_CONFIGURATION(1) → **SET_PROTOCOL(boot)** → then IN(1,1) interrupt polls
  every ~10 ms.
- **The microcode source is in-tree and the image is ours** —
  `mem/usb_hid_host_rom.s` assembled by `mem/gen_usb_rom.py` (both vendored from
  upstream's `src/firmware/`, the assembler adapted to take paths) into
  `mem/usb_hid_host_rom.hex`, with a Makefile rule. Assembling upstream's
  unmodified `ukp.s` with that script reproduces the previously vendored image
  byte for byte, so hook F1 below is the only difference. **The memory depth in
  `usb_hid_host_rom.v` must equal the nibble count the script prints** (668
  now, 1024 = one M4K is the ceiling).
- **MICROCODE HOOK F1 — SET_PROTOCOL(boot), and why it is not optional.** The
  wrapper decodes a mouse report at boot-protocol offsets (byte 0 buttons, 1 dx,
  2 dy), but HID 1.11 §7.2.6 says a device powers up in **report** protocol,
  sending whatever its report descriptor declares. Only the plainest mice match
  boot layout by accident. Measured on the board, all three `bInterfaceSubClass
  1`:

  | device | endpoint | report-protocol layout | symptom |
  |---|---|---|---|
  | `093a:2510` | 4 bytes | `[btn, X, Y, wheel]` | worked |
  | `046d:c05b` | 6 bytes | packed **12-bit** axes | X worked, **Y dead** |
  | `0000:3825` | 6 bytes | **Report ID** prefix | КН1 **stuck on**, both axes dead |

  Keyboards hid the problem because their descriptors nearly always *do* match
  boot layout. The same fix, with the byte-identical CRC16, is upstream in the
  m1nl fork (commit `64d83ce`).
- **`10c4:0005` does not change its report layout in boot protocol (measured
  2026-09-25).** Both it and the working `0000:3825` are low-speed HID boot
  mice on endpoint 1. On a Linux host, both ACK `SET_PROTOCOL(0)` and return 0
  from `GET_PROTOCOL`. The working mouse then sends three-byte boot reports
  `[buttons, X8, Y8]`. The `10c4:0005` mouse still sends six bytes:
  `[buttons, X16_lo, X16_hi, Y16_lo, Y16_hi, wheel]`, exactly the layout of its
  report descriptor (five buttons, signed 16-bit X/Y). Captured while moving:
  `00 04 00 ff ff 00` means X = +4, Y = -1. The wrapper's fixed boot offsets
  take byte 1 as X and byte 2 as Y, so they read +4 and 0. Horizontal movement
  works while vertical movement is lost; negative X can also leak into vertical
  movement because its high byte is `ff`. The working `0000:3825` advertises a
  different report layout (Report ID, packed 12-bit axes) but sends the boot
  layout after the switch. The `10c4:0005` device's boot-protocol response
  is therefore false advertising: its **third byte is X's high byte, not Y**.
  The six-byte length alone is not a violation. HID 1.11 Appendix B permits up
  to eight bytes in a boot mouse report, but requires the first three to keep
  the boot layout. A host-side control transfer proves only that the request
  was accepted; it cannot prove
  the FPGA's transaction completed on this mouse. Supporting it in ocbk would
  need a device-specific decode or a general report-descriptor parser.
- **F1's status stage is unrolled, three attempts, never a `bnak` loop.** `nak`
  is set by *any* handshake PID: it samples the first PID bit, which is 0 for
  ACK/NAK/STALL and 1 for DATA0/DATA1, so the host cannot tell a STALL from a
  NAK. A non-boot device STALLs this request — it is a boot-device request and
  the microcode cannot branch on the saved class triple — and an unbounded retry
  would spin until the ~1.4 s watchdog reset `pc`, re-enumerating for ever. A
  counted loop is impossible because `rcvdt` clobbers `W`. `sim/usb`'s
  `stallproto` leg pins the survival; `setproto` pins the fix itself.
- **CRC16 VALIDATION WAS BUILT, THEN REMOVED — and the reasoning is worth
  keeping.** This host checks no CRC in either direction: every token it sends
  carries one baked into the microcode, and everything it receives is taken on
  trust. When the gamepad misbehaved on the board and not on a PC, that looked
  like the obvious cause, so a receive-side CRC16 was written (LFSR over the
  destuffed bits from `bitadr` 16 through the CRC field, residual `0x800D`,
  derived from `sim/usb`'s own generator, length-independent). **It worked and
  changed nothing**: the board still misbehaved, which is itself the proof that
  the bit stream was never corrupt — the fault was entirely capture-side
  (hook H8). It was removed rather than kept, because at 76 % LE it cost ~22 LE
  and directly caused two STA chases, and it had never been shown to catch
  anything. The full implementation is in git; see
  [open-items.md](open-items.md) for the escalation if real corruption ever
  turns up.
- **Vendored hooks and two deliberate non-fixes** (the single-flop pad sample,
  the `ug <= 9` typo) are enumerated in the file header — read it before a
  re-sync. The single-flop sample remains a suspect for the duplicate byte
  strobe. H8 makes a duplicate strobe harmless by addressing each byte by
  position. A change to the pad sample would shift bit timing by 1/8 of a bit
  and risk enumeration for every device.

## Марсианка mouse

`src/peripheral/bk_mouse.sv` — a USB HID mouse presented as the BK's **УВК-01
«Марсианка»** on **0177714**. The first consumer of the USB host. Oracle:
`sim/mouse/README.md`.

**CONFIRMED ON HARDWARE 2026-08-06** — four different USB mice drive real
Марсианка-aware software correctly, **with both parameters left at their
defaults**. That settles the two items this module shipped as unproven:
`RST_BIT = 3` (the СБРОС bit, which the УВК-01 sheets do not carry — GID's value
was the only evidence, and a board run is now the second) and `STEP_SHIFT = 3`
(the encoder-resolution divide, which wanted a calibration and did not need one:
the boot-protocol report rate is the same for every mouse, so one value suits
all four).

**This is the one subsystem where BkEmu has nothing and GID is not the
authority.** BkEmu does not implement the mouse; GID's is the only software
implementation and its own docs disavow it (*«Работает отвратительно»*). The
contract is therefore derived from the **УВК-01 schematic sheets** — two axes ×
two phases of АЛ107Б/ФД-265 optopairs, each sliced by a К561ЛП2 XOR (1.5 MΩ
feedback = hysteresis) clocking one half of a К561ТМ2, two flip-flops per axis,
`Q`/`/Q` buffered by a К561ПУ4 (six channels = four `Q` + two `/Q`) and
cross-combined by four КМ133ЛА15 NANDs. Sheet 2's connector table is the pinout:
`1 = вверх`, `2 = вправо`, `3 = вниз`, `4 = влево`, `5/6 = КН1/КН2`,
**`9 = СБРОС`**, `10 = +5В`, `7,8 = Общ.`

- **Read word** = the joystick layout, so it needs no new bus path at all:
  bit 0 UP, 1 RIGHT, 2 DOWN, 3 LEFT, 5 = КН1, 6 = КН2. `mouse_word` is OR-ed into
  `joy_word` **at the top level**, so `qbus_mem` is untouched and every one of its
  goldens stays byte-identical — the same trick that made the joystick cheap.
- **Two GID behaviours are rejected as emulator artifacts**, and the oracle
  asserts the opposite of both. There is **no arming**: the NAND outputs sit on
  the connector unconditionally, so nothing gates a read. And **СБРОС is a LEVEL**,
  not an edge — pin 9 wires straight to the ТМ2 `R` inputs with `S` grounded, so
  while it is asserted the latches are *held* cleared and movement is lost rather
  than queued. (GID clears on a wall-clock timer that is 10 ms at one call site
  and 40 ms at another, which is what first suggested it was not real.)
- **Polarity, and why the default is safe.** The 0177714 output port is
  physically inverted (the same `~port_data` the Covox and TurboSound apply) and
  СБРОС is active high at the ТМ2, so the latches are held cleared while the
  program's bit 3 is **0**. `port_data` powers up at 0 and MONITOR's lone
  `CLR @#177714` writes 0 — so a machine that never drives the mouse holds it in
  reset and reads no movement.
- **`STEP` models the encoder's resolution, and it is the one real constant.** The
  sticky bits are binary, so pointer speed is set by the software's poll rate, not
  by how fast the mouse moves — except through how often a poll sees any movement,
  which is the encoder resolution. A Марсианка is coarse (~100 dpi) and a modern
  optical mouse reports 8–16× more counts, so the deltas are divided down.
  `STEP_SHIFT = 3` is a starting point wanting a board calibration.
  **Only the sub-step remainder carries** — an early version kept a multi-step
  backlog and a single flick then re-latched for eight polls, surfacing as a
  phantom DOWN on X-only motion. See the oracle README.
- **Gated on `typ == 2`** (a USB mouse is enumerated), decoded *before* the
  synchroniser because `typ` is two bits and 1→2 flips both. With a pad, a
  keyboard or an empty port it contributes 0, so the DE-9 pads behave exactly as
  before; a DE-9 pad on port B and a USB mouse work at once.
- **A new mouse must send a report before it contributes a word.** Disconnect
  clears the old buttons, sticky directions and fractional movement. Reports
  from a keyboard or gamepad do not change the mouse payload toggle. Without
  this rule, the old mouse's word reappeared on reconnect before the new mouse
  sent its first report. `sim/mouse`'s `reconnect` leg pins the sequence. The
  2026-09-25 build uses 9,211 LE and has sys_clk setup +0.275 ns, TNS 0.
  **Hardware-confirmed 2026-09-25:** the mouse reconnected after detachment
  and reattachment.
- **Covox interlock**, at the top level: a poll loop pulses СБРОС, which is
  exactly the "port is being modulated" condition the Covox arms on, so
  `mouse_active` joins `psg_act` (named for TurboSound, but its role is "another
  0177714 owner is active"). GID's docs record the same conflict from the other
  side — *«Autodetect AY/COVOX … не работает с Менестрелем и мышью»*.
- **Which write bit is СБРОС is not proven.** The sheets give pin 9 but not the
  cable's mapping onto the port's output bits; bit 3 is GID's and the only
  evidence. It is the `RST_BIT` parameter.

## USB gamepad

**CONFIRMED ON HARDWARE 2026-08-16** — all controls read correctly on the board:
the four directions, all four face buttons, both shoulder triggers, START and
SELECT. That acceptance took four board rounds; the two defects it found are
below, and both were things no amount of desk analysis had produced.

`src/peripheral/bk_gamepad.sv` — a USB HID pad as the BK's joystick word on
**0177714**. The USB twin of `bk_joystick`: a pure level translator, no bus, no
state the CPU can see. Oracle: `sim/gamepad/README.md`; the report decode is
`sim/usb`'s, legs `pad` and `pad_real`.

```
bit 0 = UP      <- game_u          bit 4 = START   <- game_sta
bit 1 = RIGHT   <- game_r          bit 5 = A       <- game_a | game_x | game_tr
bit 2 = DOWN    <- game_d          bit 6 = B       <- game_b | game_y | game_tl
bit 3 = LEFT    <- game_l          bit 7 = SELECT  <- game_sel
bits 15:8 = 0 (always)
```

- **Player 1, low byte, always.** One USB-A port ⇒ one device ⇒ one player, the
  same argument as the mouse's read word. `pad_word` is OR-ed into `joy_word` at
  the **top level** exactly as `mouse_word` is, so `qbus_mem` is untouched and
  every timing golden stays byte-identical. A USB pad and a DE-9 pad on port B
  give two players; a USB pad and a DE-9 pad on port A collide, which is
  unavoidable — on a real BK it is the same connector.
- **Six buttons fold onto two.** X and the RIGHT shoulder trigger join A; Y and
  the LEFT trigger join B. On a two-button machine everything a thumb lands on
  should fire. **START and SELECT are real here** — a DE-9 pad has no source for
  bits 4 and 7 (`bk_joystick` ties them 0), so a USB pad is the only thing in the
  design that reaches the full `0o377`.
- **HOOK H9 — the shoulder triggers.** Byte 6 carries them in its **low two
  bits**, which upstream ignores entirely: it reads only `[5:4]` for
  START/SELECT. Measured on the reference pad, with the rest of the frame
  unchanged: **L = byte 6 `0x01`, R = `0x02`**. They share the byte with
  START/SELECT, so `sim/usb`'s `pad_real` drives `0x33` (all four at once) to pin
  that they do not disturb each other.
- **Mutually exclusive with the mouse by construction.** The host reports one
  `typ`; `bk_mouse` gates on 2 and `bk_gamepad` on 3, so at most one of the two
  words is ever non-zero. Both directions are pinned — `sim/gamepad` section 2
  and `sim/mouse`'s `gate` leg.
- **No Covox interlock, deliberately.** `cx_mouse_mute` exists because a
  Марсианка program *writes* 0177714 (the СБРОС strobe on bit 3), which is
  exactly the "port is being modulated" condition `bk_covox` arms on. A gamepad
  is **read-only** on that port and never arms it.
- **An arming flop, not just the `typ` gate.** The host clears `typ` on
  disconnect but **not** the `game_*` levels — only the power-up `initial`
  (hook H5) ever zeroes them, so they hold the last report's values
  indefinitely. Without the flop a re-plugged pad would present the previous
  session's buttons for up to a poll interval. Nothing is exposed until a report
  has arrived for *this* pad.
- **Whole frames only — this module's half of the board bug of 2026-08-16.**
  `game_*` are levels only *between* reports; while one is arriving the wrapper
  rewrites them byte by byte as `rcvct` walks 0→7 (directions at bytes 0/1/3/4,
  face buttons at 5, START/SELECT at 6), spanning ~43 µs ≈ 170 `cpu_clk_n`
  cycles. Sampling them combinationally let the BK read half-decoded frames. The
  payload is now latched strictly at the report pulse. The wrapper's level
  outputs change while a frame arrives. Latching at the pulse prevents a BK
  read from seeing those partial values. The host does not check the CRC.
- **The other half was a DUPLICATED BYTE in the capture — hook H8, and this is
  the one that was actually wrong.** With nothing pressed, BK bit 6 flickered on
  the board and not on a PC. Every code observed is reproduced *exactly* by
  shifting the frame one byte late from index 3 or 4:

  | held | clean | with the duplicate | observed |
  |---|---|---|---|
  | idle | `0` | `0100` | flickers `0100` |
  | A | `040` | `0120` | `040`/`0120` |
  | RIGHT | `002` | `0102` | `002`/`0102` |
  | B, Y | `0100` | `0100` | steady — the duplicate decodes the same |
  | X | `040` | — | steady |

  **Confirmed on the board**, not inferred: a sticky LED signature of "which
  report bytes were non-zero" lit byte 6, which a one-byte-late shift is the
  only way to reach, with byte 2 clean and no re-enumeration.

  The cause is that upstream's wrapper **counted strobes** (`rcvct++` per byte
  strobe), so the capture depends on the strobe firing exactly once per byte.
  `bitadr` already knows which byte it is — the strobe for payload byte *i* is
  always at `bitadr == 28 + 8i` — so bytes are now addressed by **position**:
  `ukpidx = bitadr[6:3] - 3`. A duplicate strobe then writes the same slot twice
  (harmless) instead of advancing a counter, and a *lost* strobe is re-written by
  the next one. Oracle: `sim/usb`'s `dupstrobe` leg, mutation `U23`.
- **What produces the extra strobe is still not known, and H8 does not depend on
  knowing.** Three candidate mechanisms were each tested and ruled out: packet
  corruption (the `crc` leg — and CRC16 passes on the board, so the bit stream is
  genuinely fine), a bit-stuff landing on the strobe (`stuffdup` — `~nrzon`
  suppresses exactly one of the two visits), and the device at either edge of its
  ±1.5 % bit-rate tolerance (`skew`). Addressing by position removes the
  dependence on the answer. If it is ever wanted, the remaining suspect is the
  documented single-flop pad sample interacting with `timing`'s resync.
- **A two-frame agreement filter was tried and was the WRONG LAYER.** The board
  disproved it: the fault is **data-dependent** — it tracks which button is held —
  so consecutive frames agree on the same wrong value and the filter only thinned
  the symptom. It is gone, along with the ~10 ms it added to every press and
  release. **Recorded because it is a general trap**: a repeat-agreement filter is
  only valid against *independent* errors, and "it got better" is not evidence
  that a fix was right.
- **The mouse needed no change for the duplicate-strobe fault.** On the
  *latching* half it was never exposed: `bk_mouse` captures
  `pl_dx`/`pl_dy`/`pl_btn` at the report pulse, because `mouse_dx/dy` self-clear
  the cycle after the pulse and require this timing.
  A gamepad's outputs are levels with no such forcing function, which is exactly
  how the bug got in. H8 fixes the byte capture for both consumers. A
  per-consumer agreement filter would need two copies and would reject valid
  mouse movement, because deltas are **relative** and can differ every frame.

  Why it surfaced on the pad first is **exposure rate**: a gamepad sends a full
  8-byte report on every poll, ~100 packets per second even sitting idle, while a
  mouse at rest sends few or none and its boot report is shorter (`ukprdy` drops
  early on SE0 for a 4-byte report). Four mice were hardware-confirmed without a
  phantom click being seen — which is not evidence the exposure was absent, only
  that it was rare and would have shown up *while moving*, where a stray click is
  easy to misattribute.
- **A 2-FF sync per payload bit, no toggle handshake.** Once latched the payload
  moves only at the ~10 ms poll rate, so it is genuinely quasi-static and a plain
  sync carries it; the mouse needs a handshake only because `mouse_dx/dy`
  self-clear the cycle after `report`. Bit skew across the crossing is accepted,
  as it is in `bk_joystick`: a torn read is one in tens of thousands and the next
  read is correct.

### The reference pad, measured

**`081f:e401`, "USB gamepad"** — low speed, HID class 3 / subclass 0 /
protocol 0, one 8-byte interrupt IN endpoint, `bInterval` 10. Subclass ≠ 1 is
what puts it on the `typ = 3` branch, and being a non-boot interface it **STALLs
`SET_PROTOCOL`** — which is why hook F1's unrolled status stage matters here too.

Captured with `usbhid-dump -d 081f:e401 -es` **before any RTL was written**,
because the wrapper has no report-descriptor parser and its gamepad table is
explicitly a guess:

```
        b0 b1 b2 b3 b4 b5 b6 b7
idle:   7F 7F 00 80 80 0F 00 00      byte 0 = X: 00 left, 7F centre, FF right
UP:     7F 00 00 80 80 0F 00 00      byte 1 = Y: 00 up,   7F centre, FF down
DOWN:   7F FF 00 80 80 0F 00 00      byte 5 [7:4] = Y,B,A,X
LEFT:   00 7F 00 80 80 0F 00 00      byte 6 [5:4] = START,SELECT, [1:0] = R,L
RIGHT:  FF 7F 00 80 80 0F 00 00      bytes 2,3,4,7 constant
SELECT: 7F 7F 00 80 80 0F 10 00
START:  7F 7F 00 80 80 0F 20 00
X:      7F 7F 00 80 80 1F 00 00
Y:      7F 7F 00 80 80 8F 00 00
A:      7F 7F 00 80 80 2F 00 00
B:      7F 7F 00 80 80 4F 00 00
L trig: 7F 7F 00 80 80 0F 01 00      byte 6 [1:0] = R,L  (hook H9)
R trig: 7F 7F 00 80 80 0F 02 00
```

**The stock decode matches this pad exactly — no hook was needed.** That is luck,
not design, and the three near-misses are worth recording because a different pad
will hit them:

| property | measured | the trap |
|---|---|---|
| byte 0 rest / swing | `0x7f` / `0x00`,`0xff` | the wrapper discards the **whole report** when `byte0[1:0] == 2'b10`. A pad resting at `0x7e` or `0x82` would look **dead**. |
| D-pad location | on the axes; byte 5's low nibble is a constant `0x0f` | the wrapper has **no hat decode at all**. A hat-only pad would have no directions. |
| bytes 3, 4 | constant `0x80` | `0x80[7:6]` is `2'b10`, the one value firing **neither** threshold branch. At `0x00` they would force a permanent LEFT+UP. |

If a second pad type needs a different layout, the fix belongs in
`usb_hid_host.v`'s decode as a new local hook (the H1–H6 / F1 idiom), with its
own captured `sim/usb` leg — not in `bk_gamepad`, which is a bit-order
translator and nothing more. The m1nl fork's VID/PID gamepad tables are the
escape hatch if it ever needs to be per-device; see
[open-items.md](open-items.md).

## Cartridge slot

**Moved to [mpi.md](mpi.md).** The cartridge slot is the seam for the BK's МПИ
expansion bus, and that file now carries the whole subject: the XT3 connector
traced pin-by-pin from `doc/bk0011m.sch`, the FPGA pin assignment, the RPLY /
D8:B topology, the D11 input-synchroniser rule, the termination values and the
defect list for `src/bus/qbus_slot.sv`.

The bridge is live: `ocbk_top` instantiates `qbus_slot` with `SLOT_ENABLE=1`
and connects its physical ports. DIP 7 disables the slot; DIP 8 enables the
internal SMK512 emulation and disables the slot.
