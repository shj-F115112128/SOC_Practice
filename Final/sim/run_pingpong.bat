@echo off
rem pingpong_buf 單元測試：BANK = 1 / 2 / 16 / 64（1、2 是讀寫指標最容易出錯的極端情況）
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%
call xvhdl --2008 ..\rtl\pingpong_buf.vhd tb_pingpong.vhd || goto :err
for %%B in (1 2 16 64) do (
  call xelab tb_pingpong -generic_top "BANK=%%B" -s pp_%%B >nul || goto :err
  call xsim pp_%%B -R
)
goto :eof
:err
echo BUILD FAILED
exit /b 1
