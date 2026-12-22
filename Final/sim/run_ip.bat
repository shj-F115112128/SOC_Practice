@echo off
chcp 65001 >nul
rem stereo_ip 整張影像模擬：CPU 經 AXI4-Lite 控制，影像從 AXI 記憶體模型讀入、視差寫回，逐像素和 golden model 比對
rem   1. Tsukuba 左上 40x24（快速檢查）
rem   2. Tsukuba 384x288，記憶體讀取、寫入各 20 %% 隨機空拍
rem   3. Teddy   450x375，記憶體不空拍（量測效能）
rem   4. Teddy   450x375，AGG.AGGR = 1（9x9 代價聚合）、AGG.DLIM = 63，記憶體讀取、寫入各 20 %% 隨機空拍
rem   每組連跑 2 次（測重新啟動、PPA 計數器清除）；D = 128
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%

python -I ..\model\stereo_golden.py stream tsukuba vectors 128 40x24 || goto :err
python -I ..\model\stereo_golden.py stream tsukuba vectors 128 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 --aggr --dlim 63 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 --aggr --dlim 63 --uniq 8 --tex 40 || goto :err
python -I ..\model\stereo_golden.py stream teddy vectors 128 --aggr --uniq 8 --tex 40 --lr || goto :err
python -I ..\model\stereo_golden.py memimg tsukuba vectors 0x10000 0x40000 40x24 || goto :err
python -I ..\model\stereo_golden.py memimg tsukuba vectors 0x10000 0x40000 || goto :err
python -I ..\model\stereo_golden.py memimg teddy vectors 0x10000 0x40000 || goto :err

call xvhdl --2008 ..\rtl\census5x5.vhd ..\rtl\hamming24.vhd ..\rtl\wta.vhd ..\rtl\line_buffer5.vhd ..\rtl\cost_aggr9.vhd ..\rtl\stereo_core.vhd ^
  ..\rtl\pingpong_buf.vhd ..\rtl\ddr_reader.vhd ..\rtl\ddr_writer.vhd ..\rtl\stereo_regs.vhd ..\rtl\stereo_ip.vhd ^
  axi_mem_bfm.vhd tb_stereo_ip.vhd || goto :err

call xelab tb_stereo_ip -s ip_small >nul || goto :err
call xelab tb_stereo_ip -generic_top "MEM_FILE=vectors/tsukuba_mem.txt" -generic_top "EXP_FILE=vectors/tsukuba_d128_exp.txt" ^
  -generic_top "W=384" -generic_top "H=288" -generic_top "GAP_PCT=20" -generic_top "WGAP_PCT=20" -s ip_tsukuba >nul || goto :err
call xelab tb_stereo_ip -generic_top "MEM_FILE=vectors/teddy_mem.txt" -generic_top "EXP_FILE=vectors/teddy_d128_exp.txt" ^
  -generic_top "W=450" -generic_top "H=375" -s ip_teddy >nul || goto :err
call xelab tb_stereo_ip -generic_top "MEM_FILE=vectors/teddy_mem.txt" -generic_top "EXP_FILE=vectors/teddy_d128_aggr_lim63_exp.txt" ^
  -generic_top "W=450" -generic_top "H=375" -generic_top "GAP_PCT=20" -generic_top "WGAP_PCT=20" -generic_top "AGGR=true" -generic_top "DLIM=63" -s ip_teddy_aggr >nul || goto :err

call xelab tb_stereo_ip -generic_top "MEM_FILE=vectors/teddy_mem.txt" -generic_top "EXP_FILE=vectors/teddy_d128_aggr_lim63_u8_t40_exp.txt" ^
  -generic_top "W=450" -generic_top "H=375" -generic_top "GAP_PCT=20" -generic_top "WGAP_PCT=20" -generic_top "AGGR=true" -generic_top "DLIM=63" ^
  -generic_top "UNIQ=8" -generic_top "TEX=40" -s ip_teddy_filt >nul || goto :err
call xelab tb_stereo_ip -generic_top "MEM_FILE=vectors/teddy_mem.txt" -generic_top "EXP_FILE=vectors/teddy_d128_aggr_u8_t40_lr_exp.txt" ^
  -generic_top "W=450" -generic_top "H=375" -generic_top "GAP_PCT=20" -generic_top "WGAP_PCT=20" -generic_top "AGGR=true" ^
  -generic_top "UNIQ=8" -generic_top "TEX=40" -generic_top "LR=true" -s ip_teddy_lr >nul || goto :err

call xsim ip_small -R
if "%1"=="small" goto :eof
call xsim ip_tsukuba -R
call xsim ip_teddy -R
call xsim ip_teddy_aggr -R
call xsim ip_teddy_filt -R
call xsim ip_teddy_lr -R
goto :eof

:err
echo BUILD FAILED
exit /b 1
