# 用 xsct 建立 bare-metal 測試程式（SDK 2018.2）
# 用法：xsct build_sw.tcl <工作區> <stereo_zybo.hdf>
#   產生 <工作區>/stereo_test/Debug/stereo_test.elf，<工作區>/hw0/ps7_init.tcl
set ws  [file normalize [lindex $argv 0]]
set hdf [file normalize [lindex $argv 1]]
set src [file dirname [file normalize [info script]]]

file delete -force $ws
file mkdir $ws
setws $ws
createhw  -name hw0  -hwspec $hdf
createbsp -name bsp0 -hwproject hw0 -proc ps7_cortexa9_0 -os standalone
createapp -name stereo_test -hwproject hw0 -bsp bsp0 -proc ps7_cortexa9_0 -os standalone \
  -lang C -app {Empty Application}
file copy -force [file join $src stereo_test.c] [file join $ws stereo_test src]
projects -build
puts "ELF = [file join $ws stereo_test Debug stereo_test.elf]"
