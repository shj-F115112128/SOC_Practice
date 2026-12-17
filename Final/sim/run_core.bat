@echo off
rem stereo_core 整張影像模擬：先產生串流向量，再依序跑
rem   1. Tsukuba 左上 40x24、D=16、隨機空拍 / back-pressure（快速檢查）
rem   2. Tsukuba 384x288、D=16、隨機空拍 / back-pressure
rem   3. Teddy   450x375、D=64、連續輸入
rem   4. Teddy   450x375、D=128（專案採用值）、隨機空拍 / back-pressure
rem   5. Cones   450x375、D=128、連續輸入
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%

python -I ..\model\stereo_golden.py stream tsukuba vectors 16 40x24 || goto :err
python -I ..\model\stereo_golden.py stream tsukuba vectors 16 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 64 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 || goto :err
python -I ..\model\stereo_golden.py stream cones vectors 128 || goto :err

call xvhdl --2008 ..\rtl\census5x5.vhd ..\rtl\hamming24.vhd ..\rtl\wta.vhd ..\rtl\line_buffer5.vhd ..\rtl\cost_aggr9.vhd ..\rtl\stereo_core.vhd tb_stereo_core.vhd || goto :err

call xelab tb_stereo_core -generic_top "D=16" -generic_top "IN_FILE=vectors/tsukuba_40x24_in.txt" -generic_top "EXP_FILE=vectors/tsukuba_40x24_d16_exp.txt" -s core_small || goto :err
call xelab tb_stereo_core -generic_top "D=16" -generic_top "IN_FILE=vectors/tsukuba_in.txt" -generic_top "EXP_FILE=vectors/tsukuba_d16_exp.txt" -s core_tsukuba || goto :err
call xelab tb_stereo_core -generic_top "D=64" -generic_top "IN_FILE=vectors/teddy_in.txt" -generic_top "EXP_FILE=vectors/teddy_d64_exp.txt" -generic_top "STALL=false" -s core_teddy || goto :err
call xelab tb_stereo_core -generic_top "D=128" -generic_top "IN_FILE=vectors/teddy_in.txt" -generic_top "EXP_FILE=vectors/teddy_d128_exp.txt" -s core_teddy128 || goto :err
call xelab tb_stereo_core -generic_top "D=128" -generic_top "IN_FILE=vectors/cones_in.txt" -generic_top "EXP_FILE=vectors/cones_d128_exp.txt" -generic_top "STALL=false" -s core_cones128 || goto :err

call xsim core_small   -R
if "%1"=="small" goto :eof
call xsim core_tsukuba -R
call xsim core_teddy   -R
call xsim core_teddy128 -R
call xsim core_cones128 -R
goto :eof

:err
echo BUILD FAILED
exit /b 1
