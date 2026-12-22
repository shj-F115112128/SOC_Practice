@echo off
chcp 65001 >nul
rem stereo_ip 校正模式模擬：未校正左右圖與查表從 AXI 記憶體模型讀入，校正後左右圖與視差逐像素和 golden model 比對
rem   1. 48x32（快速檢查）
rem   2. 320x240，模擬查表（每列最多用到 30 列原圖），記憶體讀取、寫入各 20 %% 隨機空拍
rem   3. 320x240，原圖列快取改成 K = 32（接近滿），記憶體不空拍（量測效能）
rem   每組連跑 4 次：一般、MIRROR、一般、不校正；D = 128、9x9 代價聚合
setlocal
cd /d %~dp0
set PATH=C:\Xilinx\Vivado\2018.2\bin;%PATH%

python -I ..\model\rect_golden.py memimg vectors 48 32 || goto :err
python -I ..\model\rect_golden.py memimg vectors 320 240 || goto :err

call xvhdl --2008 ..\rtl\census5x5.vhd ..\rtl\hamming24.vhd ..\rtl\wta.vhd ..\rtl\line_buffer5.vhd ..\rtl\cost_aggr9.vhd ..\rtl\stereo_core.vhd ^
  ..\rtl\pingpong_buf.vhd ..\rtl\ddr_reader.vhd ..\rtl\ddr_writer.vhd ..\rtl\stereo_regs.vhd ..\rtl\rect_unit.vhd ..\rtl\stereo_ip.vhd ^
  axi_mem_bfm.vhd tb_stereo_rect.vhd || goto :err

call xelab tb_stereo_rect -s rect_small >nul || goto :err
call xelab tb_stereo_rect -generic_top "MEM_FILE=vectors/rect_320x240_mem.txt" -generic_top "EXP_FILE=vectors/rect_320x240_exp.txt" ^
  -generic_top "W=320" -generic_top "H=240" -generic_top "GAP_PCT=20" -generic_top "WGAP_PCT=20" -s rect_320_gap >nul || goto :err
call xelab tb_stereo_rect -generic_top "MEM_FILE=vectors/rect_320x240_mem.txt" -generic_top "EXP_FILE=vectors/rect_320x240_exp.txt" ^
  -generic_top "W=320" -generic_top "H=240" -generic_top "RECT_K=32" -s rect_320_k32 >nul || goto :err

call xsim rect_small -R
if "%1"=="small" goto :eof
call xsim rect_320_gap -R
call xsim rect_320_k32 -R
goto :eof

:err
echo BUILD FAILED
exit /b 1
