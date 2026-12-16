# tri-soc-testing

Work in progress: the project is being rewritten step by step. This README covers only what is done and ready to test.

## Target: VCU118 on the gnr PC

- **Program the bitstream yourself first:** load the `.bit` in Vivado Hardware Manager on the gnr PC, then run `./bringup.sh`. The tool does not program the FPGA.
- **JTAG:** Vivado's `hw_server` / `cs_server` hold the VCU118 USB-JTAG. The start-up cleanup stops them (with every OpenOCD and anything holding ports 3333/3334/4444/6666 or the UARTs), so OpenOCD can open the cable. Each kill is printed and written to `status.log`. `BRINGUP_NO_CLEAN=1` skips the cleanup.
- **Tool paths:** OpenOCD, its `.cfg` (e.g. `openocd_bscan2e.cfg`) and the RISC-V GDB on the gnr PC are found or asked once, then saved in `bringup.conf`. `./bringup.sh --reconfigure` asks again.
- **Two UARTs:** UART0 = I-Class, UART1 = C-Class, both cores run together. If both cores print on one port, the AUTO search warns instead of continuing.

## Step 1: ssh login from a profile

Pick a profile and the tool logs in to the FPGA PC by itself. ssh and sudo don't ask for a password, and the login is reused by every window of the session.

### Where the files are

All of it is inside this folder, and none of it is committed:

```text
tri-soc-testing/
├── profiles/<name>.mc               one profile per board / setup     (git-ignored)
├── .config/credentials/<name>.env   the ssh + sudo login of profile <name>  (git-ignored, folder 700, file 600)
└── .claude/settings.json            blocks Claude from reading or editing .config/credentials/  (committed)
```

The login file name must match the profile name: `profiles/vcu118.mc` → `.config/credentials/vcu118.env`.

### 1. Create the profile

Run `./bringup.sh`. It goes straight to the profile question; there is no mode menu.

- If `profiles/` is empty, `profiles/default.mc` is created.
- `n` in the profile menu makes a new one, `e<number>` edits a field, `d<number>` deletes one.

The profile never holds the IP or a password. Those go in the login file.

### 2. Create the login file

There are two ways to do this.

**Let the tool write it.** On the first run, type `user@ip` and the password when asked. After a login that works, answer `y` to *save this login for profile X?*.

**Write it yourself:**

```bash
cd tri-soc-testing
mkdir -p .config/credentials && chmod 700 .config/credentials
( umask 077; nano .config/credentials/<name>.env )   # the new file is mode 600 from the start
```

```ini
# login for profile <name> - keep private, never commit
FPGA_HOST=user@192.168.1.20
FPGA_PW=my ssh password
SUDO_PW=
```

| key | meaning |
|---|---|
| `FPGA_HOST` | `user@ip` of the FPGA PC. Empty = the FPGA is on this PC (no ssh). |
| `FPGA_PW` | ssh password. Empty = asked at every start. |
| `SUDO_PW` | sudo password on the FPGA PC, only if it differs from `FPGA_PW`. Empty = try `FPGA_PW`. Passwordless sudo needs nothing. |

Rules for the file:

- **Values are taken literally.** A value is everything after the first `=`, with no quotes and no `$` expansion. Spaces count as part of the password. Don't put a comment after a value.
- **Comments and blank lines:** lines starting with `#` and empty lines are skipped. Windows line endings (CRLF) are fine.
- **Permissions:** if the file is readable by others, it is set back to mode 600 at the next start.

### 3. Test it

```bash
./bringup.sh        # pick the profile
```

What you should see:

- `login from the credentials file of profile <name>: user@ip`
- `ssh connection up (reused by every pane and window, no more password prompts)`
- sudo: either `sudo needs no password on the FPGA PC`, or no sudo question at all (the stored password was accepted). You type nothing.

If something goes wrong:

- **Wrong or changed password:** the tool asks once and offers to save the new one.
- **To type the password every time again:** delete the login file.
- **Login failed:** check the host and password in the file, then run again.
- **To exit:** `Ctrl-b Q`, or `./fpga.sh stop`. This closes the ssh link.

Right now step 1 runs as part of the FPGA debug session, so after the login the tool goes on to start OpenOCD, GDB and gtkterm. `--check` does not use the login file.

### Checks without opening the login file

```bash
stat -c '%a %n' .config/credentials .config/credentials/*.env   # 700 for the folder, 600 for each file
git check-ignore -v .config/credentials/x.env profiles/x.mc     # both should be listed (ignored)
git status --short                                              # no .env or .mc files should show up
```

### Who can read the login file

| who | blocked? | by |
|---|---|---|
| git / GitHub | yes | `.gitignore` (`.config/`, `*.env`, `profiles/`) |
| Claude Code's Read / Edit tools | yes | `.claude/settings.json` in this folder |
| other users on this PC | yes | mode 600 on the file, 700 on the folder |
| shell commands and programs run as you | **no** | not covered. Don't paste the file anywhere. |

The password never appears on a command line. For the ssh login it goes to ssh through a short-lived script. sudo reads it from a file in RAM on the FPGA PC (`/dev/shm`), and that file is deleted when the session ends.
