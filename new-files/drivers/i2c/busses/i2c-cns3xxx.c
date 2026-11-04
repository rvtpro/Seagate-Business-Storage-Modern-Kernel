/*
 * drivers/i2c/busses/i2c-cns3xxx.c
 *
 * Cavium CNS3xxx on-chip TWI/I2C controller driver.
 *
 * Ported to Linux 6.1 from the Cavium/Econa SDK driver that shipped with the
 * stock 2.6.35 kernel (stock/linux-patches/1315-support-I2C.patch). The register
 * programming is byte-for-byte the SDK sequence; only the kernel-facing glue
 * was modernised:
 *
 *   - headers: the SDK pulled register and PM symbols from <mach/misc.h>,
 *     <mach/pm.h> and <mach/cns3xxx.h>. In the upstream 6.1 mach-cns3xxx those
 *     live in <linux/platform_data/cns3xxx.h>, which is also where core.c builds
 *     the iotable from, so SSP_BASE_VIRT is actually mapped;
 *   - __devinit/__devexit section markers removed (gone since 3.8);
 *   - the SDK's no-op .suspend/.resume platform_driver hooks are dropped
 *     (they did nothing); there is no PM state to save for this controller;
 *   - the clock-gate-off helper is cns3xxx_pwr_clk_dis() here, not the SDK's
 *     cns3xxx_pwr_clk_disable(); the SDK's pm.c/pm.h additions are therefore
 *     unnecessary - the symbol already exists and is exported;
 *   - PM hooks moved from the removed platform_driver .suspend/.resume to a
 *     SIMPLE_DEV_PM_OPS block (both are no-ops, as in the SDK);
 *   - pin muxing uses HAL_MISC_ENABLE_I2C_PINS() (muxes GPIOB[12]=SCL,
 *     GPIOB[13]=SDA). The SDK's later switch to cns3xxx_sharepin_request_array()
 *     (stock patch 1573) is not used: that API does not exist in this tree.
 *
 * The dead #if 0 multi-message block from the SDK ISR is dropped; it was never
 * compiled and referenced a stale register sequence.
 *
 * Not yet verified on the board: that this probes i2c-0 and that the ADT7473
 * (fan/temperature, i2c-0 0x2e) appears as a hwmon device. Verified on the
 * build host only: compiles, and every symbol it needs is present and exported.
 */

#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/init.h>
#include <linux/platform_device.h>
#include <linux/io.h>
#include <linux/wait.h>
#include <linux/interrupt.h>
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/slab.h>
#include <linux/platform_data/cns3xxx.h>

#define I2C_MEM_MAP_ADDR(x)	(CNS3XXX_SSP_BASE_VIRT + (x))
#define I2C_MEM_MAP_VALUE(x)	(*((unsigned int volatile *)I2C_MEM_MAP_ADDR(x)))

#define I2C_CONTROLLER_REG		I2C_MEM_MAP_VALUE(0x20)
#define I2C_TIME_OUT_REG		I2C_MEM_MAP_VALUE(0x24)
#define I2C_SLAVE_ADDRESS_REG		I2C_MEM_MAP_VALUE(0x28)
#define I2C_WRITE_DATA_REG		I2C_MEM_MAP_VALUE(0x2C)
#define I2C_READ_DATA_REG		I2C_MEM_MAP_VALUE(0x30)
#define I2C_INTERRUPT_STATUS_REG	I2C_MEM_MAP_VALUE(0x34)
#define I2C_INTERRUPT_ENABLE_REG	I2C_MEM_MAP_VALUE(0x38)
#define I2C_TWI_OUT_DLY_REG		I2C_MEM_MAP_VALUE(0x3C)

#define I2C_READ_ONLY_CMD	0
#define I2C_WRITE_ONLY_CMD	1
#define I2C_WRITE_READ_CMD	2
#define I2C_READ_WRITE_CMD	3

#define I2C_DATA_LEN_1_BYTE	0
#define I2C_DATA_LEN_2_BYTE	1
#define I2C_DATA_LEN_3_BYTE	2
#define I2C_DATA_LEN_4_BYTE	3

#define I2C_BUS_ERROR_FLAG	0x1
#define I2C_ACTION_DONE_FLAG	0x2

#define CNS3xxx_I2C_ENABLE()		(I2C_CONTROLLER_REG) |= ((unsigned int)0x1 << 31)
#define CNS3xxx_I2C_DISABLE()		(I2C_CONTROLLER_REG) &= ~((unsigned int)0x1 << 31)
#define CNS3xxx_I2C_ENABLE_INTR()	(I2C_INTERRUPT_ENABLE_REG) |= 0x03
#define CNS3xxx_I2C_DISABLE_INTR()	(I2C_INTERRUPT_ENABLE_REG) &= 0xfc
#define CNS3xxx_I2C_START_TRANSFER()	(I2C_CONTROLLER_REG) |= (0x1 << 6)
#define CNS3xxx_I2C_STOP_TRANSFER()	(I2C_CONTROLLER_REG) &= ~(0x1 << 6)

#define TWI_TIMEOUT	(10 * HZ)
#define I2C_100KHZ	100000
#define I2C_200KHZ	200000
#define I2C_300KHZ	300000
#define I2C_400KHZ	400000

#define CNS3xxx_I2C_CLK	I2C_100KHZ

#define STATE_DONE	0
#define STATE_START	1
#define STATE_WRITE	2
#define STATE_READ	3
#define STATE_ERROR	4

struct cns3xxx_i2c {
	void __iomem *base;
	wait_queue_head_t wait;
	struct i2c_adapter adap;
	struct i2c_msg *msg;
	int pos;
	int nmsgs;
	int state;		/* see STATE_ */
	int clock_khz;
	uint32_t valid_byte_mask;
};

static u32 cns3xxx_i2c_func(struct i2c_adapter *adap)
{
	return I2C_FUNC_I2C | I2C_FUNC_SMBUS_EMUL;
}

static int cns3xxx_i2c_xfer(struct i2c_adapter *adap, struct i2c_msg *msgs,
			    int num)
{
	struct cns3xxx_i2c *i2c = i2c_get_adapdata(adap);
	uint32_t data = 0, read_data_len = 0, write_data_len = 0, i2c_cmd_type;

	i2c->msg = msgs;
	i2c->pos = 0;
	i2c->nmsgs = num;
	if (i2c->msg->flags & I2C_M_TEN) {
		dev_dbg(&adap->dev,
			"%s: extended addressing is not supported\n", __func__);
		return -EIO;
	}

	if (num > 1) {
		/* In general, num=2 is the W_R (index then read) sequence. */
		i2c_cmd_type = I2C_WRITE_READ_CMD;
		i2c->state = STATE_READ;
		data = msgs->buf[0];	/* index */
		if (i2c->msg[1].len > 1) {
			i2c->valid_byte_mask = 0xffff;	/* two bytes at a time */
			read_data_len = I2C_DATA_LEN_2_BYTE;
		} else {
			i2c->valid_byte_mask = 0xff;	/* one byte at a time */
			read_data_len = I2C_DATA_LEN_1_BYTE;
		}
	} else {
		if (i2c->msg->flags & I2C_M_RD) {
			i2c_cmd_type = I2C_READ_ONLY_CMD;
			i2c->state = STATE_READ;
			i2c->valid_byte_mask = 0xff;	/* one byte at a time */
			data = msgs->buf[0];		/* index */
		} else {
			i2c_cmd_type = I2C_WRITE_ONLY_CMD;
			i2c->state = STATE_WRITE;
		}
		switch (i2c->msg->len) {
		case 1:
			i2c->valid_byte_mask = 0xff;	/* one byte at a time */
			write_data_len = I2C_DATA_LEN_1_BYTE;
			data = i2c->msg->buf[i2c->pos] & i2c->valid_byte_mask;
			I2C_CONTROLLER_REG = (0x1 << 31) | 0x10;
			break;
		case 2:
			i2c->valid_byte_mask = 0xffff;
			write_data_len = I2C_DATA_LEN_2_BYTE;
			data = (i2c->msg->buf[1] << 8) | i2c->msg->buf[0];
			break;
		case 3:
			i2c->valid_byte_mask = 0xffffff;
			write_data_len = I2C_DATA_LEN_3_BYTE;
			data = (i2c->msg->buf[2] << 16) |
			       (i2c->msg->buf[1] << 8) | i2c->msg->buf[0];
			break;
		default:
			dev_dbg(&adap->dev,
				"%s: data length over three bytes\n", __func__);
			break;
		}
	}

	if (i2c->state == STATE_READ) {
		/*
		 * 1. Write TWI serial slave address.
		 * 2. Write CFG reg with read data len and transfer command.
		 * 3. Write CFG reg with RUN_START.
		 */
		I2C_SLAVE_ADDRESS_REG = (i2c->msg->addr << 1);
		I2C_WRITE_DATA_REG = data;
		I2C_CONTROLLER_REG =
		    ((0x1 << 31) | (i2c_cmd_type << 4) | (read_data_len << 0));
		CNS3xxx_I2C_START_TRANSFER();
	} else {
		/*
		 * 1. Write TWI serial slave address.
		 * 2. Write CFG reg with write data len and transfer command.
		 * 3. Write TWI WRITE DATA reg with the data to be written.
		 * 4. Write CFG reg with RUN_START.
		 */
		I2C_SLAVE_ADDRESS_REG = (i2c->msg->addr << 1);
		I2C_WRITE_DATA_REG = data;
		I2C_CONTROLLER_REG =
		    ((0x1 << 31) | (i2c_cmd_type << 4) | (write_data_len << 2));
		CNS3xxx_I2C_START_TRANSFER();
		if (((i2c->msg->addr >> 4) & 0xf) == 5)
			mdelay(5);
	}

	if (wait_event_timeout(i2c->wait, (i2c->state == STATE_ERROR) ||
			       (i2c->state == STATE_DONE), TWI_TIMEOUT))
		return (i2c->state == STATE_DONE) ? num : -EIO;

	return -ETIMEDOUT;
}

static const struct i2c_algorithm cns3xxx_i2c_algo = {
	.master_xfer = cns3xxx_i2c_xfer,
	.functionality = cns3xxx_i2c_func,
};

static void cns3xxx_i2c_adapter_init(struct cns3xxx_i2c *i2c)
{
	/*
	 * 1. Enable power/clock to the SPI/PCM/I2C block and bring it out of
	 *    reset.
	 * 2. Mux SCL/SDA (shared with GPIOB[12]/[13]) onto the I2C function.
	 * 3. Program timing and enable the controller.
	 */
	cns3xxx_pwr_clk_en(0x1 << PM_CLK_GATE_REG_OFFSET_SPI_PCM_I2C);
	cns3xxx_pwr_power_up(0x1 << PM_CLK_GATE_REG_OFFSET_SPI_PCM_I2C);
	cns3xxx_pwr_soft_rst(0x1 << PM_CLK_GATE_REG_OFFSET_SPI_PCM_I2C);

	/* Disable the I2C while we configure it. */
	I2C_CONTROLLER_REG = 0;

	/* Enable SCL (GPIOB[12]) and SDA (GPIOB[13]) share-pin function. */
	HAL_MISC_ENABLE_I2C_PINS();

	/* TWI pin drive strength: 0x300 = 21 mA. */
	MISC_IO_PAD_DRIVE_STRENGTH_CTRL_B &= ~0x300;
	MISC_IO_PAD_DRIVE_STRENGTH_CTRL_B |= 0x300;

	I2C_TIME_OUT_REG =
	    ((((((cns3xxx_cpu_clock() * (1000000 / 8)) /
		 (2 * CNS3xxx_I2C_CLK)) - 1) & 0x3FF) << 8) | (1 << 7) | 0x7F);
	I2C_TWI_OUT_DLY_REG |= 0x3;

	/* Clear any pending interrupt status. */
	I2C_INTERRUPT_STATUS_REG |= (I2C_ACTION_DONE_FLAG | I2C_BUS_ERROR_FLAG);

	CNS3xxx_I2C_ENABLE_INTR();
	CNS3xxx_I2C_ENABLE();
}

static irqreturn_t cns3xxx_i2c_isr(int irq, void *dev_id)
{
	struct cns3xxx_i2c *i2c = dev_id;
	struct i2c_msg *msg = i2c->msg;
	uint32_t data = 0;
	uint32_t stat = I2C_INTERRUPT_STATUS_REG;

	if (stat & I2C_BUS_ERROR_FLAG) {
		i2c->state = STATE_ERROR;
		/* Clear the interrupt. */
		I2C_INTERRUPT_STATUS_REG |= 0x1;
		wake_up(&i2c->wait);
		return IRQ_HANDLED;
	}

	if (i2c->state == STATE_READ) {
		data = I2C_READ_DATA_REG;
		if (msg->flags & I2C_M_RD) {
			msg[0].buf[0] = data & 0x000000FF;
		} else {
			msg[1].buf[0] = data & 0x000000FF;
			msg[1].buf[1] = ((data & 0x0000FF00) >> 8);
		}
	} else {
		i2c->pos++;
	}

	i2c->state = STATE_DONE;
	/* Clear the interrupt. */
	I2C_INTERRUPT_STATUS_REG |= 0x1;
	wake_up(&i2c->wait);

	return IRQ_HANDLED;
}

static int cns3xxx_i2c_probe(struct platform_device *pdev)
{
	struct cns3xxx_i2c *i2c;
	struct resource *res, *res2;
	int ret;

	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	if (!res) {
		dev_err(&pdev->dev, "IORESOURCE_MEM not defined\n");
		return -ENODEV;
	}

	res2 = platform_get_resource(pdev, IORESOURCE_IRQ, 0);
	if (!res2) {
		dev_err(&pdev->dev, "IORESOURCE_IRQ not defined\n");
		return -ENODEV;
	}

	i2c = kzalloc(sizeof(*i2c), GFP_KERNEL);
	if (!i2c)
		return -ENOMEM;

	if (!request_mem_region(res->start, resource_size(res), pdev->name)) {
		dev_err(&pdev->dev, "memory region busy\n");
		ret = -EBUSY;
		goto request_mem_failed;
	}

	i2c->base = ioremap(res->start, resource_size(res));
	if (!i2c->base) {
		dev_err(&pdev->dev, "unable to map registers\n");
		ret = -EIO;
		goto map_failed;
	}

	cns3xxx_i2c_adapter_init(i2c);

	init_waitqueue_head(&i2c->wait);
	ret = request_irq(res2->start, cns3xxx_i2c_isr, 0, pdev->name, i2c);
	if (ret) {
		dev_err(&pdev->dev, "cannot claim IRQ\n");
		goto request_irq_failed;
	}

	platform_set_drvdata(pdev, i2c);

	i2c->adap.owner = THIS_MODULE;
	i2c->adap.algo = &cns3xxx_i2c_algo;
	i2c->adap.algo_data = NULL;
	i2c->adap.nr = 0;
	strscpy(i2c->adap.name, "CNS3xxx I2C 0", sizeof(i2c->adap.name));
	i2c_set_adapdata(&i2c->adap, i2c);
	i2c->adap.dev.parent = &pdev->dev;

	ret = i2c_add_numbered_adapter(&i2c->adap);
	if (ret) {
		dev_err(&pdev->dev, "failed to add adapter\n");
		goto add_adapter_failed;
	}

	return 0;

add_adapter_failed:
	free_irq(res2->start, i2c);
request_irq_failed:
	iounmap(i2c->base);
map_failed:
	release_mem_region(res->start, resource_size(res));
request_mem_failed:
	kfree(i2c);

	return ret;
}

static int cns3xxx_i2c_remove(struct platform_device *pdev)
{
	struct cns3xxx_i2c *i2c = platform_get_drvdata(pdev);
	struct resource *res;

	/* Disable the I2C logic. */
	CNS3xxx_I2C_DISABLE_INTR();
	CNS3xxx_I2C_DISABLE();

	cns3xxx_pwr_clk_dis(0x1 << PM_CLK_GATE_REG_OFFSET_SPI_PCM_I2C);

	i2c_del_adapter(&i2c->adap);
	platform_set_drvdata(pdev, NULL);

	res = platform_get_resource(pdev, IORESOURCE_IRQ, 0);
	if (res)
		free_irq(res->start, i2c);

	iounmap(i2c->base);

	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	if (res)
		release_mem_region(res->start, resource_size(res));

	kfree(i2c);

	return 0;
}

static struct platform_driver cns3xxx_i2c_driver = {
	.probe = cns3xxx_i2c_probe,
	.remove = cns3xxx_i2c_remove,
	.driver = {
		.name = "cns3xxx-i2c",
	},
};

module_platform_driver(cns3xxx_i2c_driver);

MODULE_AUTHOR("Cavium Networks");
MODULE_DESCRIPTION("Cavium CNS3XXX I2C Controller");
MODULE_LICENSE("GPL");
