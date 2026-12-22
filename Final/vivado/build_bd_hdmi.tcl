# Zybo Z7-20 上板用 Block Design：Zynq PS + stereo_ip + HDMI 輸出
#   與 build_bd.tcl 相同的 PS + stereo_ip，另加 HDMI TX 顯示路徑：
#   DDR 畫面緩衝區 → HP1 → axi_vdma（MM2S，24-bit RGB）→ v_axi4s_vid_out ← v_tc（800 × 600 @ 60）
#   → rgb2dvi（Digilent）→ HDMI TX；像素時脈 40 MHz 由 clk_wiz 從 FCLK_CLK0 產生
#   axi_vdma 的暫存器接在 GP0（ARM 以 /dev/mem 設定），畫面緩衝區由 ARM 寫入
# 用法：vivado -mode batch -source build_bd_hdmi.tcl -tclargs <輸出資料夾> <FCLK MHz> <Digilent vivado-library 路徑>
#   vivado-library：https://github.com/Digilent/vivado-library（tag v2018.2-1），使用其中的 rgb2dvi
set out  [file normalize [lindex $argv 0]]
set fclk [lindex $argv 1]
if {$fclk eq ""} { set fclk 150 }
set diglib [file normalize [lindex $argv 2]]

set here [file dirname [file normalize [info script]]]
set rtl  [file normalize [file join $here .. rtl]]
set_param board.repoPaths [list [file join $here board]]

create_project stereo_zybo [file join $out proj] -part xc7z020clg400-1 -force
set_property ip_repo_paths [list $diglib] [current_project]
update_ip_catalog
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

# ---------------- HDMI 輸出 ----------------
set_property CONFIG.PCW_USE_S_AXI_HP1 {1} $ps
set_property CONFIG.PCW_S_AXI_HP1_DATA_WIDTH {64} $ps
set fclk0 [get_bd_pins ps7/FCLK_CLK0]
set rst   [get_bd_cells -filter {VLNV =~ *proc_sys_reset*}]
set arstn [get_bd_pins $rst/peripheral_aresetn]

set vdma [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_vdma:6.3 vdma]
set_property -dict [list CONFIG.c_include_s2mm {0} CONFIG.c_num_fstores {1} CONFIG.c_m_axis_mm2s_tdata_width {24} \
  CONFIG.c_m_axi_mm2s_data_width {64} CONFIG.c_mm2s_max_burst_length {32} CONFIG.c_mm2s_linebuffer_depth {1024} \
  CONFIG.c_mm2s_genlock_mode {0} CONFIG.c_include_mm2s_dre {0} CONFIG.c_use_mm2s_fsync {0}] $vdma

set cw [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 pixclk]
set_property -dict [list CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {40.000} \
  CONFIG.RESET_TYPE {ACTIVE_LOW} CONFIG.USE_LOCKED {true}] $cw

set vtc [create_bd_cell -type ip -vlnv xilinx.com:ip:v_tc:6.1 vtc]
set_property -dict [list CONFIG.HAS_AXI4_LITE {false} CONFIG.enable_detection {false} CONFIG.enable_generation {true} \
  CONFIG.VIDEO_MODE {800x600p}] $vtc

set vo [create_bd_cell -type ip -vlnv xilinx.com:ip:v_axi4s_vid_out:4.0 vid_out]
set_property -dict [list CONFIG.C_HAS_ASYNC_CLK {1} CONFIG.C_S_AXIS_VIDEO_FORMAT {2} CONFIG.C_ADDR_WIDTH {11}] $vo

set dvi [create_bd_cell -type ip -vlnv digilentinc.com:ip:rgb2dvi:1.4 rgb2dvi]
set_property -dict [list CONFIG.kClkPrimitive {MMCM} CONFIG.kClkRange {3} CONFIG.kRstActiveHigh {false} \
  CONFIG.kGenerateSerialClk {true}] $dvi

set one [create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 one]

# 時脈與重置
connect_bd_net $fclk0 [get_bd_pins pixclk/clk_in1]
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins pixclk/resetn]
set pclk [get_bd_pins pixclk/clk_out1]
connect_bd_net $pclk [get_bd_pins vtc/clk] [get_bd_pins vid_out/vid_io_out_clk] [get_bd_pins rgb2dvi/PixelClk]
set inv [create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 not_locked]
set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {not}] $inv
connect_bd_net [get_bd_pins pixclk/locked] [get_bd_pins vtc/resetn] [get_bd_pins rgb2dvi/aRst_n] \
  [get_bd_pins not_locked/Op1]
connect_bd_net [get_bd_pins not_locked/Res] [get_bd_pins vid_out/vid_io_out_reset]
connect_bd_net [get_bd_pins one/dout] [get_bd_pins vtc/clken] [get_bd_pins vid_out/aclken] \
  [get_bd_pins vid_out/vid_io_out_ce]
connect_bd_net $fclk0 [get_bd_pins vdma/m_axis_mm2s_aclk] [get_bd_pins vid_out/aclk]
connect_bd_net $arstn [get_bd_pins vid_out/aresetn]

# 資料路徑
connect_bd_intf_net [get_bd_intf_pins vdma/M_AXIS_MM2S] [get_bd_intf_pins vid_out/video_in]
connect_bd_intf_net [get_bd_intf_pins vtc/vtiming_out] [get_bd_intf_pins vid_out/vtiming_in]
connect_bd_net [get_bd_pins vid_out/vtg_ce] [get_bd_pins vtc/gen_clken]
connect_bd_intf_net [get_bd_intf_pins vid_out/vid_io_out] [get_bd_intf_pins rgb2dvi/RGB]
create_bd_intf_port -mode Master -vlnv digilentinc.com:interface:tmds_rtl:1.0 hdmi_tx
connect_bd_intf_net [get_bd_intf_pins rgb2dvi/TMDS] [get_bd_intf_ports hdmi_tx]

# VDMA 暫存器 ← GP0；VDMA 讀取 → HP1
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
  -config {Master "/ps7/M_AXI_GP0" intc_ip "Auto" Clk_xbar "Auto" Clk_master "Auto" Clk_slave "Auto"} \
  [get_bd_intf_pins vdma/S_AXI_LITE]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
  -config {Master "/vdma/M_AXI_MM2S" intc_ip "New AXI Interconnect" Clk_xbar "Auto" Clk_master "Auto" Clk_slave "Auto"} \
  [get_bd_intf_pins ps7/S_AXI_HP1]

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
add_files -fileset constrs_1 -norecurse [file join $here hdmi.xdc]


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
