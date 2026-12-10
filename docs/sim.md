# Simulation

`./bringup.sh` -> `3`. The first run finds the Tri-SoC tree, the SDK, the simulator's OpenOCD config and the
RISC-V tools on this PC and saves them in `local/bringup.conf`.

| Menu | What it does |
|---|---|
| 1 Interactive run | tmux session `trisoc_sim`: simulator, OpenOCD (remote-bitbang into `./out`), the core's UART log, GDB |
| 2 Headless batch | compile (`make software`) -> `code.mem` -> run -> stop on a UART text / time limit -> optional save |
| 3 Stop | stop the simulator, OpenOCD and the tmux session; move dumps into the session folder |
| 4 Clean bin/ | delete `code.mem`, `*.mem`, RTL dumps, UART logs and the VCD from `bin/` |

**Targets:** `csoc` (C-Class, UART1, GDB 3334), `isoc` (I-Class, UART0, GDB 3333), `isoc_csoc` (batch only: both).

**Dump modes:** UART only, `+trace` (waveform), `+trace +rtldump`. In trace modes a guard stops the simulator when
`RESULT:` appears on the UART, the VCD reaches 20 GB, or free disk drops below 10 GB; a trace run needs 40 GB free to
start. Set `SIM_ARGS="+trace"` to skip the question.

**Logs:** `<log folder>/sim_session/<date-time>/` (status.log, pane logs, moved dumps). Saved batch results go to
`<log folder>/sim_results/<target>_sim/<program>[_<tag>]/`.

## Helper scripts

They can also be run by hand; each needs `TRISOC_ROOT` and `SDK_ROOT` in the environment (`--help` on each):

| Script | Purpose |
|---|---|
| [sim/generate_codemem.sh](../sim/generate_codemem.sh) | ELF(s) -> `bin/code.mem` for a target |
| [sim/save_sim.sh](../sim/save_sim.sh) | copy SDK output + `bin/` artifacts into a results folder (`RESULTS_DIR`) |
| [sim/clean_bin.sh](../sim/clean_bin.sh) | delete run artifacts from `bin/` |
| [sim/sdk_common.sh](../sim/sdk_common.sh) | shared helpers (SDK build folder lookup, checks) |

```bash
TRISOC_ROOT=~/work/trisoc SDK_ROOT=~/work/trisoc_sdk ./sim/generate_codemem.sh --program hello --target csoc
```
