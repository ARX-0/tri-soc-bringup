# FPGA sessions

Menu 1 (debug), 2 (sanity tests) and 4 (debug evidence) all start the same way. This page explains each step,
where the logs go, and the special cases.

- [Start-up](#start-up)
- [Debug session (menu 1)](#debug-session-menu-1)
- [Sanity session (menu 2)](#sanity-session-menu-2)
- [Stopping](#stopping)
- [Logs](#logs)
- [Single-core (C-Class only) bitstreams](#single-core-c-class-only-bitstreams)
- [Debug evidence (menu 4)](#debug-evidence-menu-4)
- [Several FPGA PCs](#several-fpga-pcs)

## Start-up

1. **Profile.** Pick one of `local/profiles/*.mc` (`n` new, `e<N>` edit, `d<N>` delete). It holds the log folder,
   test pack, tests file, UART ports and baud, and which cores the bitstream has. Template:
   [examples/profile.mc.example](../examples/profile.mc.example).
2. **FPGA PC.** `user@ip`, or blank for this PC, then the ssh password. One ssh master connection is opened and
   reused by every pane, so you type the password once. First contact with a new FPGA PC trusts its host key
   (`StrictHostKeyChecking=accept-new`).
3. **sudo.** OpenOCD, the UART readers and the cleanup need root on the FPGA PC. Passwordless sudo is detected and
   nothing is asked. Otherwise you can reuse the login password or type another; it is verified before anything
   starts. The password is kept only in RAM on the FPGA PC (`/dev/shm/bringup-fpga-<you>/`, mode 700) for the panes'
   `sudo -A`, and deleted at exit.
4. **Tools.** The OpenOCD binary, its config and GDB are searched on the FPGA PC the first time and saved per FPGA PC
   in `local/hosts/<user@host>.conf`. Optional: an environment script sourced in every pane, and a mount command for
   shared tools. A PASS/FAIL table follows.
5. **Start-up cleanup.** A stale OpenOCD, UART relay or gtkterm (yours or anyone's) would hold the JTAG adapter or
   answer on port 3333 instead of the new OpenOCD. bringup **lists** every process that holds the J-Link
   (USB `1366:`), an FTDI adapter (OpenOCD only), the ports 3333/3334/4444/6666 or `/dev/ttyUSB*`/`ttyACM*`, with
   its user, and **asks** before stopping them. On a shared FPGA PC some may be colleagues' sessions.
   - `--yes` / `BRINGUP_YES=1`: stop them without asking (unattended runs).
   - `BRINGUP_NO_CLEAN=1`: skip the cleanup.
   - A program other than OpenOCD holding the FTDI adapter (usually Vivado's `hw_server` after programming) is never
     stopped: bringup names it and you close Vivado's Hardware Manager (or `pkill hw_server`).
6. **OpenOCD start check.** A session counts as up only when **this** session's `openocd.log` says the GDB ports are
   listening, no fatal error appears for a few seconds, and the process is still alive. Failures such as
   `LIBUSB_ERROR_BUSY`, `No J-Link device found` or `Unable to halt` show up as `OPENOCD: failed - <reason>` in the
   tmux status line and `status.log`. No script can wake a hung hart: reset or re-program the FPGA.

## Debug session (menu 1)

tmux session `fpga_bringup`, window `status`: OpenOCD on top, `GDB I-Class :3333` and `GDB C-Class :3334` below.
Each GDB writes its own clean transcript.

One gtkterm window per UART opens on the FPGA PC (X forwarded):

- With `socat` on the FPGA PC and ports in the profile, gtkterm opens on a logging relay with port and baud preset,
  and everything is saved automatically as `uart0.log` / `uart1.log`.
- Without `socat`, set port and baud in gtkterm yourself and save by hand (*File > Save raw file*) to the path the
  script prints. `quit` warns you if the files are missing.
- A shared UART (`UART_MODE=single`) gets one relay and one window.

Detach with `Ctrl-b d`; a `bringup>` prompt takes over (`quit`, `attach`, `status`, `logs`). Closing the terminal while
detached leaves everything running.

## Sanity session (menu 2)

Same session without gtkterm. A second tmux window `sanity` holds the test menu (left) and the live UARTs (right).

**UART setup**, asked at start:

1. **AUTO**: every serial port is read at every baud (the profile's first, then 115200, 230400, 460800, 921600,
   57600, 9600) while each core runs its beacon ELF alone for `SCAN_WIN` s. The port with readable text is that core's
   UART. No UART TX register is written, so a missing UART cannot hang a core. Result: `sanity/uart_scan.txt`, saved
   to the profile. If both cores print on one port, the profile is switched to `UART_MODE=single`.
2. **manual**: pick UART0, UART1 and baud.
3. **saved**: as in the profile (default once the ports are confirmed).

**Port check** (once, then remembered; `p` re-runs it): GDB writes `Port check: Hello World , Hart Id = N` byte by
byte into each core's UART TX register (`UART0_TX` / `UART1_TX` in the profile; `none` skips a core). The capture that
shows the text is that core's UART; swapped ports are fixed automatically. An address that answers
`Cannot access memory` is set to `none` in the profile.

**Menu keys:** numbers tick/untick, `a` run all, `r`/Enter run ticked, `n` untick all, `p` port check, `u` AUTO
search, `x` exit. During a test: `s` stops the test, `q` stops the run. Do not type in the GDB panes while tests run.

**Long stress runs:** the tool asks for minutes per stress test (`0` = until you press `s`). Every minute a progress
line shows elapsed time and pass/fail line counts; every 5 minutes the new UART text is copied to
`sanity/<test>_uart0_live.log` on your PC, so a lost ssh link loses at most 5 minutes (the test is then ERROR).
Keep the PC awake and stay logged in; switching desktop user is fine. Every way of stopping (`s`, `q`, `Ctrl-b Q`)
still judges and saves the run.

If the sanity menu cannot start (no test pack, OpenOCD failed, ...), the reason is in `status.log`
(`SANITY: could not start - ...`); OpenOCD and GDB keep running, so fix it and run `./bringup.sh sanity`.

## Stopping

`Ctrl-b Q` in tmux, `x` in the sanity menu, `quit` at the `bringup>` prompt, or `./bringup.sh stop`. The stop:

1. waits up to 30 s for a running sanity test to record its verdict,
2. copies the logs from the FPGA PC into the session folder and writes `SUMMARY.txt`,
3. closes gtkterm, relays and captures, deletes the run's folder and the sudo password on the FPGA PC,
4. ends tmux and the ssh connection.

## Logs

`<log folder>/fpga_session/<YYYYmmdd-HHMMSS>/` (`latest` points at the newest; the newest 30 are kept):

| File | Content |
|---|---|
| `SUMMARY.txt` | what was recorded, with sizes |
| `status.log` | timestamped steps: `SESSION`, `CLEAN`, `OPENOCD`, `SANITY`, `STRESS`, ... |
| `openocd.log` | OpenOCD pane |
| `gdb_cpu0.log`, `gdb_cpu1.log` | GDB panes (screen record) |
| `gdb_cpu0_clean.log`, `gdb_cpu1_clean.log` | GDB's own transcript: commands and output only |
| `uart0.log`, `uart1.log` | everything each UART printed |
| `sanity/report.txt` | one section per run, one line per test |
| `sanity/<id>_uart*.log` | UART text of FAIL / ERROR tests |
| `sanity/uart_scan.txt` | AUTO search table |

## Single-core (C-Class only) bitstreams

Set `CORES=c` in the profile.

- **OpenOCD config:** bringup reads `FPGA_OPENOCD_CFG` and writes a one-target copy to the session (it keeps the
  second `target create`, drops the first, forces `gdb_port 3334`; saved as `ocd_ccore.cfg`). The original is never
  changed. A config without exactly two targets stops the run: make a single-core config and point the host conf at it.
- **Hart probe:** `CORE_ID=auto` tries `-coreid 0`, then `1`, with a short OpenOCD run, and saves the one that halts
  (`ocd_probe0.log`, `ocd_probe1.log`).
- **Tests:** one GDB pane, no port check, AUTO uses the C-Class beacon only, core-0 ELFs are ignored.
- **Wrong profile:** if a `CORES=both` profile meets a one-core bitstream (both GDB ports reach the same `mhartid`),
  the session switches to C-only and records `setup WARN ... ONE core`; the profile is left unchanged.

## Debug evidence (menu 4)

For a core that will not halt, when the RTL designer needs proof. It logs in and cleans up like the other modes but
starts no GDB panes.

1. The images come from the profile: `EV_IMG_TEST` (under test) and optionally `EV_IMG_BASE` (known good). `t` / `b`
   picks another one from the `.pdi`/`.bit` files under a folder you name on the FPGA PC.
2. You program each image yourself and press Enter; bringup records file name, size, date and md5.
3. Each capture runs [lib/evidence.tcl](../lib/evidence.tcl) twice plus one verbose (`-d3`) examine: debug-module
   registers, hartsel width, resume/halt per hart, an abstract command, ndmreset with halt held, resethaltreq,
   hartreset and read-only system-bus reads (`EV_ADDRS`, default `0x1000`). Every hart is resumed at the end; memory
   is never written.
4. Output: `evidence/summary.md` (verdicts, decoded registers, a reproduce command) and `evidence_<date>.zip`.
   Ctrl-C at any prompt keeps what was captured so far.

## Several FPGA PCs

Tool paths are kept per FPGA PC in `local/hosts/<user@host>.conf`, so switching asks nothing. If tools live outside
`/opt`, `/usr/local` and your home folder, add search roots: `BRINGUP_ROOTS="/tools/hw_tools:4 /media:6" ./bringup.sh`.
