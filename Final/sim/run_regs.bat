@echo off
chcp 65001 >nul
rem stereo_regs 單元模擬：AXI4-Lite Slave、PPA 計數器讀回、中斷
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%
call xvhdl --2008 ..\rtl\stereo_regs.vhd tb_stereo_regs.vhd || goto :err
call xelab tb_stereo_regs -s regs_sim >nul || goto :err
call xsim regs_sim -R
goto :eof
:err
echo BUILD FAILED
exit /b 1
