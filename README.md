# tri-soc-bringup

One launcher for bringing up the Tri-SoC (I-Class + C-Class RISC-V cores) on an FPGA or in simulation:
debug sessions, **automated sanity tests** for a freshly programmed bitstream, and simulation runs.

```
$ ./bringup.sh
  Tri-SoC bring-up
    1) FPGA debug session   OpenOCD + GDB per core (I-Class :3333, C-Class :3334) + gtkterm per UART
    2) FPGA sanity tests    same session without gtkterm; runs your tests file and writes a report
    3) SIM                  simulation: interactive tmux run or headless batch
    4) FPGA debug evidence  a core will not halt: capture the debug-module state for the RTL designer
```

## Contents

- [What it does](#what-it-does)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Sanity tests](#sanity-tests)
- [Command reference](#command-reference)
- [Repository layout](#repository-layout)
- [Glossary](#glossary)
- [Documentation](#documentation)

## What it does

- **Finds your tools.** OpenOCD, GDB, the OpenOCD config and the SIM tools are searched for (on the FPGA PC over
  ssh for FPGA mode), listed with their version, and you pick one. Choices are checked every run and saved in `local/`.
- **Opens a complete debug session.** It logs in once (ssh master connection), checks sudo, cleans up stale
  OpenOCD/UART users (after asking), and starts OpenOCD plus one GDB per core in tmux. UART output is logged automatically.
- **Runs automated sanity tests.** Your tests file says which ELF runs on which core and what each UART must (or
  must not) print. The tool loads, runs, watches the UARTs, judges every test and writes a report.
- **Keeps every session.** Each run gets a dated folder with `status.log`, OpenOCD/GDB/UART logs and `SUMMARY.txt`.

## Requirements

| Where | What |
|---|---|
| This PC | `bash` 4.4+, `tmux`, `ssh` (with X forwarding for gtkterm) |
| FPGA PC | OpenOCD, RISC-V GDB, `sudo`, `gtkterm` + `xauth` (debug mode), `socat` (optional: automatic UART logs) |
| SIM | `make`, `elf2hex`, OpenOCD, RISC-V GCC + GDB, a built Tri-SoC simulator (`bin/out`) |

The FPGA PC can also be this PC: leave the IP blank when asked.

## Quick start

```bash
git clone <this repo> tri-soc-bringup && cd tri-soc-bringup
./bringup.sh --check      # pick a mode; finds the tools and prints a PASS/FAIL table, starts nothing
./bringup.sh              # the real thing
```

Every FPGA run asks for: a **profile** (board settings, see [examples/profile.mc.example](examples/profile.mc.example)),
the **log folder**, the FPGA PC as **user@ip**, and the **ssh password**. The IP and passwords are never saved.

To stop a running FPGA session: `Ctrl-b Q` inside tmux, `x` in the sanity menu, or `./bringup.sh stop`.

## Sanity tests

Tests live in a plain-bash file in `local/` that only your team keeps. Each test is one `add_test` line:

```bash
PACK_MARKER=hello_world     # a folder in your test pack, used to find the pack on the FPGA PC

#        id     title                        kind  folder       ELF core 0       ELF core 1
add_test hello "Hello world on both cores"   both  hello_world  core0/hello.elf  core1/hello.elf \
         "has:Hello World" "has:Hello World" 30
#         rules UART0       rules UART1      seconds
```

Check it without hardware, then run it from menu 2:

```bash
./bringup.sh --check-tests local/my_team.tests
```

A run ends with a report in `<session>/sanity/report.txt`:

```
== run 1  2026-12-10 14:02:11  (all): hello mem_stress isa
hello                              PASS       I-Class 'Hello World'  C-Class 'Hello World'
mem_stress                         PASS       I-Class 1843 lines  C-Class 1790 lines - ran 30m00s
isa_rv64ui-p-add                   PASS       C-Class tohost=0x1
isa_rv64ui-p-sw                    FAIL       C-Class: tohost=0x7 (test case 3 failed)
-- run 1 result: 3 passed, 1 failed/error, 0 skipped/aborted/incomplete
```

**Adding your own tests: [docs/writing-tests.md](docs/writing-tests.md)** covers test kinds, every rule, the
settings a tests file can change, ready-made recipes and how to debug a failing test.

## Command reference

| Command | What it does |
|---|---|
| `./bringup.sh` | Menu: FPGA debug, FPGA sanity tests, SIM, FPGA debug evidence |
| `./bringup.sh --check` | Tool and path check for the chosen mode only |
| `./bringup.sh --reconfigure` | Search for and pick every tool path again |
| `./bringup.sh --yes` | Do not ask before the start-up cleanup stops processes on the FPGA PC |
| `./bringup.sh --check-tests FILE` | Validate a tests file offline |
| `./bringup.sh sanity` | Open the sanity menu inside a running FPGA debug session |
| `./bringup.sh stop` | Stop the running FPGA session (logs are collected first) |

| Environment variable | Effect |
|---|---|
| `BRINGUP_ROOTS="/tools:4 /media:6"` | Extra `folder:depth` roots for the tool search (searched first) |
| `BRINGUP_NO_CLEAN=1` | Skip the FPGA start-up cleanup entirely |
| `BRINGUP_YES=1` | Same as `--yes` |
| `SANITY_TESTS=/path/file.tests` | Use this tests file for one run, whatever the profile says |

## Repository layout

```
bringup.sh               the only command you run
lib/
  common.sh              shared helpers: config, messages, session folders, tmux
  finder.sh              tool search, picker and PASS/FAIL path check
  fpga.sh                one FPGA session: login, sudo, cleanup, OpenOCD + GDB panes, stop
  fpga_common.sh         FPGA state files, remote-command helpers, cleanup, OpenOCD verdict
  profiles.sh            .mc profiles (per-board settings)
  evidence.sh, .tcl      menu 4: debug-module evidence capture
  sanity/                the sanity test engine (main, tests, rules, gdb, uart, runners, menu, check)
sim/                     simulation: sim.sh plus code.mem / save / clean helpers
examples/                templates for everything in local/
docs/                    guides (start with writing-tests.md)
local/                   YOUR files, git-ignored: bringup.conf, hosts/, profiles/, *.tests
```

## Glossary

| Term | Meaning |
|---|---|
| core 0 | I-Class, hart 0, GDB port 3333, UART0 |
| core 1 | C-Class, hart 1, GDB port 3334, UART1 |
| FPGA PC | the machine the board's JTAG and UART cables are plugged into |
| profile | `local/profiles/<name>.mc`: UART ports, baud, test pack, tests file, cores in the bitstream |
| test pack | folder on the FPGA PC with your test ELFs (`SANITY_DIR` in the profile) |
| tests file | `local/<name>.tests`: which ELFs to run and what their UARTs must print |
| session folder | `<log folder>/fpga_session/<date-time>/` (or `sim_session/`): everything one run produced |
| C-only bitstream | a single-core build (C-Class only); set `CORES=c` in the profile |

## Documentation

| Guide | For |
|---|---|
| [docs/writing-tests.md](docs/writing-tests.md) | Writing and debugging your own automated sanity tests |
| [docs/fpga-session.md](docs/fpga-session.md) | FPGA debug and sanity sessions: login, sudo, cleanup, UARTs, logs, C-only bitstreams, evidence |
| [docs/sim.md](docs/sim.md) | Simulation runs |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Common errors and what to do |
| [docs/internals.md](docs/internals.md) | How the scripts fit together (for maintainers) |

## License

MIT, see [LICENSE](LICENSE).
