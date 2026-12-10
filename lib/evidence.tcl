# SPDX-License-Identifier: MIT
#
# lib/evidence.tcl - debug-module evidence for a hart that does not halt (RISC-V debug spec 0.13 / 1.0 register map).
# Used by lib/evidence.sh (./bringup.sh -> 4); can also be run by hand as shown below.
# Run after 'init' (the target may fail to examine - the raw DMI accesses below still work):
#   openocd -f ev_base.cfg -c init -c "set EV_ADDRS {0x1000 0x80000000}" -f evidence.tcl -c "ev_all; shutdown"
# Every result is one line:  EV <key> <value>   (value 0x... or ERROR:<message>). Nothing here writes memory.

if {![info exists EV_ADDRS]} { set EV_ADDRS {0x1000} }

proc ev {k v} { echo "EV $k $v" }
proc rd {a} { return [riscv dmi_read $a] }
proc wr {a v} { riscv dmi_write $a [format 0x%08x $v] }
proc try_rd {k a} {                       ;# read one DM register, log value or error
	if {[catch {set v [rd $a]} e]} { ev $k "ERROR:[string map {"\n" " "} $e]"; return "" }
	ev $k $v; return $v
}
proc try_wr {k a v} { if {[catch {wr $a $v} e]} { ev $k "ERROR:[string map {"\n" " "} $e]" } }
proc sel {h} { expr {(($h & 0x3ff) << 16) | ((($h >> 10) & 0x3ff) << 6) | 1} }   ;# dmcontrol hartsel + dmactive

set DMC 0x10; set DMS 0x11; set HINFO 0x12; set ACS 0x16; set CMD 0x17; set HSUM 0x40
set SBCS 0x38; set SBA0 0x39; set SBD0 0x3c

proc ev_regs {} {                                         ;# E1: the DM as found
	global DMC DMS HINFO ACS HSUM SBCS
	try_wr e1_dmactive $DMC 1
	try_rd e1_dmcontrol $DMC; try_rd e1_dmstatus $DMS; try_rd e1_hartinfo $HINFO
	try_rd e1_abstractcs $ACS; try_rd e1_haltsum0 $HSUM; try_rd e1_sbcs $SBCS
}

proc ev_hartsel {} {                                      ;# E2: how many hartsel bits stick
	global DMC
	try_wr e2_write $DMC 0x03ffffc1
	try_rd e2_dmcontrol_allones $DMC
	try_wr e2_restore $DMC 1
}

proc ev_halt {h} {                                        ;# E3: resume, then plain halt request on hart h
	global DMC DMS
	set s [sel $h]
	try_wr e3_h${h}_select $DMC $s
	try_rd e3_h${h}_dmstatus_selected $DMS
	try_wr e3_h${h}_resumereq $DMC [expr {$s | 0x40000000}]; sleep 100
	try_rd e3_h${h}_dmstatus_after_resume $DMS
	try_wr e3_h${h}_clear1 $DMC $s
	try_wr e3_h${h}_haltreq $DMC [expr {$s | 0x80000000}]
	sleep 10;  try_rd e3_h${h}_dmstatus_halt_10ms $DMS
	sleep 990; try_rd e3_h${h}_dmstatus_halt_1s $DMS
	try_wr e3_h${h}_clear2 $DMC $s
}

proc ev_abstract {h} {                                    ;# E4: abstract command 'read dpc' (needs a halted hart)
	global DMC ACS CMD
	set s [sel $h]
	try_wr e4_h${h}_select $DMC $s
	try_wr e4_h${h}_cmd $CMD 0x002207b1;  sleep 50        ;# access register, aarsize=32, transfer, regno = dpc (0x7b1)
	try_rd e4_h${h}_abstractcs $ACS
	try_wr e4_h${h}_clear_cmderr $ACS 0x700
}

proc ev_resethalt {} {                                    ;# E5: SoC reset with the halt request held
	global DMC DMS
	try_wr e5_reset_with_haltreq $DMC 0x80000003; sleep 300
	try_wr e5_release_keep_haltreq $DMC 0x80000001; sleep 300
	try_rd e5_dmstatus $DMS
	try_wr e5_clear $DMC 1
}

proc ev_resethaltreq {} {                                 ;# E6: setresethaltreq + ndmreset
	global DMC DMS
	try_wr e6_setresethaltreq $DMC 0x00000009; sleep 50
	try_wr e6_ndmreset $DMC 0x00000003; sleep 300
	try_wr e6_release $DMC 0x00000001; sleep 300
	try_rd e6_dmstatus $DMS
	try_wr e6_clrresethaltreq $DMC 0x00000005
	try_wr e6_clear $DMC 1
}

proc ev_hartreset {} {                                    ;# E7: is hartreset implemented (bit 29 sticks)?
	global DMC
	try_wr e7_hartreset $DMC 0x20000001
	try_rd e7_dmcontrol_readback $DMC
	try_wr e7_clear $DMC 1; sleep 100
}

proc ev_sba {} {                                          ;# E8: read-only system-bus reads (only with 32-bit SBA)
	global SBCS SBA0 SBD0 EV_ADDRS
	set c [try_rd e8_sbcs $SBCS]
	if {$c eq ""} { ev e8_skipped "sbcs not readable"; return }
	set asize [expr {($c >> 5) & 0x7f}]
	if {$asize == 0 || !($c & 0x4)} { ev e8_skipped "no 32-bit system bus access (sbasize=$asize)"; return }
	foreach a $EV_ADDRS {
		set k [format e8_%x $a]
		try_wr ${k}_clear_errors $SBCS [expr {(1 << 22) | (7 << 12)}]
		try_wr ${k}_setup $SBCS [expr {(1 << 20) | (2 << 17)}]     ;# sbreadonaddr, sbaccess = 32 bit
		try_wr ${k}_address $SBA0 $a; sleep 50
		try_rd ${k}_sbcs $SBCS
		try_rd ${k}_sbdata0 $SBD0
	}
	try_wr e8_clear_errors $SBCS [expr {(1 << 22) | (7 << 12)}]
}

proc ev_restore {} {                                      ;# leave every hart running, DM idle
	global DMC
	foreach h {0 1} { set s [sel $h]; catch { wr $DMC [expr {$s | 0x40000000}] }; sleep 50; catch { wr $DMC $s } }
	catch { wr $DMC 1 }
	ev end_restored 0x1
}

proc ev_all {} {
	ev start [expr {[catch {clock seconds} t] ? 0 : $t}]
	ev_regs; ev_hartsel
	foreach h {0 1} { ev_halt $h; ev_abstract $h }
	ev_resethalt; ev_resethaltreq; ev_hartreset; ev_sba; ev_restore
	ev done [expr {[catch {clock seconds} t] ? 0 : $t}]
}
