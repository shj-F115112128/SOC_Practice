# Zybo Z7-20 上板用 Block Design：Zynq PS + stereo_ip
#   GP0（M_AXI_GP0）→ stereo_ip 暫存器（s_axi）
#   stereo_ip（m_axi，64 bit）→ HP0（S_AXI_HP0）→ DDR
#   stereo_ip irq → IRQ_F2P[0]（GIC ID 61）
#   FCLK_CLK0 = aclk
# 用法：vivado -mode batch -source build_bd.tcl -tclargs <輸出資料夾> [FCLK MHz]
#   產生 <輸出資料夾>/stereo_zybo.bit、stereo_zybo.hdf、timing.rpt、utilization.rpt
set out  [file normalize [lindex $argv 0]]
set fclk [lindex $argv 1]
if {$fclk eq ""} { set fclk 150 }

set here [file dirname [file normalize [info script]]]
set rtl  [file normalize [file join $here .. rtl]]
set_param board.repoPaths [list [file join $here board]]

create_project stereo_zybo [file join $out proj] -part xc7z020clg400-1 -force
set_property board_part digilentinc.com:zybo-z7-20:part0:1.0 [current_project]
set_property target_language VHDL [current_project]
add_files [list \
  [file join $rtl census5x5.vhd] [file join $rtl hamming24.vhd] [file join $rtl wta.vhd] \
  [file join $rtl line_buffer5.vhd] [file join $rtl cost_aggr9.vhd] [file join $rtl stereo_core.vhd] \
  [file join $rtl pingpong_buf.vhd] [file join $rtl ddr_reader.vhd] [file join $rtl ddr_writer.vhd] \
  [file join $rtl stereo_regs.vhd] [file join $rtl rect_unit.vhd] [file join $rtl stereo_ip.vhd]]
update_compile_order -fileset sources_1

create_bd_design system

# Zynq PS：套用 Zybo Z7-20 預設（DDR3、MIO、UART1）
set ps [create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 ps7]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
  -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} $ps
set_property CONFIG.PCW_USE_S_AXI_HP0 {1} $ps
set_property CONFIG.PCW_S_AXI_HP0_DATA_WIDTH {64} $ps
set_property CONFIG.PCW_USE_FABRIC_INTERRUPT {1} $ps
set_property CONFIG.PCW_IRQ_F2P_INTR {1} $ps
set_property CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $fclk $ps

# stereo_ip（模組參考，D = 128）
set ip [create_bd_cell -type module -reference stereo_ip stereo]

# GP0 → s_axi；m_axi → HP0（自動加 interconnect、reset）
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
  -config {Master "/ps7/M_AXI_GP0" intc_ip "New AXI Interconnect" Clk_xbar "Auto" Clk_master "Auto" Clk_slave "Auto"} \
  [get_bd_intf_pins stereo/s_axi]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
  -config {Master "/stereo/m_axi" intc_ip "New AXI Interconnect" Clk_xbar "Auto" Clk_master "Auto" Clk_slave "Auto"} \
  [get_bd_intf_pins ps7/S_AXI_HP0]
connect_bd_net [get_bd_pins stereo/irq] [get_bd_pins ps7/IRQ_F2P]

assign_bd_address
puts "ADDRMAP:"
foreach s [get_bd_addr_segs -of_objects [get_bd_addr_spaces]] {
  puts "  $s  [get_property OFFSET $s]  [get_property RANGE $s]"
}
puts "FCLK0 actual = [get_property CONFIG.PCW_ACT_FPGA0_PERIPHERAL_FREQMHZ $ps] MHz"
validate_bd_design
save_bd_design

make_wrapper -files [get_files system.bd] -top
add_files -norecurse [file join $out proj stereo_zybo.srcs sources_1 bd system hdl system_wrapper.vhd]
set_property top system_wrapper [current_fileset]
update_compile_order -fileset sources_1

launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
open_run impl_1
report_timing_summary -file [file join $out timing.rpt]
report_utilization    -file [file join $out utilization.rpt]
report_utilization -hierarchical -file [file join $out utilization_hier.rpt]
report_power          -file [file join $out power.rpt]
puts "WNS = [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]"
puts "WHS = [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]"

set impl [get_property DIRECTORY [get_runs impl_1]]
file copy -force [file join $impl system_wrapper.bit] [file join $out stereo_zybo.bit]
write_hwdef -force -file [file join $out stereo_zybo.hdf]
