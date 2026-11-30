# tri-soc-bringup

One launcher for Tri-SoC work: **FPGA emulation** (OpenOCD + 2 GDB + 2 UART terminals) and **simulation** (the `trisoc` flow). Paths are asked once and checked, so it moves between PCs.

## Requirements
- Local PC: `bash`, `tmux`, `ssh` with X forwarding. SIM also needs `make`, `elf2hex`, `openocd`, `riscv64-unknown-elf-gdb` and a built simulator (`bin/out`).
- FPGA PC: `gtkterm`, OpenOCD, RISC-V GDB, `sudo`, `xauth` (for X windows).

## Quick start
```bash
git clone <this repo> && cd tri-soc-bringup
./bringup.sh          # 1 = FPGA debug, 2 = FPGA sanity tests, 3 = SIM
```
Paths are **found for you**: the script searches PATH, what your shell shorthands do (`riscvmul`, `v24`, `hwmountnfs` are resolved to the real tool dir / script / mount command) and the usual tool folders, lists what it found with version and a one-line description, and you pick a number (or `o` to type another path, `s` to skip an optional one). It only asks for values that are missing or no longer work. The picks are saved to `bringup.conf` as absolute paths, followed by a PASS/FAIL path check.
`./bringup.sh --reconfigure` searches and asks again, `--check` only checks.

**Auto-start (one-person PC):** once the login is saved for a profile, the first start from the menu asks *next time start this … straight away, no questions? [y/N]*. On `y`, `./bringup.sh` waits `AUTO_WAIT` seconds (2 by default; any key opens the menu) and then goes straight into that mode and profile, opening tmux and gtkterm without any input. `./bringup.sh --menu` shows the menu for one run, and `--auto-off` turns auto-start off. Both settings live in `bringup.conf` (`AUTO_START=1:default`, `AUTO_WAIT=2`, git-ignored). If something still needs an answer (a changed password, a missing tool path), it is asked as usual.

## FPGA mode
Asked every run: **log folder**, **user@ip** (blank = this PC) and **password**, unless the chosen profile has a credentials file (below). Only the last log folder is remembered. The FPGA tools are searched on the FPGA PC right after login.

- **Saved login per profile (optional)**: after a successful login the tool asks *save this login for profile X?*. On `y` it writes `.config/credentials/<profile>.env` in the bringup folder (folder mode 700, file mode 600, git-ignored, never printed). Picking that profile later logs in and answers sudo by itself. Format, one `KEY=value` per line, taken literally:
  `FPGA_HOST=user@ip` (blank = this PC) · `FPGA_PW=<ssh password>` · `SUDO_PW=<sudo password, only if different>`.
  If the stored password stops working, you are asked once and can save the new one. Delete the file to go back to typing. `BRINGUP_CRED_DIR=<dir>` moves the folder. `--check` mode does not use it.
  Claude Code is denied that folder in `~/.claude/settings.json` (`permissions.deny` + `sandbox.credentials.files`).

- **sudo**: asked only if the FPGA PC needs a password (a passwordless sudo is detected and nothing is asked). The password is checked before anything starts, so OpenOCD never stalls on a prompt. With a blank IP there is no login password at all.
- **Start-up cleanup** (both FPGA modes, before anything starts): every OpenOCD on the FPGA PC is stopped, and so is every process holding the J-Link (USB `1366:`), the ports 3333/3334/4444/6666, or `/dev/ttyUSB*` / `/dev/ttyACM*` (old gtkterm windows). Each kill goes to the screen and `status.log` (`CLEAN: killed …`). On a **shared** FPGA PC this also stops colleagues' sessions. `BRINGUP_NO_CLEAN=1 ./bringup.sh` skips it. If the J-Link or a port is still held afterwards, nothing starts.
- **OpenOCD readiness**: "GDB port up" comes only from **this session's** `openocd.log` (`Listening on port 3333/3334`). A failure (`LIBUSB_ERROR_BUSY`, `No J-Link device found`, `Unsupported DTM version`, …) shows as `OPENOCD: failed - …`, never as a false "up" from a leftover server.
- **UART ports and baud for gtkterm**: `.config/uart.env` in the bringup folder (git-ignored, created on first use, read every run). Default contents:
  `UART0_PORT=/dev/ttyUSB0` · `UART0_BAUD=230400` (I-Class) · `UART1_PORT=/dev/ttyUSB1` · `UART1_BAUD=230400` (C-Class).
  `GTKTERM_CRLF_AUTO=1` turns gtkterm's *CR LF auto* on (`0` = off). gtkterm has no command-line switch for it, so bringup writes a `[bringup]` section into gtkterm's config file on the FPGA PC. That is `~/.gtktermrc` for gtkterm 1.1, and also `~/.config/.gtktermrc` when that file exists (gtkterm 1.2+). `status.log` shows the gtkterm version, the files written and the exact gtkterm command, and `gtkterm_uartN.out` shows whether it ran as you or through sudo. The section is a copy of your `[default]` with `crlfauto` set; `[default]` itself is not changed. gtkterm is started as `gtkterm -c bringup -p <port> -s <baud>`. `-c` must come first, because it resets the port and speed.
  These override the profile's `UART0`/`UART1`/`BAUD` in debug mode. A blank value uses the profile's. A port missing on the FPGA PC is reported, and that window opens unset. Sanity mode still uses the profile and its AUTO search.
- **tmux window**: OpenOCD on top, GDB cpu0 (:3333) | GDB cpu1 (:3334) below.
- **Two gtkterm windows** (UART0 · I-Class, UART1 · C-Class): each opens directly on its serial device, `gtkterm -p <port> -s <baud>` with the values from `uart.env`. It runs as you if you can read and write the port (`dialout` group), otherwise through sudo.
  gtkterm 1.x cannot stay on a socat relay: it asks udev about the port and silently closes anything udev does not know, such as a pseudo-terminal. That gives *No open port*, so the UART output is not recorded automatically in debug mode.
- **Save the UART output before exiting**: in each gtkterm, *File > Save raw file* (or *Log > To file*) to the path the script prints (`.../uart0.log`, `.../uart1.log` on the FPGA PC).
- **Exit everything**: `Ctrl-b Q` in tmux, or `Ctrl-b d` then type `quit`, or `./fpga.sh stop`. It collects the logs, closes gtkterm, OpenOCD, GDB, tmux and the ssh link, and deletes the temporary password file.

Logs land in `<log folder>/fpga_session/<date-time>/`: `SUMMARY.txt`, `status.log`, `openocd.log`, `gdb_cpu0.log` / `gdb_cpu1.log` (screen record), `gdb_cpu0_clean.log` / `gdb_cpu1_clean.log` (commands + output only), your saved `uart0.log` / `uart1.log`, and `sanity/` (`report.txt`, `uart0_full.log`, `uart1_full.log`, UART text of failed tests only).
Only the **newest 30 sessions** are kept (`KEEP_SESSIONS` in `lib.sh`); older ones are deleted at the next start. Scratch files and the run's folder on the FPGA PC are removed at exit.

## GDB run modes (`--linux`, `--cclass`, `--both`)
These start the FPGA debug session (menu 1, with the auto-start profile if one is set) and let GDB do the loading:
| command | GDB I-Class :3333 | GDB C-Class :3334 |
|---|---|---|
| `./bringup.sh --linux`  | `load LINUX_ELF`, `restore LINUX_IMAGE binary LINUX_IMAGE_ADDR`, `continue` | connects only |
| `./bringup.sh --cclass` | connects only | `load CCLASS_ELF`, `continue` |
| `./bringup.sh --both`   | load + restore, waits for :3334, `continue` | waits for :3333, `load`, `continue` |

- **`--both` runs one load at a time:** the C-Class load starts after the I-Class restore. Both share one JTAG cable, so running them together would not be faster. When both loads are done, the two cores continue together.
- **Paths are profile fields:** `LINUX_ELF`, `LINUX_IMAGE`, `LINUX_IMAGE_ADDR`, `CCLASS_ELF`. Defaults: `~/atul/fw_payload_i_class.elf`, `~/atul/Image`, `0x804000000`, `~/atul/trisoc-shakti.elf`, with `~` meaning home on the FPGA PC. Change them with `e<number>` in the profile menu.
- **Files are checked first:** they are checked on the FPGA PC before anything starts, and a missing file stops the run.
- **A failed `load` or `restore` stops that GDB's commands:** a core never continues on a half-loaded image. Everything shows in the GDB pane and in `gdb_cpuN_clean.log`.
- **Stuck waiting:** in `--both`, if one side fails, the other pane waits. Press Ctrl-C in that pane to stop waiting.

## FPGA sanity mode (`./bringup.sh` -> 2)
For a freshly programmed bitstream. Same login and tools as FPGA mode, but **no gtkterm**: the tool reads both UARTs itself.
- **Profile (.mc)** (both FPGA modes): at start pick a profile from `profiles/*.mc`; `n` = new, `e<number>` = edit a field, `d<number>` = delete. It remembers the log folder, test-pack folder, UART ports + baud, UART TX addresses and whether the ports are checked, plus the tests ticked last time. The IP and passwords are not in the profile (see *Saved login per profile*). Profiles are git-ignored; edit them freely.
- **Window `sanity`**: test menu on the left, live `UART0 · I-Class` / `UART1 · C-Class` on the right. Window `status`: OpenOCD, `GDB I-Class :3333`, `GDB C-Class :3334`.
- **UART setup** (asked at start): `1` **AUTO** · `2` manual · `3` as saved in the profile (the default once the ports are checked).
  - **AUTO** is a sweep. It runs once OpenOCD and both GDBs are up, and the sanity window shows a live table per port (bytes, % readable, first text; `*` = readable).
  - Every `/dev/ttyUSB*` / `/dev/ttyACM*` is read at once, baud by baud (the profile's first, then 115200 230400 460800 921600 57600 9600).
  - In each baud step, the I-Class runs its beacon program alone for 4 s (`SCAN_WIN`), then the C-Class runs its own. The two hellos may print the same text, so they never run together.
  - Beacons: `SCAN_ELF0` / `SCAN_ELF1` in the tests file (paths inside the pack), otherwise the ELFs of the first `both` test. Each is loaded once, and each step jumps to its entry.
  - **No UART TX register is written** during AUTO: a store to an unreachable UART can hang a core.
  - When both cores print readable text at one baud, the ports and baud are saved to the profile (`PORTS_OK=1`), the captures start, and the test menu opens.
  - Table: `<session>/sanity/uart_scan.txt`. If the cores print at different bauds, it says so (built for different clocks).
- **One shared UART** (profile `UART_MODE=single`; AUTO sets it when both cores print on one port): `both` tests run **one core at a time** (`SEQ_ORDER`, default C-Class then I-Class), with one report line per core (`hello36-C-Class`, `hello36-I-Class`). Debug mode then opens one gtkterm. Two-UART setups (`UART_MODE=dual`, the default, e.g. the gnr PC) are unchanged: both cores run together, two terminals.
- **TX addresses**: `UART0_TX` / `UART1_TX` may be `none`, and the port check then skips that core. A TX write that answers `Cannot access memory` is disabled in the profile automatically.
- **OpenOCD start check**: if a core won't halt (`Unable to halt` / `Examination failed`), or OpenOCD exits after printing "Listening", the run stops at once with `OPENOCD: failed - … reset or re-program the FPGA`. **No script can wake a hung hart.** Reset or re-program the FPGA, then run again.
- **Menu**: numbers tick/untick, `a` run all, `r`/Enter run ticked, `n` untick all, `p` port check, `u` UART AUTO search (any time), `x` **EXIT** (closes OpenOCD, both GDBs, tmux and the ssh link; logs saved).
  After `a`: *Exit and save everything? [Y/n]*. After ticked tests: *Exit? [y/N]* (Enter = back to the menu). During a test: `s` stop the test, `q` stop the run.
- **Port check**: GDB :3333 writes `Port check: Hello World , Hart Id = 0` (I-Class) to the UART0 TX register, GDB :3334 writes `... Hart Id = 1` (C-Class) to UART1; the port that shows each text is that UART (swapped automatically if needed). Runs once, then remembered in the profile; `p` re-runs it.
- **Tests file per profile**: profile key `TESTS` (e.g. `vcu118_36bit` → `sanity_36bit.tests`; empty = `sanity.tests`), so picking the profile picks the tests. `SANITY_TESTS=<path> ./bringup.sh` still overrides it for one run. The sanity start and the menu header show which file is in use.
- **If sanity does not start** (no pack, wrong answer, OpenOCD failed …), the reason is written to `status.log` as `SANITY: could not start - …` and shown before the session continues. OpenOCD and GDB keep running, so fix it and run `./sanity.sh`.
- **Tests** come from a local test pack described in `sanity.tests` (copy `sanity.tests.example`; git-ignored). Results: `<session>/sanity/report.txt` (one section per run), `uart0.log` / `uart1.log` (everything both UARTs printed, saved automatically), UART text of failed tests.

## SIM mode
`./bringup.sh` -> 3, then: **1** interactive tmux run (SIM | OpenOCD | UART | GDB), **2** headless batch (compile, code.mem, run, optional save), **3** stop. Dump modes: UART only, `+trace`, `+trace +rtldump` (trace guard stops at `RESULT:`, a 20 GB VCD or low disk).

## Files
`bringup.sh` menu · `fpga.sh` · `sanity.sh` sanity tests · `profiles.sh` .mc profiles · `sim.sh` · `lib.sh` / `fpga_common.sh` shared helpers · `sim_scripts/` code.mem and save helpers · `bringup.conf.example` sample config.

## Frozen copy
`~/Documents/bringup_frozen_20261113` is the version that passed `hello36` on the s2c PC (session 20261113-132938), before the per-profile `TESTS` key. See `FROZEN.txt` there to restore it. The confidential test pack is not in the copy.

## Long stress runs (hours, stopped by you)
- When a run includes stress tests, the sanity tool asks once: `run for how many minutes each? (0 = until you stop it)`. The default is `STRESS_MINUTES` (10). This applies the same way to every stress test (`stress36`, `stress36_timer`, …).
- With `0`, the I-alone and C-alone phases run as usual, then both cores run with **no time limit**. Every minute a progress line shows the time, the P and F counts and the KB so far.
- **Every way of stopping is judged and saved:**
  - `s` stops this test, `q` stops the run, `Ctrl-b Q` stops everything. Ctrl-b Q waits up to 30 s for the verdict first.
  - The verdict uses the test's rules: no `F`/`FA:` line **and** at least one `P` gives PASS, otherwise FAIL.
  - The report adds `stopped by you (…) after 2h41m`.
- **Checkpoints every 5 min:** the new UART text is copied to `sanity/<test>_uart0_live.log` on this PC, with a `STRESS: …` line in `status.log`. If the ssh link drops, everything up to the last checkpoint is kept and the test is recorded as ERROR with the time.
- **Keep the run alive:** switching desktop user is fine; **don't log out**, and don't suspend the PC. The ssh link has a 30 s keepalive.
- **On a shared FPGA PC,** anyone who starts bringup (its cleanup stops every OpenOCD) or uses the J-Link ends your run.
