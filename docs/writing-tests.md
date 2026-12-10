# Writing your own automated sanity tests

This guide is for any team that wants the sanity tool (menu 2) to run **its own** test programs on the Tri-SoC
and judge them automatically. You need no changes to this repository: everything you write stays in `local/`.

- [1. How a test runs](#1-how-a-test-runs)
- [2. Step by step](#2-step-by-step)
- [3. add_test reference](#3-add_test-reference)
- [4. Test kinds](#4-test-kinds)
- [5. Rules](#5-rules)
- [6. Verdicts](#6-verdicts)
- [7. Settings a tests file can change](#7-settings-a-tests-file-can-change)
- [8. Recipes](#8-recipes)
- [9. Debugging a failing test](#9-debugging-a-failing-test)
- [10. Sharing tests between teams](#10-sharing-tests-between-teams)
- [11. Extending the engine](#11-extending-the-engine)

## 1. How a test runs

```
 your test pack (on the FPGA PC)           local/my_team.tests (on your PC)
   hello_world/core0/hello.elf     <---      add_test hello ... core0/hello.elf core1/hello.elf ...
   hello_world/core1/hello.elf

 sanity engine:  GDB :3333 --load+continue--> core 0 (I-Class) --prints--> UART0 --captured--> rules UART0
                 GDB :3334 --load+continue--> core 1 (C-Class) --prints--> UART1 --captured--> rules UART1
                                                                                       |
                                                    PASS / FAIL / ... in sanity/report.txt
```

1. The engine halts the core(s) in GDB, runs `file <elf>` and `load`, then `continue`.
2. Both UARTs are captured the whole time (by `cat` on the FPGA PC; the tool finds and checks the ports for you).
3. When the time is up (or earlier, once every `has`/`min` rule is met) the cores are halted and the text each
   UART printed **during this test** is checked against that test's rules.
4. One line per test goes into `sanity/report.txt`. For FAIL and ERROR the test's UART text is kept as
   `sanity/<id>_uart0.log` / `<id>_uart1.log`.

A test is only as good as what your program prints. Print clear, greppable lines such as `PASS`, `FAIL: <why>`,
`GPIO Read Back :5a`.

## 2. Step by step

1. **Build your ELFs** for the core they run on (core 0 = I-Class, core 1 = C-Class), exactly as you would load
   them by hand in GDB.
2. **Put them in a test pack on the FPGA PC**, one folder per test or group, for example:
   ```
   ~/my_pack/
     hello_world/core0/hello.elf
     hello_world/core1/hello.elf
     riscv_tests/rv64_core1/*.shakti
   ```
3. **Start a tests file** from the template:
   ```bash
   cp examples/sanity.tests.example local/my_team.tests
   ```
4. **Set `PACK_MARKER`** to a folder name that exists in your pack (`hello_world` above). The first time you
   run, bringup searches the FPGA PC for it, lets you confirm the pack, and saves the path in your profile.
5. **Write one `add_test` line per test** (section 3), choosing a kind (section 4) and rules (section 5).
6. **Check the file offline** (no FPGA, nothing is run):
   ```bash
   ./bringup.sh --check-tests local/my_team.tests
   ```
   It reports unknown kinds, bad rules, invalid regexes, duplicate ids and missing fields.
7. **Point your profile at it:** `TESTS=my_team.tests` in `local/profiles/<board>.mc` (or `e<number>` in the
   profile menu). `SANITY_TESTS=/path/file.tests ./bringup.sh` overrides it for one run.
8. **Run:** `./bringup.sh` -> `2`, pick the profile, answer the UART setup (AUTO the first time), tick tests,
   `r` to run the ticked ones or `a` for all.
9. **Read** `<log folder>/fpga_session/latest/sanity/report.txt`.

## 3. add_test reference

```bash
add_test <id> <title> <kind> <folder> <ELF core 0> <ELF core 1> <rules UART0> <rules UART1> <seconds> [rules both]
```

| Field | Meaning |
|---|---|
| `id` | Short unique name: letters, digits, `_ . -`. Used in the report and in `DEFAULT_TESTS`. |
| `title` | Shown in the menu. |
| `kind` | `both`, `stress`, `batch` or `auto` (section 4). |
| `folder` | Relative to the test pack. |
| `ELF core 0` | Relative to `folder`. `""` = core 0 does not run. `batch`: a folder of binaries. |
| `ELF core 1` | Same for core 1. `auto`: leave `""`. |
| `rules UART0` | Rules for what core 0 / UART0 printed. |
| `rules UART1` | Rules for what core 1 / UART1 printed. |
| `seconds` | Time limit. `batch`: per binary. `stress`: replaced by the length you type at run time. |
| `rules both` | Optional: rules applied to the text of both UARTs together. |

Quote every field that is empty or contains spaces, `;`, `$` or `|`. Use `\` to continue a long line.

## 4. Test kinds

| Kind | What happens | Typical use |
|---|---|---|
| `both` | Both ELFs are loaded and run together; each UART is judged on its own rules. Ends early once every `has`/`min` rule is met (unless a `count=` rule needs the whole window). If a core printed nothing, the test is retried once. | hello world, peripheral smoke tests |
| `stress` | Core 0 runs alone for `ST_FIRST` s, is halted; core 1 runs alone for `ST_SECOND` s; core 0 is restarted and both run to the end. The length is asked at run time (`0` = until you press `s`). Progress is printed every minute and saved every 5 minutes. A stopped stress test is still judged. | long memory / interrupt stress |
| `batch` | The ELF fields are folders. Every `BATCH_GLOB` file in them runs alone on its core, one after another; each is done when its UART has been quiet for `QUIET_SECS`. One report line per binary (`<id>_<file>`). | riscv-tests, ISA suites |
| `auto` | One ELF (core-0 field). The core is chosen from the ELF entry address (`CORE0_ENTRY_RX` / `CORE1_ENTRY_RX`). An I-Class ELF on a C-only bitstream is SKIPPED. Rules come from the UART0 field. | packs that mix both cores |

With one shared UART (profile `UART_MODE=single`), `both` tests run one core at a time (`SEQ_ORDER`) and give one
report line per core; use `tag:` rules in `stress` tests to tell the cores' lines apart.

On a C-only bitstream (profile `CORES=c`) the core-0 ELFs are ignored, so the same tests file still works.

## 5. Rules

Rules are joined with `;`. Every regex is an extended regex (`grep -E`) matched **line by line**.

| Rule | Passes when | Example |
|---|---|---|
| `has:RX` | at least one line matches | `has:^PASS$` |
| `none:RX` | no line matches | `none:^(FAIL\|F\|FA:)` |
| `count=N:RX` | exactly N lines match (the test always runs its full time) | `count=1:Hello World` |
| `min=N:RX` | at least N lines match | `min=10:^P$` |
| `progress=N:RX` | like `min=N`; but if the run was shorter than `PROGRESS_MIN` minutes and only these rules failed, the verdict is INCOMPLETE | `progress=1:^P$` |
| `tag:RX` | this core has at least one matching line, and its last one is within the last `STALL_LINES` lines (it did not stop printing) | `tag:^[WR] [c-f]` |
| `tohost=N` | riscv-tests style: GDB reads the ELF's `tohost` word and it equals N (`1` = pass). The core is polled every `TOHOST_POLL` s; the test ends as soon as tohost is written. | `tohost=1` |

Tips:

- `^` and `$` anchor to a whole line. Carriage returns are stripped before judging.
- A failed `has:^Label :value$` rule shows what was printed for that label, e.g. `got 'GPIO Read Back :59'`.
- `count=N` and `min=N` without a number mean 1.
- Put a long regex in a variable at the top of the file (`FAILTXT='^(FAIL|F|FA:)'`) and use `"none:$FAILTXT"`.
- No rules for a core that runs = it always passes. `--check-tests` warns about that.

## 6. Verdicts

| Verdict | Meaning |
|---|---|
| `PASS` | every rule held |
| `FAIL` | at least one rule failed; the detail column says which and how many lines matched |
| `INCOMPLETE` | only `progress=` rules failed and the run was shorter than `PROGRESS_MIN` minutes: run it longer |
| `ERROR` | the test could not run properly: ELF missing, load failed, tohost unreadable, ssh link lost |
| `SKIPPED` | not run: no ELF named, run stopped before it, or an I-Class ELF on a C-only bitstream |
| `ABORTED` | you pressed `s` / `q` during a non-stress test |

The detail column also notes a retry, a stress run's length, and riscv-tests binaries that wait for another hart
id (the engine bypasses that check in GDB and says so; rebuild them for a clean result).

## 7. Settings a tests file can change

Defaults live in [lib/sanity/tests.sh](../lib/sanity/tests.sh). Set any of these in your tests file:

| Setting | Default | Meaning |
|---|---|---|
| `PACK_MARKER` | (required) | folder name in the pack, used to find it on the FPGA PC |
| `STRESS_MINUTES` | `10` | default answer to "minutes per stress test?" |
| `RUN_SECS` | `STRESS_MINUTES*60` | handy for the seconds field; recompute it after changing `STRESS_MINUTES` |
| `ST_FIRST` / `ST_SECOND` | `60` / `60` | stress: seconds core 0 / core 1 run alone |
| `BATCH_TIMEOUT` | `30` | handy for the seconds field of batch tests |
| `BATCH_GLOB` | `*.shakti` | which files in a batch folder are binaries (e.g. `*.elf`) |
| `QUIET_SECS` | `5` | batch: a binary is done after this many quiet seconds |
| `EARLY_GRACE` | `3` | both: keep listening this long after all rules are met |
| `TOHOST_POLL` | `3` | tohost: seconds between reads |
| `STALL_LINES` | `2000` | tag: allowed distance of a core's last line from the end |
| `PROGRESS_MIN` | `0` | progress: shorter runs that only miss these rules are INCOMPLETE |
| `SEQ_ORDER` | `"1 0"` | shared UART: order the cores run in (1 = C-Class) |
| `SCAN_ELF0` / `SCAN_ELF1` | first `both` test | beacon ELFs for the UART AUTO search (paths inside the pack) |
| `CORE0_ENTRY_RX` / `CORE1_ENTRY_RX` | `0x8..0xB` / `0xC..0xF` | auto: entry-address ranges per core |

## 8. Recipes

**Hello world on both cores** (ends as soon as both lines arrive):

```bash
add_test hello "Hello world" both hello_world core0/hello.elf core1/hello.elf \
    "has:Hello World" "has:Hello World" 30
```

**Peripheral smoke test with exact read-back values, core 1 only:**

```bash
add_test periph_c "Peripherals (C-Class)" both peripherals "" core1/periph.elf \
    "" "has:^SPI Read Back :1a55a52$;has:^GPIO Read Back :5a$;none:$FAILTXT" 60
```

**riscv-tests suite judged by tohost:**

```bash
BATCH_GLOB='*.elf'
add_test isa "riscv-tests" batch riscv_tests rv64_core0 rv64_core1 "tohost=1" "tohost=1" 30
```

**30-minute stress where the first pass line takes ~25 minutes:**

```bash
STRESS_MINUTES=30; RUN_SECS=$((STRESS_MINUTES * 60)); PROGRESS_MIN=25
add_test stress "Memory stress" stress mem_stress core0/stress.elf core1/stress.elf \
    "none:$FAILTXT;progress=1:^P$" "none:$FAILTXT;progress=1:^P$" "$RUN_SECS"
```

**Stress on one shared UART** (each core prints addresses from its own range):

```bash
add_test stress1u "Stress, shared UART" stress mem_stress core0/stress.elf core1/stress.elf \
    "tag:^[WR] [89ab];none:$FAILTXT" "tag:^[WR] [c-f];none:$FAILTXT" "$RUN_SECS" "progress=1:^P$"
```

**One ELF, core picked from its entry address:**

```bash
add_test accel "Accelerator demo" auto accel accel_demo.elf "" "has:^PASS$;none:$FAILTXT" "" 120
```

**Several tests files:** one per bitstream family is common (`local/vcu118_32bit.tests`, `local/vcu118_36bit.tests`);
each profile names its own with `TESTS=`.

## 9. Debugging a failing test

1. Read the report line: it names the failed rule and how many lines matched (`min=10:^P$ (found 3)`).
2. Open `sanity/<id>_uart0.log` / `_uart1.log` (kept for FAIL/ERROR) or `sanity/uart0_full.log` / `uart1_full.log`
   (everything the UARTs printed in the session).
3. `ERROR load failed`: look at the GDB pane in the tmux window `status`, or `gdb_cpu0_clean.log` /
   `gdb_cpu1_clean.log` in the session folder. Common causes: wrong ELF path, ELF built for the other core, core not
   in this bitstream (use a `CORES=c` profile).
4. No UART output at all: check ports and baud with `u` (AUTO search) in the menu; `p` re-runs the port check.
5. Try the regex against the saved log: `grep -cE '<regex>' sanity/uart0_full.log`.
6. `status.log` in the session folder has a timestamped line for every step and verdict.

## 10. Sharing tests between teams

- Your tests file names your binaries, so it stays out of this repository (`local/` is git-ignored). Keep it in your
  team's own repo, next to the test sources, and copy or symlink it into `local/`:
  ```bash
  ln -s ~/team_repo/sanity/vcu118.tests local/vcu118.tests
  ```
- Ship the test pack the same way: a folder the FPGA PC can reach, with the `PACK_MARKER` folder inside.
- Everything a team may want to change about a test is in the tests file. If you need something the settings and
  rules cannot express, see the next section.

## 11. Extending the engine

The engine is split by concern under [lib/sanity/](../lib/sanity/); [docs/internals.md](internals.md) explains the flow.

- **A new rule kind:** add it to `RULE_KINDS`, `rule_check` and the `case` in `judge` (all in
  [lib/sanity/rules.sh](../lib/sanity/rules.sh)). `judge` gets the rule and a file with the UART text of the test.
- **A new test kind:** add a `run_<kind>` function in [lib/sanity/runners.sh](../lib/sanity/runners.sh), a branch in
  `run_test`, and the name in `TEST_KINDS` ([lib/sanity/tests.sh](../lib/sanity/tests.sh)). Reuse `run_pair`
  (load, run, wait, judge, record) wherever you can.
- **A new setting:** give it a default in `tests.sh` with a comment, and document it in section 7 above.

After a change, run `./bringup.sh --check-tests examples/sanity.tests.example` and `shellcheck -x` on the files you
touched.
