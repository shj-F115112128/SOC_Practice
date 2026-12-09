# 用 xsct 經 JTAG 下載並執行上板測試
# 用法：xsct run_board.tcl <cable> <bit> <ps7_init.tcl> <elf> <資料夾> <場景> <寬> <高> <次數> <輸出 .bin>
#   cable：JTAG cable 名稱的一部分（例如 Zybo 的序號 210351BD5F15），同時接兩塊板時用來選板
#   資料夾內需有 <場景>_L.bin、<場景>_R.bin、<場景>_d128_exp.bin（stereo_golden.py bin 產生）
foreach {cable bit init elf dir scene w h runs out} $argv break
set n [expr {$w * $h}]
proc sel {pat} {
  global cable
  targets -set -nocase -filter "name =~ \"$pat\" && jtag_cable_name =~ \"*$cable*\""
}

connect
sel "APU*"
rst -system
after 1000
sel "xc7z020*"
fpga -file $bit
sel "APU*"
source $init
ps7_init
ps7_post_config
sel "*Cortex-A9*#0"
dow $elf
dow -data [file join $dir ${scene}_L.bin]        0x10000000
dow -data [file join $dir ${scene}_R.bin]        0x10100000
dow -data [file join $dir ${scene}_d128_exp.bin] 0x10300000
mwr 0x10400000 [list 0x53544552 $w $h $runs]
con
after 8000
stop
mrd -bin -file $out 0x10200000 [expr {($n + 3) / 4}]
puts "READBACK $out"
