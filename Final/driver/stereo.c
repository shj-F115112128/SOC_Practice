/*
 * stereo.c - stereo_ip（雙眼立體視覺深度估測加速器）的 Linux character device driver
 * Zybo Z7-20 (Zynq-7000)，kernel 4.9.0-xilinx-v2017.4
 *
 * device tree 節點（compatible = "nkust,stereo-ip-1.0"）提供暫存器位址、IRQ 與 PL 時脈，
 * platform driver 比對到節點後：
 *   1. inode id    dev_t = (major, minor)，/dev/stereo 的 inode 用它找到這個 driver
 *   2. region 申請 alloc_chrdev_region()（或 register_chrdev_region()）跟 kernel 要 major / minor
 *   3. DMA 緩衝區  dma_alloc_coherent() 從 CMA 配置 3 MB 實體連續記憶體（左圖、右圖、視差圖）
 *   4. ISR 安裝    devm_request_irq()，完成中斷經 IRQ_F2P[0]（GIC ID 61）進來
 *   5. cdev 註冊   cdev_add() 把 file_operations 掛到 dev_t 上
 *   6. critical section  ISR 和 ioctl(RUN) 共用完成旗標，用 spinlock 保護；RUN 之間用 mutex 排隊
 * 程式裡依實際執行順序排列，各段標上對應編號。
 *
 * 資料不經過 driver 複製：application 以 mmap() 直接寫入左右圖、讀出視差圖。
 * coherent 緩衝區在 ARM 上為 non-cacheable 對應，CPU 寫入後不需 flush，硬體寫回後不需 invalidate。
 */
#include <linux/module.h>
#include <linux/init.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/io.h>
#include <linux/interrupt.h>
#include <linux/fs.h>
#include <linux/cdev.h>
#include <linux/device.h>
#include <linux/uaccess.h>
#include <linux/spinlock.h>
#include <linux/mutex.h>
#include <linux/wait.h>
#include <linux/poll.h>
#include <linux/clk.h>
#include <linux/slab.h>
#include <linux/mm.h>
#include <linux/dma-mapping.h>
#include <linux/ktime.h>
#include "stereo.h"

#define DEFAULT_TIMEOUT_MS  1000
#define BUF_TOTAL           (STEREO_BUF_SIZE * STEREO_NUM_BUF)

static int major;               /* 0 = 讓 kernel 分配；insmod stereo.ko major=241 可指定 */
module_param(major, int, 0444);
MODULE_PARM_DESC(major, "major number (0 = dynamic)");

struct stereo_dev {
	void __iomem *base;
	int irq;
	struct clk *clk;
	struct cdev cdev;
	struct device *dev;         /* platform device，DMA 配置用 */
	struct device *cdevice;     /* /sys/class/stereo/stereo */

	void *buf;                  /* 3. DMA 緩衝區：CPU 虛擬位址 */
	dma_addr_t buf_dma;         /*    實體位址（寫進 SRC_L / SRC_R / DST） */
	u32 dmax;
	u32 max_w;

	struct mutex run_lock;      /* 一次只允許一個 RUN 使用硬體 */

	/* 6. critical section：下面這些欄位 ISR 和 ioctl 都會碰，一律在 lock 裡存取 */
	spinlock_t lock;
	bool running;
	u32 int_status;
	ktime_t t_irq;
	u32 irq_count;

	wait_queue_head_t wq;       /* RUN 等完成、poll() 等完成，ISR 叫醒 */
};

static dev_t stereo_devt;       /* 1. inode id：MKDEV(major, minor) */
static struct class *stereo_class;

/* ---------- 4. ISR ---------- */

static irqreturn_t stereo_isr(int irq, void *dev_id)
{
	struct stereo_dev *sd = dev_id;
	u32 st;

	st = readl(sd->base + STEREO_INT_STATUS) & readl(sd->base + STEREO_INT_ENABLE);
	if (!st)
		return IRQ_NONE;

	/* level 中斷：先清 IP 的 pending（W1C），否則 irq 一直是 High，離開 ISR 又馬上進來 */
	writel(st, sd->base + STEREO_INT_STATUS);

	spin_lock(&sd->lock);           /* ISR 裡中斷已關，不用 irqsave */
	sd->int_status |= st;
	sd->t_irq = ktime_get();
	sd->running = false;
	sd->irq_count++;
	spin_unlock(&sd->lock);

	wake_up(&sd->wq);
	return IRQ_HANDLED;
}

/* ---------- RUN：設定、啟動、等完成 ---------- */

static bool run_finished(struct stereo_dev *sd)
{
	unsigned long flags;
	bool fin;

	spin_lock_irqsave(&sd->lock, flags);
	fin = !sd->running;
	spin_unlock_irqrestore(&sd->lock, flags);
	return fin;
}

static int stereo_do_run(struct stereo_dev *sd, struct stereo_run *r)
{
	unsigned long flags;
	unsigned long tmo;
	ktime_t t0;
	long left;
	int ret = 0;

	if (r->width < STEREO_MIN_SIZE || r->width > sd->max_w || r->height < STEREO_MIN_SIZE ||
	    (u64)r->width * r->height > STEREO_BUF_SIZE)
		return -EINVAL;
	tmo = msecs_to_jiffies(r->timeout_ms ? r->timeout_ms : DEFAULT_TIMEOUT_MS);

	if (mutex_lock_interruptible(&sd->run_lock))
		return -ERESTARTSYS;

	/* 上一次逾時的話硬體可能還在跑，不能再改位址暫存器 */
	if (readl(sd->base + STEREO_STATUS) & STEREO_ST_BUSY) {
		ret = -EBUSY;
		goto out;
	}

	writel(sd->buf_dma + 0 * STEREO_BUF_SIZE, sd->base + STEREO_SRC_L);
	writel(sd->buf_dma + 1 * STEREO_BUF_SIZE, sd->base + STEREO_SRC_R);
	writel(sd->buf_dma + 2 * STEREO_BUF_SIZE, sd->base + STEREO_DST);
	writel(r->width, sd->base + STEREO_WIDTH);
	writel(r->height, sd->base + STEREO_HEIGHT);
	writel(STEREO_INT_DONE | STEREO_INT_ERR, sd->base + STEREO_INT_ENABLE);

	spin_lock_irqsave(&sd->lock, flags);
	sd->running = true;
	sd->int_status = 0;
	spin_unlock_irqrestore(&sd->lock, flags);

	/*
	 * writel() 內含 barrier：application 經 mmap 寫入的影像（non-cacheable、可能還在 write buffer）
	 * 會在 START 之前到達 DDR
	 */
	t0 = ktime_get();
	writel(1, sd->base + STEREO_CTRL);

	/* 不用 interruptible：硬體已啟動，讓呼叫者在這裡被 signal 打斷而先離開，緩衝區可能被下一個 RUN 改掉 */
	left = wait_event_timeout(sd->wq, run_finished(sd), tmo);

	spin_lock_irqsave(&sd->lock, flags);
	if (!left && sd->running) {
		sd->running = false;
		ret = -ETIMEDOUT;
	}
	r->int_status = sd->int_status;
	r->wall_us = ret ? 0 : (u32)ktime_us_delta(sd->t_irq, t0);
	spin_unlock_irqrestore(&sd->lock, flags);

	r->status = readl(sd->base + STEREO_STATUS);
	r->cycles = readl(sd->base + STEREO_CYCLES);
	r->rd_bursts = readl(sd->base + STEREO_RD_BURSTS);
	r->wr_bursts = readl(sd->base + STEREO_WR_BURSTS);
	r->in_wait = readl(sd->base + STEREO_IN_WAIT);
	r->out_blocked = readl(sd->base + STEREO_OUT_BLOCKED);

	if (ret)
		dev_warn(sd->dev, "run %ux%u timeout, STATUS 0x%02x\n", r->width, r->height, r->status);
out:
	mutex_unlock(&sd->run_lock);
	return ret;
}

/* ---------- file operations ---------- */

static int stereo_open(struct inode *inode, struct file *f)
{
	/* inode->i_cdev 指回 cdev_add() 註冊的 cdev */
	f->private_data = container_of(inode->i_cdev, struct stereo_dev, cdev);
	return 0;
}

static int stereo_release(struct inode *inode, struct file *f)
{
	return 0;
}

/* mmap()：把 DMA 緩衝區對應到 user space；vm_pgoff 決定從哪一塊開始 */
static int stereo_mmap(struct file *f, struct vm_area_struct *vma)
{
	struct stereo_dev *sd = f->private_data;
	unsigned long off = vma->vm_pgoff << PAGE_SHIFT;
	unsigned long len = vma->vm_end - vma->vm_start;

	if (off >= BUF_TOTAL || len > BUF_TOTAL - off)
		return -EINVAL;
	/* vm_pgoff 由 dma_mmap_coherent 解讀為緩衝區內的 page offset */
	return dma_mmap_coherent(sd->dev, vma, sd->buf, sd->buf_dma, BUF_TOTAL);
}

static unsigned int stereo_poll(struct file *f, poll_table *wait)
{
	struct stereo_dev *sd = f->private_data;

	poll_wait(f, &sd->wq, wait);
	return run_finished(sd) ? (POLLIN | POLLRDNORM) : 0;
}

static long stereo_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	struct stereo_dev *sd = f->private_data;
	void __user *uarg = (void __user *)arg;
	struct stereo_info info;
	struct stereo_run r;
	struct stereo_reg reg;
	int i, ret;

	switch (cmd) {
	case STEREO_IOC_INFO:
		memset(&info, 0, sizeof(info));
		info.dmax = sd->dmax;
		info.max_w = sd->max_w;
		info.buf_size = STEREO_BUF_SIZE;
		for (i = 0; i < STEREO_NUM_BUF; i++)
			info.phys[i] = sd->buf_dma + i * STEREO_BUF_SIZE;
		info.aclk_hz = sd->clk ? clk_get_rate(sd->clk) : 0;
		return copy_to_user(uarg, &info, sizeof(info)) ? -EFAULT : 0;

	case STEREO_IOC_RUN:
		if (copy_from_user(&r, uarg, sizeof(r)))
			return -EFAULT;
		ret = stereo_do_run(sd, &r);
		if (ret && ret != -ETIMEDOUT)
			return ret;
		/* 逾時也把狀態傳回去，方便除錯 */
		if (copy_to_user(uarg, &r, sizeof(r)))
			return -EFAULT;
		return ret;

	case STEREO_IOC_RD_REG:
		if (copy_from_user(&reg, uarg, sizeof(reg)))
			return -EFAULT;
		if (reg.offset >= STEREO_REG_SPAN || (reg.offset & 3))
			return -EINVAL;
		reg.value = readl(sd->base + reg.offset);
		return copy_to_user(uarg, &reg, sizeof(reg)) ? -EFAULT : 0;
	}
	return -ENOTTY;
}

static const struct file_operations stereo_fops = {
	.owner          = THIS_MODULE,
	.open           = stereo_open,
	.release        = stereo_release,
	.mmap           = stereo_mmap,
	.poll           = stereo_poll,
	.unlocked_ioctl = stereo_ioctl,
};

/* ---------- platform driver ---------- */

static int stereo_probe(struct platform_device *pdev)
{
	struct stereo_dev *sd;
	struct resource *res;
	u32 param;
	int ret;

	sd = devm_kzalloc(&pdev->dev, sizeof(*sd), GFP_KERNEL);
	if (!sd)
		return -ENOMEM;
	sd->dev = &pdev->dev;
	spin_lock_init(&sd->lock);
	mutex_init(&sd->run_lock);
	init_waitqueue_head(&sd->wq);
	platform_set_drvdata(pdev, sd);

	/* device tree 的 reg = <0x43c00000 0x10000> */
	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	sd->base = devm_ioremap_resource(&pdev->dev, res);
	if (IS_ERR(sd->base))
		return PTR_ERR(sd->base);

	/* device tree 的 clocks = <&clkc 15>（FCLK0），PL 沒時脈的話 AXI 存取會卡住 */
	sd->clk = devm_clk_get(&pdev->dev, NULL);
	if (IS_ERR(sd->clk))
		sd->clk = NULL;
	ret = clk_prepare_enable(sd->clk);
	if (ret)
		return ret;

	/* PARAM 是唯讀的 generic：讀不到合理值代表 bitstream 裡沒有 stereo_ip 或位址錯 */
	param = readl(sd->base + STEREO_PARAM);
	sd->dmax = param & 0xFFFF;
	sd->max_w = param >> 16;
	if (sd->dmax == 0 || sd->dmax > 256 || sd->max_w < STEREO_MIN_SIZE) {
		dev_err(&pdev->dev, "unexpected PARAM 0x%08x\n", param);
		ret = -ENODEV;
		goto err_clk;
	}

	/* 3. DMA 緩衝區：HP0 只接 32-bit 位址；CMA 預設 128 MB */
	ret = dma_set_coherent_mask(&pdev->dev, DMA_BIT_MASK(32));
	if (ret)
		goto err_clk;
	sd->buf = dma_alloc_coherent(&pdev->dev, BUF_TOTAL, &sd->buf_dma, GFP_KERNEL);
	if (!sd->buf) {
		ret = -ENOMEM;
		goto err_clk;
	}

	/* 先關掉 IP 的中斷、清掉開機前留下的 pending，再掛 ISR */
	writel(0, sd->base + STEREO_INT_ENABLE);
	writel(STEREO_INT_DONE | STEREO_INT_ERR, sd->base + STEREO_INT_STATUS);

	/* 4. ISR 安裝：device tree 的 interrupts = <0 29 4>（SPI 29 = GIC ID 61，level high） */
	sd->irq = platform_get_irq(pdev, 0);
	if (sd->irq < 0) {
		ret = sd->irq;
		goto err_buf;
	}
	ret = devm_request_irq(&pdev->dev, sd->irq, stereo_isr, 0, STEREO_DEV_NAME, sd);
	if (ret)
		goto err_buf;

	/* 5. cdev 註冊：把 file_operations 掛到 dev_t 上，之後 open /dev/stereo 會進 stereo_open */
	cdev_init(&sd->cdev, &stereo_fops);
	sd->cdev.owner = THIS_MODULE;
	ret = cdev_add(&sd->cdev, stereo_devt, 1);
	if (ret)
		goto err_buf;

	/* 在 /sys/class/stereo/stereo 產生 uevent，udev / mdev 據此建立 /dev/stereo */
	sd->cdevice = device_create(stereo_class, &pdev->dev, stereo_devt, sd, STEREO_DEV_NAME);
	if (IS_ERR(sd->cdevice)) {
		ret = PTR_ERR(sd->cdevice);
		goto err_cdev;
	}

	dev_info(&pdev->dev, "/dev/%s major %d minor %d, regs %pa, irq %d, D %u, MAX_W %u, buf %pad (%d x %d KB)\n",
		 STEREO_DEV_NAME, MAJOR(stereo_devt), MINOR(stereo_devt), &res->start, sd->irq,
		 sd->dmax, sd->max_w, &sd->buf_dma, STEREO_NUM_BUF, STEREO_BUF_SIZE / 1024);
	return 0;

err_cdev:
	cdev_del(&sd->cdev);
err_buf:
	dma_free_coherent(&pdev->dev, BUF_TOTAL, sd->buf, sd->buf_dma);
err_clk:
	clk_disable_unprepare(sd->clk);
	return ret;
}

static int stereo_remove(struct platform_device *pdev)
{
	struct stereo_dev *sd = platform_get_drvdata(pdev);

	writel(0, sd->base + STEREO_INT_ENABLE);
	device_destroy(stereo_class, stereo_devt);
	cdev_del(&sd->cdev);
	/* 先放掉 ISR 再釋放緩衝區（ISR 是 devm_ 申請的，否則要等 remove 結束才會釋放） */
	devm_free_irq(&pdev->dev, sd->irq, sd);
	dma_free_coherent(&pdev->dev, BUF_TOTAL, sd->buf, sd->buf_dma);
	clk_disable_unprepare(sd->clk);
	return 0;
}

static const struct of_device_id stereo_of_match[] = {
	{ .compatible = "nkust,stereo-ip-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, stereo_of_match);

static struct platform_driver stereo_driver = {
	.probe  = stereo_probe,
	.remove = stereo_remove,
	.driver = {
		.name           = STEREO_DEV_NAME,
		.of_match_table = stereo_of_match,
	},
};

/* ---------- insmod / rmmod ---------- */

static int __init stereo_init(void)
{
	int ret;

	/* 2. region 申請：major=0 時動態分配，否則用指定的 major；minor 從 0 開始要 1 個 */
	if (major) {
		stereo_devt = MKDEV(major, 0);
		ret = register_chrdev_region(stereo_devt, 1, STEREO_DEV_NAME);
	} else {
		ret = alloc_chrdev_region(&stereo_devt, 0, 1, STEREO_DEV_NAME);
	}
	if (ret)
		return ret;

	stereo_class = class_create(THIS_MODULE, STEREO_DEV_NAME);
	if (IS_ERR(stereo_class)) {
		ret = PTR_ERR(stereo_class);
		goto err_region;
	}

	ret = platform_driver_register(&stereo_driver);
	if (ret)
		goto err_class;

	pr_info("stereo: loaded, major %d minor %d\n", MAJOR(stereo_devt), MINOR(stereo_devt));
	return 0;

err_class:
	class_destroy(stereo_class);
err_region:
	unregister_chrdev_region(stereo_devt, 1);
	return ret;
}

static void __exit stereo_exit(void)
{
	platform_driver_unregister(&stereo_driver);
	class_destroy(stereo_class);
	unregister_chrdev_region(stereo_devt, 1);
	pr_info("stereo: unloaded\n");
}

module_init(stereo_init);
module_exit(stereo_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("SOC_Practice Final");
MODULE_DESCRIPTION("stereo_ip depth-estimation accelerator driver (Zybo Z7-20)");
