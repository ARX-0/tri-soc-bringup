# tri-soc-bringup

One launcher for Tri-SoC work: **FPGA emulation** (OpenOCD + 2 GDB + 2 UART terminals) and **simulation** (the `trisoc` flow). Paths are asked once and checked, so it moves between PCs.

## Requirements
- Local PC: `bash`, `tmux`, `ssh` with X forwarding. SIM also needs `make`, `elf2hex`, `openocd`, `riscv64-unknown-elf-gdb` and a built simulator (`bin/out`).
- FPGA PC: `gtkterm`, OpenOCD, RISC-V GDB, `sudo`, `xauth` (for X windows).

## Quick start
```bash
git clone <this repo> && cd tri-soc-bringup
./bringup.sh          # 1 = FPGA, 2 = SIM
```
Paths are **found for you**: the script searches PATH, what your shell shorthands do (`riscvmul`, `v24`, `hwmountnfs` are resolved to the real tool dir / script / mount command) and the usual tool folders, lists what it found with version and a one-line description, and you pick a number (or `o` to type another path, `s` to skip an optional one). It only asks for values that are missing or no longer work. The picks are saved to `bringup.conf` as absolute paths, followed by a PASS/FAIL path check.
`./bringup.sh --reconfigure` searches and asks again, `--check` only checks.

## FPGA mode
Asked every run: **log folder**, **user@ip** (blank = this PC) and **password**. Only the last log folder is remembered; the IP and password never touch disk. The FPGA tools are searched on the FPGA PC right after login.

- **sudo**: asked only if the FPGA PC needs a password (a passwordless sudo is detected and nothing is asked). The password is checked before anything starts, so OpenOCD never stalls on a prompt. With a blank IP there is no login password at all.
- **tmux window**: OpenOCD on top, GDB cpu0 (:3333) | GDB cpu1 (:3334) below.
- **Two gtkterm windows** (UART0, UART1): set port and baud yourself.
- **Save the UART output before exiting**: in each gtkterm, *File > Save raw file* (or *Log > To file*) to the path the script prints (`.../uart0.log`, `.../uart1.log` on the FPGA PC).
- **Exit everything**: `Ctrl-b Q` in tmux, or `Ctrl-b d` then type `quit`, or `./fpga.sh stop`. It collects the logs, closes gtkterm, OpenOCD, GDB, tmux and the ssh link, and deletes the temporary password file.

Logs land in `<log folder>/fpga_session/<date-time>/`:
`SUMMARY.txt`, `status.log`, `openocd.log`, `gdb_cpu0.log` / `gdb_cpu1.log` (screen record), `gdb_cpu0_clean.log` / `gdb_cpu1_clean.log` (commands + output only), `uart0.log`, `uart1.log`, `uart_all.log`.

## SIM mode
`./bringup.sh` -> 2, then: **1** interactive tmux run (SIM | OpenOCD | UART | GDB), **2** headless batch (compile, code.mem, run, optional save), **3** stop. Dump modes: UART only, `+trace`, `+trace +rtldump` (trace guard stops at `RESULT:`, a 20 GB VCD or low disk).

## Files
`bringup.sh` menu · `fpga.sh` · `sim.sh` · `lib.sh` shared helpers · `sim_scripts/` code.mem and save helpers · `bringup.conf.example` sample config.
