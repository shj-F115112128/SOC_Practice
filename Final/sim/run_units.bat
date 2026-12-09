@echo off
rem census5x5 / hamming24 / wta 單元模擬（Vivado 2018.2 xsim）
rem 先在 model\ 執行 python stereo_golden.py vectors ..\sim\vectors 產生測試向量
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%

call xvhdl --2008 ..\rtl\census5x5.vhd ..\rtl\hamming24.vhd ..\rtl\wta.vhd tb_census.vhd tb_hamming.vhd tb_wta.vhd || goto :err

call xelab tb_census  -s census_sim  || goto :err
call xelab tb_hamming -s hamming_sim || goto :err
call xelab tb_wta -generic_top "D=16" -generic_top "VEC_FILE=vectors/wta_d16.txt" -s wta16_sim || goto :err
call xelab tb_wta -generic_top "D=64" -generic_top "VEC_FILE=vectors/wta_d64.txt" -s wta64_sim || goto :err
call xelab tb_wta -generic_top "D=128" -generic_top "VEC_FILE=vectors/wta_d128.txt" -s wta128_sim || goto :err

call xsim census_sim  -R
call xsim hamming_sim -R
call xsim wta16_sim   -R
call xsim wta64_sim   -R
call xsim wta128_sim  -R
goto :eof

:err
echo BUILD FAILED
exit /b 1
