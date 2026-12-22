@echo off
rem stereo_core 代價聚合（9x9）整張影像模擬：先產生串流向量（stream --aggr），再依序跑
rem   1. Tsukuba 左上 40x24、D=16、隨機空拍 / back-pressure（快速檢查）
rem   2. Tsukuba 384x288、D=16、隨機空拍 / back-pressure
rem   3. Teddy   450x375、D=128、隨機空拍 / back-pressure
rem   4. Cones   450x375、D=128、搜尋上限 47、連續輸入
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%

python -I ..\model\stereo_golden.py stream tsukuba vectors 16 40x24 --aggr || goto :err
python -I ..\model\stereo_golden.py stream tsukuba vectors 16 --aggr || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 --aggr || goto :err
python -I ..\model\stereo_golden.py stream cones vectors 128 --aggr --dlim 47 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 --aggr --uniq 8 --tex 40 || goto :err
python -I ..\model\stereo_golden.py stream tsukuba vectors 16 --uniq 16 --tex 2 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 --aggr --uniq 8 --tex 40 --lr || goto :err
python -I ..\model\stereo_golden.py stream tsukuba vectors 16 --lr || goto :err

call xvhdl --2008 ..\rtl\census5x5.vhd ..\rtl\hamming24.vhd ..\rtl\wta.vhd ..\rtl\line_buffer5.vhd ..\rtl\cost_aggr9.vhd ..\rtl\stereo_core.vhd tb_stereo_core.vhd || goto :err

call xelab tb_stereo_core -generic_top "D=16" -generic_top "AGGR=true" -generic_top "IN_FILE=vectors/tsukuba_40x24_in.txt" -generic_top "EXP_FILE=vectors/tsukuba_40x24_d16_aggr_exp.txt" -s aggr_small || goto :err
call xelab tb_stereo_core -generic_top "D=16" -generic_top "AGGR=true" -generic_top "IN_FILE=vectors/tsukuba_in.txt" -generic_top "EXP_FILE=vectors/tsukuba_d16_aggr_exp.txt" -s aggr_tsukuba || goto :err
call xelab tb_stereo_core -generic_top "D=128" -generic_top "AGGR=true" -generic_top "IN_FILE=vectors/teddy_in.txt" -generic_top "EXP_FILE=vectors/teddy_d128_aggr_exp.txt" -s aggr_teddy128 || goto :err
call xelab tb_stereo_core -generic_top "D=128" -generic_top "AGGR=true" -generic_top "IN_FILE=vectors/cones_in.txt" -generic_top "EXP_FILE=vectors/cones_d128_aggr_lim47_exp.txt" -generic_top "DLIM=47" -generic_top "STALL=false" -s aggr_cones128 || goto :err

call xelab tb_stereo_core -generic_top "D=128" -generic_top "AGGR=true" -generic_top "IN_FILE=vectors/teddy_in.txt" -generic_top "EXP_FILE=vectors/teddy_d128_aggr_u8_t40_exp.txt" -generic_top "UNIQ=8" -generic_top "TEX=40" -s filt_teddy128 || goto :err
call xelab tb_stereo_core -generic_top "D=16" -generic_top "IN_FILE=vectors/tsukuba_in.txt" -generic_top "EXP_FILE=vectors/tsukuba_d16_u16_t2_exp.txt" -generic_top "UNIQ=16" -generic_top "TEX=2" -s filt_tsukuba16 || goto :err
call xelab tb_stereo_core -generic_top "D=128" -generic_top "AGGR=true" -generic_top "IN_FILE=vectors/teddy_in.txt" -generic_top "EXP_FILE=vectors/teddy_d128_aggr_u8_t40_lr_exp.txt" -generic_top "UNIQ=8" -generic_top "TEX=40" -generic_top "LR=true" -s lr_teddy128 || goto :err
call xelab tb_stereo_core -generic_top "D=16" -generic_top "IN_FILE=vectors/tsukuba_in.txt" -generic_top "EXP_FILE=vectors/tsukuba_d16_lr_exp.txt" -generic_top "LR=true" -s lr_tsukuba16 || goto :err

call xsim aggr_small    -R
if "%1"=="small" goto :eof
call xsim aggr_tsukuba  -R
call xsim aggr_teddy128 -R
call xsim aggr_cones128 -R
call xsim filt_teddy128 -R
call xsim filt_tsukuba16 -R
call xsim lr_teddy128 -R
call xsim lr_tsukuba16 -R
goto :eof

:err
echo BUILD FAILED
exit /b 1
