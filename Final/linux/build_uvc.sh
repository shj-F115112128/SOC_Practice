#!/bin/bash
# 在 HW4 的 kernel 原始碼（~/hw4/linux，與板上 kernel 相同版本與組態）編出 UVC 攝影機驅動程式模組
#   板上 kernel 已內建 USB host 與 V4L2，只缺 uvcvideo 與 videobuf2-vmalloc，改成模組（=m）編譯，
#   不改任何內建（=y）選項，因此 vermagic 與符號 CRC 都和板上 kernel 相同
#   輸出：~/hw4/uvc/videobuf2-vmalloc.ko、~/hw4/uvc/uvcvideo.ko
set -e
export PATH=$HOME/hw4/bin:$PATH
K=$HOME/hw4/linux
MK="make ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf- HOSTCC=gcc-9 -j8"
cd $K

[ -f .config.before_uvc ] || cp .config .config.before_uvc
./scripts/config --enable MEDIA_USB_SUPPORT --module USB_VIDEO_CLASS --module VIDEOBUF2_VMALLOC
$MK olddefconfig >/dev/null
echo "== .config 中改成 =y / =m 的項目（只應有 UVC 相關）"
diff .config.before_uvc .config | grep -E '^> CONFIG_' || true

$MK prepare modules_prepare >/dev/null
$MK M=drivers/media/v4l2-core modules >/dev/null 2>&1
# uvcvideo 用到 videobuf2-vmalloc 匯出的符號，帶入它的 Module.symvers，CRC 才會寫進 uvcvideo.ko
$MK M=drivers/media/usb/uvc KBUILD_EXTRA_SYMBOLS=$K/drivers/media/v4l2-core/Module.symvers modules 2>&1 \
  | grep -E 'WARNING|ERROR|Error' || true

mkdir -p $HOME/hw4/uvc
cp drivers/media/v4l2-core/videobuf2-vmalloc.ko drivers/media/usb/uvc/uvcvideo.ko $HOME/hw4/uvc/
echo "== 模組"
for m in $HOME/hw4/uvc/*.ko; do
  echo "$(basename $m): $(stat -c %s $m) bytes, $(modinfo -F vermagic $m), depends=$(modinfo -F depends $m)"
done
echo "== uvcvideo 的 __versions 是否含 vb2_vmalloc_memops"
arm-linux-gnueabihf-objcopy -O binary --only-section=__versions $HOME/hw4/uvc/uvcvideo.ko /tmp/uvc_versions.bin
strings /tmp/uvc_versions.bin | grep -c vb2_vmalloc_memops
