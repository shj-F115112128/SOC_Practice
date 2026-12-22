# driver（stereo.c -> stereo.ko）+ application（stereo_app、stereo_prof、cam_stream、stereo_cam）
#
#   make            兩個都編
#   make module     只編 driver
#   make app        只編 application（stereo_app、stereo_prof、cam_stream、stereo_cam）
#   make clean
#
# KDIR 指到已經編過的 kernel 原始碼（HW4/kernel/build_kernel.sh 產生，Zybo 與 EGO-XZ7 用同一個 4.9 kernel），
# 要和板子上的 kernel 同版本、同 config

ifneq ($(KERNELRELEASE),)
# 被 kernel 的 Kbuild 讀進來時只看這行
obj-m := stereo.o
# gcc 9 搭配 4.9 的 module.h，module_init / module_exit 會出現 -Wmissing-attributes 警告（新版 kernel 已修），關掉
ccflags-y := -Wno-missing-attributes

else

KDIR          ?= $(HOME)/hw4/linux
ARCH          := arm
CROSS_COMPILE ?= arm-linux-gnueabihf-
PWD           := $(shell pwd)

# 板子 rootfs 的 glibc 比編譯機舊，application 用靜態連結
APP_CFLAGS    := -O2 -Wall -static -s -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard

.PHONY: all module app clean

all: module app

module:
	$(MAKE) -C $(KDIR) M=$(PWD) ARCH=$(ARCH) CROSS_COMPILE=$(CROSS_COMPILE) modules

app: stereo_app stereo_prof cam_stream stereo_cam calib_cam

stereo_app: stereo_app.c stereo.h stereo_agg.h
	$(CROSS_COMPILE)gcc $(APP_CFLAGS) -o $@ stereo_app.c

stereo_prof: stereo_prof.c
	$(CROSS_COMPILE)gcc $(APP_CFLAGS) -o $@ stereo_prof.c

cam_stream: cam_stream.c v4l2_cam.c v4l2_cam.h stereo.h
	$(CROSS_COMPILE)gcc $(APP_CFLAGS) -o $@ cam_stream.c v4l2_cam.c

stereo_cam: stereo_cam.c v4l2_cam.c v4l2_cam.h hdmi_out.c hdmi_out.h net_view.c net_view.h refine.c refine.h autoalign.c autoalign.h stereo.h stereo_agg.h stereo_rect.h
	$(CROSS_COMPILE)gcc $(APP_CFLAGS) -pthread -o $@ stereo_cam.c v4l2_cam.c hdmi_out.c net_view.c refine.c autoalign.c -lm

calib_cam: calib_cam.c v4l2_cam.c v4l2_cam.h
	$(CROSS_COMPILE)gcc $(APP_CFLAGS) -o $@ calib_cam.c v4l2_cam.c

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) ARCH=$(ARCH) CROSS_COMPILE=$(CROSS_COMPILE) clean
	rm -f stereo_app stereo_prof cam_stream stereo_cam calib_cam

endif
