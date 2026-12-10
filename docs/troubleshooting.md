# Troubleshooting

Every run writes `status.log` in its session folder; most answers start there.

| Symptom | Cause and fix |
|---|---|
| `ssh login failed` | Wrong password or user. Try `ssh user@ip` by hand once. |
| `sudo did not accept the password` | The FPGA PC user needs sudo rights for OpenOCD and the serial ports. |
| Cleanup lists processes and you answer `n` | Nothing starts. Close them yourself, or rerun with `--yes`. |
| `the JTAG adapter (...) is held by: hw_server` | Vivado's Hardware Manager still owns the FTDI adapter. Close it, or `pkill hw_server` on the FPGA PC. |
| `no JTAG adapter visible` | No J-Link / FTDI on USB: cable, board power, or a VM without USB passthrough. |
| `OPENOCD: failed - cpuN does not respond (Unable to halt)` | The core is hung or not in the bitstream. Reset / re-program the FPGA. For a C-only bitstream use a `CORES=c` profile. Still stuck right after programming: capture evidence with menu 4. |
| `OPENOCD: failed - GDB ports not up after 240 s` | Look at `openocd.log`: wrong config, adapter speed, or sudo. |
| `session 'fpga_bringup' already running` | `tmux attach -t fpga_bringup`, or `./bringup.sh stop`. |
| Sanity: `tests file ... not found` | Profile key `TESTS` names a file in `local/`. Start from `examples/sanity.tests.example`. |
| Sanity: `... does not hold '<PACK_MARKER>'` | The saved test pack moved. Pick it again from the list. |
| Sanity: `could not read the serial ports` | Wrong port or baud in the profile, or another program holds the port. Use AUTO (`u`). |
| Sanity: every test FAILs with no UART text | Wrong baud or swapped ports: `u` (AUTO), then `p` (port check). |
| Sanity: `load failed on the I-Class` | The bitstream has no I-Class: use a `CORES=c` profile. Otherwise check the ELF path and the GDB pane. |
| Sanity: stress test `INCOMPLETE` | The run was shorter than `PROGRESS_MIN` with no pass line yet: run it longer. |
| Sanity: `hart-id check bypassed` note | A riscv-tests binary waits for another `mhartid`. It ran thanks to a GDB workaround; rebuild it for this hart. |
| gtkterm does not open | `xauth` missing on the FPGA PC, or no desktop session here (`echo $DISPLAY`). Sanity mode (menu 2) does not need gtkterm. |
| A tool is no longer found | Paths are checked every run and you are asked again. `./bringup.sh --reconfigure` searches everything again. |
| Tools are in an unusual folder | `BRINGUP_ROOTS="/tools/hw_tools:4" ./bringup.sh`, or type the path with `o`. |
