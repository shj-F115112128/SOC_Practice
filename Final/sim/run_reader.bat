@echo off
rem DDR 讀取端模擬：ddr_reader + 2 顆 PingPong + AXI 記憶體模型（讀取延遲 24 clk、DDR 更新 45 / 1161 clk）
rem   BANK = 8 / 16 / 32 / 64，另跑一組 BANK = 32 加 20 %% 隨機空拍
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%
call xvhdl --2008 ..\rtl\pingpong_buf.vhd ..\rtl\ddr_reader.vhd axi_mem_bfm.vhd tb_ddr_reader.vhd || goto :err
for %%B in (8 16 32 64) do (
  call xelab tb_ddr_reader -generic_top "BANK=%%B" -s rd_%%B >nul || goto :err
  call xsim rd_%%B -R
)
call xelab tb_ddr_reader -generic_top "BANK=32" -generic_top "GAP_PCT=20" -s rd_32g >nul || goto :err
call xsim rd_32g -R
goto :eof
:err
echo BUILD FAILED
exit /b 1
