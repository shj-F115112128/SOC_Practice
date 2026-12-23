#!/bin/sh
# autostart.sh - 開機自動啟動（放在 SD 卡 FAT 分割區 stereo/ 資料夾，開機時由 /etc/init.d/sdauto 執行）
#
# 1. 載入 bitstream（stereo_ip + FPGA 校正 + 左右一致性檢查 + HDMI）
# 2. 載入 driver（UVC 攝影機、stereo.ko）
# 3. stereo_cam：開機自動對齊（-G，不需棋盤格）後開始 HDMI 顯示；程式結束（例如攝影機拔掉）3 秒後重新啟動
#
# 停用：在同一資料夾放一個名為 noauto 的檔案（Windows 也可以直接新增）
# 暫停（要用序列埠手動執行時）：touch /tmp/stop; killall stereo_cam
# 紀錄：/tmp/autostart.log
D=/run/media/mmcblk0p1/stereo
cd $D || exit 1
[ -f noauto ] && { echo "noauto: skipped"; exit 0; }
# network: direct cable to PC 192.168.178.225; stop DHCP (no server)
killall udhcpc 2>/dev/null; ifconfig eth0 192.168.178.50 netmask 255.255.255.0 up

mkdir -p /lib/firmware
cp stereo_lr.bin /lib/firmware/
echo 0 > /sys/class/fpga_manager/fpga0/flags
echo stereo_lr.bin > /sys/class/fpga_manager/fpga0/firmware
echo "fpga: $(cat /sys/class/fpga_manager/fpga0/state)"

lsmod | grep -q '^videobuf2_vmalloc' || insmod videobuf2-vmalloc.ko
lsmod | grep -q '^uvcvideo' || insmod uvcvideo.ko
lsmod | grep -q '^stereo ' || insmod stereo.ko

# 等兩台攝影機出現
for i in $(seq 1 20); do
	[ -e /dev/video0 ] && [ -e /dev/video1 ] && break
	sleep 1
done

while [ ! -f /tmp/stop ]; do
	./stereo_cam -L 0012 -m rect.bin -H -C -A -S 32 -G 10
	sleep 3
done
