# stereo_core out-of-context 合成（Zybo Z7-20：xc7z020clg400-1）
# 用法：vivado -mode batch -source synth_core.tcl -tclargs <D> <時脈週期 ns>
set D      [lindex $argv 0]
set PERIOD [lindex $argv 1]
if {$D eq ""}      { set D 128 }
if {$PERIOD eq ""} { set PERIOD 6.667 }

set here [file dirname [file normalize [info script]]]
set rtl  [file join $here .. rtl]
set out  [file join $here out_d$D]
file mkdir $out

read_vhdl -vhdl2008 [list \
  [file join $rtl census5x5.vhd] [file join $rtl hamming24.vhd] [file join $rtl wta.vhd] \
  [file join $rtl line_buffer5.vhd] [file join $rtl cost_aggr9.vhd] [file join $rtl stereo_core.vhd]]

synth_design -top stereo_core -part xc7z020clg400-1 -mode out_of_context -generic D=$D
create_clock -name clk -period $PERIOD [get_ports clk]
opt_design
place_design
route_design

report_utilization    -file [file join $out utilization.rpt]
report_timing_summary -file [file join $out timing.rpt]
report_power          -file [file join $out power.rpt]
puts "WNS = [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]"
