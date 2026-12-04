#Version: 1.0
#Version: Prodigy_Player_Pro_RunTime 2025.2
#Prj Path: /home/s2c_testuser/software_testing/atul.prj
puts "add board, the board name is s800, the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"] " 
add_board -ip 192.168.1.6 -name s800 

puts ""
puts "set current board to s800 " 
set_current_board -n s800

puts ""
puts "set current board to s800 " 
set_current_board -n s800
puts "set global clock setting start, the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"] " 
set_clock_source 1 internal
set_clock_source 2 internal
set_clock_source 3 internal
set_clock_source 4 internal
set_clock_source 5 internal
set_clock_source 6 internal
set_clock_source 7 internal
set_clock_source 8 internal
set_clock_source 9 internal
set_clock_source 10 internal
set_clock_source 11 internal
set_clock_source 12 internal
set_clock_source 13 internal
set_clock_source 14 internal
set_clock_source 15 internal
set_clock_source 16 internal
set_clock_source 17 internal
set_clock_source 18 internal
puts "set global clock setting end,   the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 

puts ""
puts "set current board to s800 " 
set_current_board -n s800
puts "set clock net setting start, the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 
set_output_clock_source -c 1 -r 1 -s 1
set_output_clock_source -c 1 -r 2 -s 2
set_output_clock_source -c 1 -r 3 -s 3
set_output_clock_source -c 1 -r 4 -s 4
set_output_clock_source -c 1 -r 5 -s 5
set_output_clock_source -c 1 -r 6 -s 6
set_output_clock_source -c 2 -r 1 -s 1
set_output_clock_source -c 2 -r 2 -s 2
set_output_clock_source -c 2 -r 3 -s 3
set_output_clock_source -c 2 -r 4 -s 4
set_output_clock_source -c 2 -r 5 -s 5
set_output_clock_source -c 2 -r 6 -s 6
set_output_clock_source -c 3 -r 1 -s 1
set_output_clock_source -c 3 -r 2 -s 2
set_output_clock_source -c 3 -r 3 -s 3
set_output_clock_source -c 3 -r 4 -s 4
set_output_clock_source -c 3 -r 5 -s 5
set_output_clock_source -c 3 -r 6 -s 6
set_output_clock_source -c 4 -r 1 -s 1
set_output_clock_source -c 4 -r 2 -s 2
set_output_clock_source -c 4 -r 3 -s 3
set_output_clock_source -c 4 -r 4 -s 4
set_output_clock_source -c 4 -r 5 -s 5
set_output_clock_source -c 4 -r 6 -s 6
puts "set clock net setting end,   the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 

puts ""
puts "set current board to s800 " 
set_current_board -n s800

puts ""
puts "set current board to s800 " 
set_current_board -n s800
puts "config fpga start, the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 
set_fpga_alias 1 sgy
config_fpga 1 /home/s2c_testuser/software_testing/trisoc_v9.0.1.pdi
puts "config fpga end,   the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 

puts ""
puts "set current board to s800 " 
set_current_board -n s800
puts "reset generate start, the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 
set_reset_source 1 internal
set_reset_idle_level 1 0
generate_reset_pulse 1 
set_reset_source 2 internal
set_reset_idle_level 2 0
generate_reset_pulse 2 
set_reset_source 3 internal
set_reset_idle_level 3 0
generate_reset_pulse 3 
set_reset_source 4 internal
set_reset_idle_level 4 0
generate_reset_pulse 4 
set_reset_source 5 internal
set_reset_idle_level 5 0
generate_reset_pulse 5 
set_reset_source 6 internal
set_reset_idle_level 6 0
generate_reset_pulse 6 
puts "reset generate end,   the time is [clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"]" 
