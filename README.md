# SoC Practice

AMBA SoC 課程作業，平台：EGO-XZ7（Zynq-7000）。依週次分資料夾：

| 作業 | 內容 |
|---|---|
| [HW1/](HW1/README.md) | AXI / AHB master-slave wrapper FSM + MSC（SIP: UART，含 DMA），Bonus: slave wrapper VHDL RTL + Vivado 2018.2 模擬 |
| [HW2/](HW2/README.md) | Zynq-7020 中斷：找 UG/Programming Guide 裡中斷相關暫存器 → SDK 點亮 LED → 按 push button 觸發客製化 ISR |
| [HW3/](HW3/README.md) | Linux 透過 SD 卡開機：FSBL + U-Boot + kernel + rootfs，EGO-XZ7 的 device tree，U-Boot console 選 kernel / device tree |
| [HW4/](HW4/README.md) | btn_led_ctrl 的 Linux character device driver（insmod / rmmod、`/dev/btnled`、ISR、read / write / ioctl / lseek）+ user program |
| [Final/](Final/README.md) | 期末專案：雙眼立體視覺深度估測加速器（Zybo Z7-20；Census + Hamming 立體匹配 RTL、AXI wrapper、Linux 驅動程式、PPA 分析），進行中 |
