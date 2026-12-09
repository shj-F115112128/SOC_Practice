@echo off
chcp 65001 >nul
rem DDR 寫入端模擬：輸出 PingPong + ddr_writer + AXI 記憶體模型（寫入回應延遲 8 clk、DDR 更新 45 / 1161 clk）
rem   1. BANK = 32，產生端每 8 clk 一個 word（運算核心的速度）
rem   2. BANK = 32，產生端每 clk 一個 word（最快），記憶體 wready 20 %% 隨機空拍
rem   3. BANK = 8 / 64，170 KB（約一張 Teddy 視差圖）
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%
call xvhdl --2008 ..\rtl\pingpong_buf.vhd ..\rtl\ddr_writer.vhd axi_mem_bfm.vhd tb_ddr_writer.vhd || goto :err
call xelab tb_ddr_writer -generic_top "BANK=32" -s wr_32 >nul || goto :err
call xsim wr_32 -R
call xelab tb_ddr_writer -generic_top "BANK=32" -generic_top "PROD_PERIOD=1" -generic_top "WGAP_PCT=20" -s wr_32g >nul || goto :err
call xsim wr_32g -R
call xelab tb_ddr_writer -generic_top "BANK=8" -generic_top "NBYTES=168750" -s wr_8 >nul || goto :err
call xsim wr_8 -R
call xelab tb_ddr_writer -generic_top "BANK=64" -generic_top "NBYTES=168750" -s wr_64 >nul || goto :err
call xsim wr_64 -R
goto :eof
:err
echo BUILD FAILED
exit /b 1
