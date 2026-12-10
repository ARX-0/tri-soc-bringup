# Internals

For maintainers: how the scripts fit together. Users never need this page.

## Call graph

```
bringup.sh
 ├─ lib/fpga.sh [--check] [--sanity|--evidence]      one FPGA session (also: fpga.sh stop)
 │    ├─ lib/profiles.sh   pick_profile
 │    ├─ lib/finder.sh     resolve_paths fpga, check_group fpga   (via lib/common.sh)
 │    ├─ lib/fpga_common.sh clean_fpga_pc, ocd_verdict, single_cfg
 │    ├─ lib/evidence.sh   run_evidence                          (menu 4)
 │    └─ lib/sanity/main.sh --session <profile>                  (menu 2, the launcher)
 │          └─ tmux window "sanity": lib/sanity/main.sh _engine <run.env>
 ├─ lib/sanity/main.sh                                (./bringup.sh sanity: attach to a debug session)
 ├─ lib/sanity/check.sh <file>                        (./bringup.sh --check-tests)
 └─ sim/sim.sh                                        (menu 3)
      └─ sim/generate_codemem.sh, sim/save_sim.sh, sim/clean_bin.sh
```

Every script starts with `set -u` and sources `lib/common.sh` (which sources `lib/finder.sh`). The interactive
scripts deliberately do not use `set -e`: many probes are expected to fail and are checked explicitly. The SIM
helper scripts are non-interactive and use `set -euo pipefail`.

## Where things run

Everything that touches the board runs on the **FPGA PC** through the helpers in `lib/fpga_common.sh`:

| Helper | Use |
|---|---|
| `target_sh "cmd"` | run a command, no stdin |
| `target_in "cmd" <<<data` | run a command that reads stdin (writing files) |
| `target_x "cmd"` | with X forwarding |
| `target_bg "cmd"` | long-running, in the background (captures, relays) |

With an IP they go over the ssh master socket (`$SOCK`, never prompts); with a blank IP they run locally. The sanity
engine sets `FORCE_REMOTE=1` for remote runs so a lost socket can never make it run things on this PC by accident.

## Configuration files

| File | Written by | Holds |
|---|---|---|
| `local/bringup.conf` | `save_conf` | `PATH_TABLE` values (absolute paths) + `LAST_LOG_ROOT` |
| `local/hosts/<user@host>.conf` | `save_host_conf` | the FPGA tool paths (`HOST_KEYS`) per FPGA PC |
| `local/profiles/<name>.mc` | `profile_save` | `PROFILE_KEYS` |
| `local/<name>.tests` | you | `add_test` lines and settings (`lib/sanity/tests.sh`) |

All are bash `KEY=value` files written with `printf %q` and read with `.`. Derived paths (`BIN_DIR`, `SIM_OUT`, ...)
are recomputed by `derive` and never saved.

## State files of a running FPGA session

On this PC, per user (`lib/fpga_common.sh`):

| File | Meaning |
|---|---|
| `/tmp/bringup-fpga-$USER.sock` | ssh master socket |
| `/tmp/bringup-fpga-$USER.state` | path of the current session folder |
| `/tmp/bringup-fpga-$USER.rlog` | the run's log folder on the FPGA PC |
| `/tmp/bringup-fpga-$USER.panes` | tmux pane ids: `OCD`, `G0` (empty on C-only), `G1`, `HAVE_ASKPASS` |
| `/tmp/bringup-fpga-$USER.lock` | `flock`: only one stop at a time |
| `/tmp/bringup-fpga-$USER.stopping` | a full stop is running |

Marker files in the session folder:

| File | Written by | Meaning |
|---|---|---|
| `.ready` | fpga.sh | panes may start (so their logs miss nothing) |
| `.ocd_ok` / `.ocd_fail` | fpga.sh watcher | OpenOCD verdict (`.ocd_fail` holds the reason) |
| `.ccore` | fpga.sh | C-only session |
| `.single_uart` | fpga.sh / engine | one shared UART |
| `.evidence` | evidence.sh | evidence session (changes SUMMARY.txt) |
| `.test_running` | engine | a sanity run is in progress |
| `.stop_req` | stop | Ctrl-b Q / `bringup.sh stop` asks the engine to judge and finish |
| `.judged` | engine | verdict written; the stop may continue |

On the FPGA PC: `/dev/shm/bringup-fpga-$USER/` (askpass, rc files, pid files `gt_*`, `relay_*`, `cap_*`, `scan_*`)
and `/tmp/bringup-fpga-logs/<session>/` (GDB transcripts, relay logs, sanity captures `sanity/cap0.cap`,
`cap1.cap`). Both are removed by the stop.

## Sanity engine

| File | Responsibility |
|---|---|
| `lib/sanity/main.sh` | launcher: profile, tests file, test pack, UART setup, opens the tmux window; dispatches `_engine` |
| `lib/sanity/tests.sh` | `add_test`, `T_*` arrays, settings a tests file may change |
| `lib/sanity/rules.sh` | `rule_split`, `rule_check`, `judge`, `brief` |
| `lib/sanity/gdb.sh` | drives the GDB panes via `tmux send-keys` / `capture-pane`; tohost polling; hart-id spin bypass; ELF entry |
| `lib/sanity/uart.sh` | captures (`cap0`/`cap1`), byte offsets, port check, AUTO search |
| `lib/sanity/runners.sh` | `run_test` -> `run_pair` / `run_stress` / `run_batch` / `run_seq` / `run_auto` -> `finish_judge` -> `record` |
| `lib/sanity/menu.sh` | `engine`: GDB readiness, captures, the menu loop, `run_set`, report, `exit_all` |
| `lib/sanity/check.sh` | offline tests-file validator |

How one test is judged: before the cores start, the engine notes each capture's byte size (`cap_size`). After the
run it halts the cores, takes the bytes written since then (`cap_from`) into `sanity/<id>_uart{0,1}.log`, and runs
`judge` on each slice. `U0CAP` / `U1CAP` say which capture file is really UART0 / UART1 (the port check may swap them).

GDB is driven like a person would: send a line, wait until the pane's last non-empty line is `(gdb)` (`gdb_idle`),
read the pane. `gdb_load` clears the pane first so only that command's output is checked for errors.

## SIM

`sim/sim.sh` re-enters itself for each tmux pane (`_pane_sim`, `_pane_ocd`, `_pane_uart`, `_pane_gdb`, `_guard`);
the choices made at start are passed in `<session>/run.env`.

## Conventions

- Tabs for indentation; `snake_case` functions, `UPPER_CASE` globals; every function has a one-line comment
  `name() {  # name <args>: what it does`.
- Shared constants (GDB ports, `KEEP_SESSIONS`) live at the top of `lib/common.sh`.
- Check with `shellcheck -x` from the repo root; library files carry a file-level `SC2034` disable because their
  globals are used by the scripts that source them.
