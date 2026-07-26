// SPDX-License-Identifier: GPL-2.0
/*
 * honor_ec_fan - fan telemetry and control for HONOR MagicBook BRI-XX
 *
 * The EC registers live behind a mailbox wrapped in two ACPI methods
 * (EC0.RDER/EC0.WTER); setting bit 1 of 0x0D20 makes the EC's closed loop take
 * its target from 0x0A0E instead of its own curve. The firmware has no thermal
 * emergency that can reach the fan while that bit is set, so this driver must
 * bring the fan back to the firmware itself: on overheat, on a userspace that
 * stopped confirming, on suspend and on unload.
 */
#include <linux/acpi.h>
#include <linux/dmi.h>
#include <linux/hwmon.h>
#include <linux/jiffies.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/thermal.h>
#include <linux/workqueue.h>

#define EC_PATH		"\\_SB.PCI0.LPC0.EC0"
#define EC_METHOD_READ	"RDER"
#define EC_METHOD_WRITE	"WTER"

#define EC_FAN0_RPM_HI	0x0A00	/* big-endian pair with +1 */
#define EC_FAN0_RPM_LO	0x0A01
#define EC_CURVE_TARGET	0x0A04	/* thermal curve's target, hundreds of rpm */
#define EC_MANUAL_TARGET 0x0A0E	/* our target in manual mode, hundreds of rpm */
#define EC_TEMP_CPU	0x0A0A	/* degrees C */
#define EC_TEMP2	0x0A0B	/* second sensor, unidentified */
#define EC_PWM0		0x1802	/* hardware PWM duty, output of the EC loop */
#define EC_PWM_CEILING	0x1843	/* duty the EC loop refuses to exceed (204 here) */
#define EC_MODE_FLAG	0x0D20	/* factory override byte; bit 1 is fan0 */
#define EC_MODE_FAN0	BIT(1)

/* Targets below 19 make the firmware stop the fan outright, so 1900 rpm is
 * the lowest speed it will hold; 4000 is the most it knows about.
 */
#define FAN_RPM_MIN	1900
#define FAN_RPM_MAX	4000

/* RDER cannot distinguish a real 0xFF from a mailbox timeout: it returns 0xFF
 * for both. Nothing we read here legitimately reaches 0xFF (temperatures are
 * well below 255, the PWM ceiling is 204), so treat it as a failed read.
 */
#define EC_BAD_BYTE	0xFF

static bool force;
module_param(force, bool, 0444);
MODULE_PARM_DESC(force, "skip the DMI check and bind anyway");

static unsigned int cache_ms = 500;
module_param(cache_ms, uint, 0644);
MODULE_PARM_DESC(cache_ms, "how long EC readings stay valid, in ms (default 500)");

/*
 * The watchdog reads the die temperature from the acpitz thermal zone, not
 * from the EC: the EC sensor is a heatsink thermometer whose scale does not
 * map onto die temperature, so a die limit in it would never be reached.
 */
#define TZ_NAME		"acpitz"

static unsigned int temp_max = 95;
module_param(temp_max, uint, 0644);
MODULE_PARM_DESC(temp_max, "die temperature that forces automatic mode, in C (default 95)");

/* A compromise: the heat path decides the EC/die scale ratio (0.42 under CPU
 * load vs 0.70 under GPU load), so this runs late for one and early for the
 * other. Used only while the thermal zone is missing.
 */
static unsigned int temp_max_ec = 68;
module_param(temp_max_ec, uint, 0644);
MODULE_PARM_DESC(temp_max_ec,
		 "fallback limit in EC degrees, used only when the thermal zone is missing (default 68)");

/*
 * The overheat response pins the fan at maximum rather than handing over --
 * the firmware's curve asks for *less* airflow than ours and the handover
 * chattered against the daemon -- and escalates only if the pin demonstrably
 * is not working: no cooler than when it started, after this long.
 */
static unsigned int overheat_grace_ms = 15000;
module_param(overheat_grace_ms, uint, 0644);
MODULE_PARM_DESC(overheat_grace_ms,
		 "ms to hold the fan at maximum on overheat before handing it to the firmware, if the die has not cooled at all in that time (default 15000)");

static unsigned int poll_ms = 2000;
module_param(poll_ms, uint, 0644);
MODULE_PARM_DESC(poll_ms, "watchdog interval while in manual mode, in ms (default 2000)");

static bool suspend_restore = true;
module_param(suspend_restore, bool, 0644);
MODULE_PARM_DESC(suspend_restore,
		 "return the fan to automatic mode before suspending (default yes; clear it only to observe what the firmware does with the flag on its own)");

static unsigned int deadman_ms = 30000;
module_param(deadman_ms, uint, 0644);
MODULE_PARM_DESC(deadman_ms,
		 "ms without a fan1_target write before returning to automatic mode; 0 disables");

struct honor_ec {
	struct device *dev;
	acpi_handle handle;
	struct mutex lock;		/* serializes EC access and all state below */
	struct workqueue_struct *wq;	/* WQ_MEM_RECLAIM, see honor_ec_watchdog_arm() */
	struct delayed_work watchdog;
	struct thermal_zone_device *tz;	/* acpitz, NULL if unavailable */

	u8 pwm_ceiling;			/* 0x1843, read once at probe */

	bool manual;			/* we asked for manual mode */
	bool target_set;		/* userspace has written fan1_target at least once */
	unsigned int target_rpm;	/* what the fan is being asked for now; 0 means stopped */
	unsigned int req_rpm;		/* what userspace last asked for, pin or no pin */
	unsigned long confirmed;	/* jiffies of the last fan1_target write */

	bool pinned;			/* the overheat watchdog is holding the fan at maximum */
	unsigned long pinned_at;	/* jiffies the pin (or its last renewal) started */
	int pinned_die;			/* die temperature at that moment, in C */

	unsigned long stamp;		/* jiffies of the last successful refresh */
	bool valid;
	u16 rpm;
	u8 temp_cpu;
	u8 temp2;
	u8 pwm;				/* raw register value, 0..pwm_ceiling */
	u8 mode_flag;			/* raw 0x0D20 */
	u8 curve_target;		/* raw 0x0A04, the firmware's own target */
};

/*
 * Evaluate EC0.RDER(addr). Must not be called from atomic context: the method
 * polls the mailbox with Sleep(2) up to 256 times.
 */
static int honor_ec_read_raw(struct honor_ec *ec, u16 addr, u8 *out)
{
	union acpi_object arg = {
		.integer = { .type = ACPI_TYPE_INTEGER, .value = addr },
	};
	struct acpi_object_list args = { .count = 1, .pointer = &arg };
	unsigned long long val;
	acpi_status status;

	status = acpi_evaluate_integer(ec->handle, EC_METHOD_READ, &args, &val);
	if (ACPI_FAILURE(status)) {
		dev_err_ratelimited(ec->dev, "RDER(%#06x) failed: %s\n",
				    addr, acpi_format_exception(status));
		return -EIO;
	}

	if ((val & 0xFF) == EC_BAD_BYTE) {
		dev_warn_ratelimited(ec->dev,
				     "RDER(%#06x) returned 0xff, treating as a mailbox timeout\n",
				     addr);
		return -EIO;
	}

	*out = val & 0xFF;
	return 0;
}

/* Evaluate EC0.WTER(addr, val), then read the register back: a silently lost
 * write to a fan register is exactly the failure we cannot afford not to see.
 */
static int honor_ec_write_raw(struct honor_ec *ec, u16 addr, u8 val)
{
	union acpi_object params[2] = {
		{ .integer = { .type = ACPI_TYPE_INTEGER, .value = addr } },
		{ .integer = { .type = ACPI_TYPE_INTEGER, .value = val } },
	};
	struct acpi_object_list args = { .count = 2, .pointer = params };
	unsigned long long ret_val;
	acpi_status status;
	u8 readback;
	int ret;

	status = acpi_evaluate_integer(ec->handle, EC_METHOD_WRITE, &args, &ret_val);
	if (ACPI_FAILURE(status)) {
		dev_err(ec->dev, "WTER(%#06x, %u) failed: %s\n", addr, val,
			acpi_format_exception(status));
		return -EIO;
	}
	if (ret_val != 0) {
		dev_err(ec->dev, "WTER(%#06x, %u) reported mailbox timeout\n", addr, val);
		return -EIO;
	}

	ec->valid = false;	/* whatever we just wrote, the cache is stale now */

	ret = honor_ec_read_raw(ec, addr, &readback);
	if (ret)
		return ret;
	if (readback != val) {
		dev_err(ec->dev, "%#06x reads back as %u after writing %u\n",
			addr, readback, val);
		return -EIO;
	}

	return 0;
}

/* Refresh every value in one pass, so that concurrent hwmon readers cost the
 * mailbox nothing. Caller must hold ec->lock.
 */
static int honor_ec_refresh(struct honor_ec *ec)
{
	u8 hi, lo, temp_cpu, temp2, pwm, flag, curve;
	int ret;

	if (ec->valid && time_before(jiffies, ec->stamp + msecs_to_jiffies(cache_ms)))
		return 0;

	ret = honor_ec_read_raw(ec, EC_FAN0_RPM_HI, &hi);
	if (!ret)
		ret = honor_ec_read_raw(ec, EC_FAN0_RPM_LO, &lo);
	if (!ret)
		ret = honor_ec_read_raw(ec, EC_TEMP_CPU, &temp_cpu);
	if (!ret)
		ret = honor_ec_read_raw(ec, EC_TEMP2, &temp2);
	if (!ret)
		ret = honor_ec_read_raw(ec, EC_PWM0, &pwm);
	if (!ret)
		ret = honor_ec_read_raw(ec, EC_MODE_FLAG, &flag);
	if (!ret)
		ret = honor_ec_read_raw(ec, EC_CURVE_TARGET, &curve);
	if (ret) {
		ec->valid = false;
		return ret;
	}

	ec->rpm = (hi << 8) | lo;
	ec->temp_cpu = temp_cpu;
	ec->temp2 = temp2;
	ec->pwm = min(pwm, ec->pwm_ceiling);
	ec->mode_flag = flag;
	ec->curve_target = curve;
	ec->stamp = jiffies;
	ec->valid = true;
	return 0;
}

/* Hand the fan back to the firmware. Caller must hold ec->lock. */
static int honor_ec_set_auto(struct honor_ec *ec)
{
	u8 flag;
	int ret;

	ret = honor_ec_read_raw(ec, EC_MODE_FLAG, &flag);
	if (ret)
		return ret;

	if (flag & EC_MODE_FAN0) {
		ret = honor_ec_write_raw(ec, EC_MODE_FLAG, flag & ~EC_MODE_FAN0);
		if (ret)
			return ret;
	}

	/* The pin is a property of us holding the fan; letting go drops it, so
	 * that taking the fan back later starts from userspace's request.
	 */
	ec->pinned = false;
	ec->manual = false;
	return 0;
}

/*
 * Take over the fan at the given speed. Caller must hold ec->lock.
 *
 * Order matters: the target goes in first, because setting the flag while
 * 0x0A0E still holds a sub-19 value would stop the fan for one EC cycle.
 */
static int honor_ec_set_manual(struct honor_ec *ec, unsigned int rpm)
{
	unsigned int effective = rpm;
	u8 flag;
	int ret;

	/*
	 * While the fan is pinned, userspace may still ask for whatever it
	 * likes -- the request is remembered and the deadman is refreshed, so
	 * a daemon that keeps writing stays alive in the watchdog's eyes --
	 * but the register does not go below the pin. Lowering it here would
	 * undo the safety on the very next tick of a daemon that is asking for
	 * less than maximum, which is the situation the pin exists for.
	 */
	if (ec->pinned)
		effective = max(rpm, (unsigned int)FAN_RPM_MAX);

	ret = honor_ec_write_raw(ec, EC_MANUAL_TARGET,
				 effective ? DIV_ROUND_CLOSEST(effective, 100) : 0);
	if (ret)
		return ret;

	ret = honor_ec_read_raw(ec, EC_MODE_FLAG, &flag);
	if (ret)
		return ret;

	if (!(flag & EC_MODE_FAN0)) {
		ret = honor_ec_write_raw(ec, EC_MODE_FLAG, flag | EC_MODE_FAN0);
		if (ret)
			return ret;
	}

	ec->manual = true;
	ec->req_rpm = rpm;
	ec->target_rpm = effective;
	ec->confirmed = jiffies;
	return 0;
}

/*
 * Hold the fan at maximum without touching the deadman: the pin is our doing,
 * not a sign of life from userspace. Caller must hold ec->lock.
 */
static int honor_ec_pin_max(struct honor_ec *ec, int die)
{
	int ret;

	ret = honor_ec_write_raw(ec, EC_MANUAL_TARGET,
				 DIV_ROUND_CLOSEST(FAN_RPM_MAX, 100));
	if (ret)
		return ret;

	ec->target_rpm = FAN_RPM_MAX;
	ec->pinned = true;
	ec->pinned_at = jiffies;
	ec->pinned_die = die;
	return 0;
}

/*
 * Release the pin and give userspace's own request back. Caller must hold
 * ec->lock. A failed write leaves the fan at maximum, which is the harmless
 * direction, and the next fan1_target write will correct it anyway.
 */
static void honor_ec_unpin(struct honor_ec *ec)
{
	unsigned int back = ec->target_set ? ec->req_rpm : ec->target_rpm;

	ec->pinned = false;
	if (back == ec->target_rpm)
		return;

	if (honor_ec_write_raw(ec, EC_MANUAL_TARGET,
			       back ? DIV_ROUND_CLOSEST(back, 100) : 0))
		dev_warn(ec->dev, "could not restore the target after unpinning\n");
	else
		ec->target_rpm = back;
}

/*
 * Deliberately not system_wq. The failure this watchdog exists for includes
 * "userspace is wedged by memory pressure", and on the shared queue our work
 * would queue behind items that are themselves waiting on reclaim -- precisely
 * when the machine is hot and we most need to hand the fan back. A private
 * WQ_MEM_RECLAIM queue keeps a rescuer thread for exactly this.
 */
static void honor_ec_watchdog_arm(struct honor_ec *ec)
{
	mod_delayed_work(ec->wq, &ec->watchdog, msecs_to_jiffies(poll_ms));
}

/*
 * True when the machine is too hot to keep holding the fan. Caller must hold
 * ec->lock, and ec->temp_cpu must be fresh.
 */
static bool honor_ec_too_hot(struct honor_ec *ec, int *temp_c)
{
	int millidegrees;

	if (!ec->tz) {
		/* The zone registers from thermal.ko and can appear after our
		 * probe lost the load-order race, so keep looking for it.
		 */
		struct thermal_zone_device *tz =
			thermal_zone_get_zone_by_name(TZ_NAME);

		if (!IS_ERR(tz)) {
			ec->tz = tz;
			dev_info(ec->dev,
				 "thermal zone '%s' appeared, switching to the die temperature\n",
				 TZ_NAME);
		}
	}

	if (ec->tz && !thermal_zone_get_temp(ec->tz, &millidegrees)) {
		*temp_c = millidegrees / 1000;
		return *temp_c >= (int)temp_max;
	}

	*temp_c = ec->temp_cpu;
	return ec->temp_cpu >= temp_max_ec;
}

/*
 * The overheat response, in two stages: pin the fan at maximum, and hand it
 * over only if that has plainly failed. Returns a reason to hand over, or NULL
 * to keep the fan. Caller must hold ec->lock.
 *
 * The escalation compares against the temperature at the start of the pin,
 * not against the limit: under a real load the die can sit above the limit
 * for minutes while the cooling works fine. Any cooling renews the window.
 */
static const char *honor_ec_overheat(struct honor_ec *ec)
{
	int die;

	if (!honor_ec_too_hot(ec, &die)) {
		if (ec->pinned) {
			dev_info(ec->dev, "die back to %d C, releasing the fan pin\n",
				 die);
			honor_ec_unpin(ec);
		}
		return NULL;
	}

	if (!ec->pinned) {
		dev_warn(ec->dev, "die at %d C (limit %u): holding the fan at %u rpm\n",
			 die, temp_max, FAN_RPM_MAX);
		if (honor_ec_pin_max(ec, die))
			return "overheat, and the fan could not be pinned";
		return NULL;
	}

	if (die < ec->pinned_die) {
		/* Cooling. Restart the clock from here. */
		ec->pinned_at = jiffies;
		ec->pinned_die = die;
		return NULL;
	}

	if (time_after(jiffies, ec->pinned_at + msecs_to_jiffies(overheat_grace_ms))) {
		dev_warn(ec->dev,
			 "die still %d C after %u ms at maximum fan, giving it to the firmware\n",
			 die, overheat_grace_ms);
		return "overheat that maximum fan did not answer";
	}

	return NULL;
}

/*
 * Runs only while we hold the fan. Three jobs, in order of urgency: bail out on
 * overheat, bail out if userspace went away, and notice if the firmware dropped
 * our flag on its own (it does that on some power transitions).
 */
static void honor_ec_watchdog(struct work_struct *work)
{
	struct honor_ec *ec = container_of(work, struct honor_ec, watchdog.work);
	const char *reason = NULL;
	bool rearm = true;
	int ret;

	mutex_lock(&ec->lock);

	if (!ec->manual)
		goto out;

	ret = honor_ec_refresh(ec);
	if (ret) {
		/* Blind manual mode is worse than the stock curve: without
		 * telemetry we cannot tell overheating from a stalled fan.
		 */
		reason = "EC telemetry unavailable";
	} else if ((reason = honor_ec_overheat(ec))) {
		/* Handled inside, which usually means the fan was pinned at
		 * maximum and we keep it. A reason here is the escalation.
		 */
	} else if (deadman_ms &&
		   time_after(jiffies, ec->confirmed + msecs_to_jiffies(deadman_ms))) {
		reason = "no fan1_target write within the deadman timeout";
	} else if (!(ec->mode_flag & EC_MODE_FAN0)) {
		dev_warn(ec->dev,
			 "firmware cleared the manual mode flag, dropping our claim\n");
		ec->manual = false;
		rearm = false;
		goto out;
	}

	if (reason) {
		dev_warn(ec->dev, "returning fan to automatic mode: %s\n", reason);
		if (honor_ec_set_auto(ec))
			dev_err(ec->dev,
				"could not restore automatic mode, will keep trying\n");
		else
			rearm = false;
	}

out:
	if (!ec->manual && !reason)
		rearm = false;
	if (rearm)
		honor_ec_watchdog_arm(ec);
	mutex_unlock(&ec->lock);
}

static umode_t honor_ec_hwmon_visible(const void *data,
				      enum hwmon_sensor_types type,
				      u32 attr, int channel)
{
	switch (type) {
	case hwmon_fan:
		switch (attr) {
		case hwmon_fan_input:
		case hwmon_fan_min:
		case hwmon_fan_max:
			return 0444;
		case hwmon_fan_target:
			return 0644;
		default:
			return 0;
		}
	case hwmon_temp:
		switch (attr) {
		case hwmon_temp_input:
		case hwmon_temp_label:
			return 0444;
		default:
			return 0;
		}
	case hwmon_pwm:
		switch (attr) {
		case hwmon_pwm_input:
			return 0444;
		case hwmon_pwm_enable:
			return 0644;
		default:
			return 0;
		}
	default:
		return 0;
	}
}

static int honor_ec_hwmon_read(struct device *dev, enum hwmon_sensor_types type,
			       u32 attr, int channel, long *val)
{
	struct honor_ec *ec = dev_get_drvdata(dev);
	int ret;

	mutex_lock(&ec->lock);
	ret = honor_ec_refresh(ec);
	if (ret)
		goto out;

	switch (type) {
	case hwmon_fan:
		switch (attr) {
		case hwmon_fan_input:
			*val = ec->rpm;
			break;
		case hwmon_fan_min:
			*val = FAN_RPM_MIN;
			break;
		case hwmon_fan_max:
			*val = FAN_RPM_MAX;
			break;
		case hwmon_fan_target:
			/* In automatic mode the target belongs to the firmware's
			 * curve, so report that rather than our stale request.
			 */
			*val = (ec->mode_flag & EC_MODE_FAN0) ?
				ec->target_rpm : ec->curve_target * 100;
			break;
		default:
			ret = -EOPNOTSUPP;
		}
		break;
	case hwmon_temp:
		*val = (channel == 0 ? ec->temp_cpu : ec->temp2) * 1000;
		break;
	case hwmon_pwm:
		switch (attr) {
		case hwmon_pwm_input:
			/* hwmon defines pwm1 as 0..255, while the EC counts up to
			 * its own ceiling (0x1843). Scale, or percentages computed
			 * by userspace would be against the wrong full scale.
			 */
			*val = DIV_ROUND_CLOSEST(ec->pwm * 255, ec->pwm_ceiling);
			break;
		case hwmon_pwm_enable:
			*val = (ec->mode_flag & EC_MODE_FAN0) ? 1 : 2;
			break;
		default:
			ret = -EOPNOTSUPP;
		}
		break;
	default:
		ret = -EOPNOTSUPP;
	}

out:
	mutex_unlock(&ec->lock);
	return ret;
}

static int honor_ec_hwmon_write(struct device *dev, enum hwmon_sensor_types type,
				u32 attr, int channel, long val)
{
	struct honor_ec *ec = dev_get_drvdata(dev);
	int ret;

	mutex_lock(&ec->lock);

	if (type == hwmon_pwm && attr == hwmon_pwm_enable) {
		switch (val) {
		case 2:
			ret = honor_ec_set_auto(ec);
			if (!ret) {
				cancel_delayed_work(&ec->watchdog);
				dev_info(ec->dev, "automatic mode: firmware curve\n");
			}
			break;
		case 1:
			/*
			 * With no target given yet, adopt the curve's current
			 * one so that taking over does not change the speed by
			 * itself. If the curve has the fan stopped, start from
			 * the slowest speed the firmware will hold instead of
			 * inheriting the stop: turning the fan off must be an
			 * explicit fan1_target=0, never a side effect of
			 * entering manual mode.
			 */
			if (!ec->target_set) {
				ret = honor_ec_refresh(ec);
				if (ret)
					break;
				ec->target_rpm = max(ec->curve_target * 100u,
						     (unsigned int)FAN_RPM_MIN);
			}
			ret = honor_ec_set_manual(ec, ec->target_rpm);
			if (!ret) {
				honor_ec_watchdog_arm(ec);
				dev_info(ec->dev, "manual mode: target %u rpm\n",
					 ec->target_rpm);
			}
			break;
		default:
			/* hwmon's canonical meaning of 0 is "no control, full
			 * speed", which is the opposite of what this EC does
			 * with a zero target. Refuse it and make userspace say
			 * fan1_target=0 out loud instead.
			 */
			ret = -EINVAL;
		}
		goto out;
	}

	if (type == hwmon_fan && attr == hwmon_fan_target) {
		if (val != 0 && (val < FAN_RPM_MIN || val > FAN_RPM_MAX)) {
			ret = -EINVAL;
			goto out;
		}
		ec->target_set = true;
		if (!ec->manual) {
			/* Remember it, but do not take over the fan behind
			 * userspace's back: that needs pwm1_enable=1.
			 */
			ec->target_rpm = val;
			ret = 0;
			goto out;
		}
		ret = honor_ec_set_manual(ec, val);	/* also refreshes the deadman */
		goto out;
	}

	ret = -EOPNOTSUPP;

out:
	mutex_unlock(&ec->lock);
	return ret;
}

static const char * const honor_ec_temp_labels[] = { "CPU", "EC sensor 2" };

static int honor_ec_hwmon_read_string(struct device *dev,
				      enum hwmon_sensor_types type, u32 attr,
				      int channel, const char **str)
{
	if (type != hwmon_temp || attr != hwmon_temp_label)
		return -EOPNOTSUPP;
	if (channel >= ARRAY_SIZE(honor_ec_temp_labels))
		return -EINVAL;

	*str = honor_ec_temp_labels[channel];
	return 0;
}

static const struct hwmon_channel_info * const honor_ec_hwmon_info[] = {
	HWMON_CHANNEL_INFO(fan,
			   HWMON_F_INPUT | HWMON_F_TARGET | HWMON_F_MIN | HWMON_F_MAX),
	HWMON_CHANNEL_INFO(temp,
			   HWMON_T_INPUT | HWMON_T_LABEL,
			   HWMON_T_INPUT | HWMON_T_LABEL),
	HWMON_CHANNEL_INFO(pwm, HWMON_PWM_INPUT | HWMON_PWM_ENABLE),
	NULL
};

static const struct hwmon_ops honor_ec_hwmon_ops = {
	.is_visible = honor_ec_hwmon_visible,
	.read = honor_ec_hwmon_read,
	.read_string = honor_ec_hwmon_read_string,
	.write = honor_ec_hwmon_write,
};

static const struct hwmon_chip_info honor_ec_chip_info = {
	.ops = &honor_ec_hwmon_ops,
	.info = honor_ec_hwmon_info,
};

/*
 * deadman_timeout is the one non-standard attribute here: hwmon has no concept
 * of "userspace must keep proving it is alive". Writing fan1_target counts as
 * the proof, so a control loop needs no separate protocol.
 */
static ssize_t deadman_timeout_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "%u\n", deadman_ms / 1000);
}

static ssize_t deadman_timeout_store(struct device *dev,
				     struct device_attribute *attr,
				     const char *buf, size_t count)
{
	struct honor_ec *ec = dev_get_drvdata(dev);
	unsigned int secs;
	int ret;

	ret = kstrtouint(buf, 10, &secs);
	if (ret)
		return ret;
	if (secs > 3600)
		return -EINVAL;

	mutex_lock(&ec->lock);
	deadman_ms = secs * 1000;
	ec->confirmed = jiffies;
	mutex_unlock(&ec->lock);

	dev_info(dev, "deadman timeout set to %u s%s\n", secs,
		 secs ? "" : " (disabled)");
	return count;
}
static DEVICE_ATTR_RW(deadman_timeout);

static struct attribute *honor_ec_attrs[] = {
	&dev_attr_deadman_timeout.attr,
	NULL
};
ATTRIBUTE_GROUPS(honor_ec);

static void honor_ec_destroy_wq(void *wq)
{
	destroy_workqueue(wq);
}

static int honor_ec_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct device *hwmon;
	struct honor_ec *ec;
	acpi_handle handle;
	acpi_status status;
	int ret;

	status = acpi_get_handle(NULL, EC_PATH, &handle);
	if (ACPI_FAILURE(status)) {
		dev_err(dev, "%s not found: %s\n", EC_PATH,
			acpi_format_exception(status));
		return -ENODEV;
	}
	if (!acpi_has_method(handle, EC_METHOD_READ) ||
	    !acpi_has_method(handle, EC_METHOD_WRITE)) {
		dev_err(dev, "%s.%s/%s missing\n", EC_PATH, EC_METHOD_READ,
			EC_METHOD_WRITE);
		return -ENODEV;
	}

	ec = devm_kzalloc(dev, sizeof(*ec), GFP_KERNEL);
	if (!ec)
		return -ENOMEM;

	ec->dev = dev;
	ec->handle = handle;
	mutex_init(&ec->lock);
	INIT_DELAYED_WORK(&ec->watchdog, honor_ec_watchdog);
	platform_set_drvdata(pdev, ec);

	ec->tz = thermal_zone_get_zone_by_name(TZ_NAME);
	if (IS_ERR(ec->tz)) {
		ec->tz = NULL;
		dev_warn(dev,
			 "thermal zone '%s' not found (yet); until it appears the watchdog falls back to the EC sensor with a %u C limit, which is a much weaker guard\n",
			 TZ_NAME, temp_max_ec);
	}

	ec->wq = alloc_ordered_workqueue("honor_ec_fan", WQ_MEM_RECLAIM);
	if (!ec->wq)
		return -ENOMEM;
	ret = devm_add_action_or_reset(dev, honor_ec_destroy_wq, ec->wq);
	if (ret)
		return ret;

	/* Prove the mailbox works before advertising anything, and learn the PWM
	 * full scale while we are at it: the ceiling is a register, not a
	 * constant, so read it rather than hardcoding the 204 seen here.
	 */
	mutex_lock(&ec->lock);
	ret = honor_ec_read_raw(ec, EC_PWM_CEILING, &ec->pwm_ceiling);
	if (!ret && !ec->pwm_ceiling) {
		dev_err(dev, "PWM ceiling reads as 0, refusing to bind\n");
		ret = -ENODEV;
	}
	if (!ret)
		ret = honor_ec_refresh(ec);
	mutex_unlock(&ec->lock);
	if (ret) {
		dev_err(dev, "initial EC read failed, not binding\n");
		return ret;
	}

	dev_info(dev, "EC mailbox ok: fan %u rpm, CPU %u C, sensor2 %u C, pwm %u/%u, mode %#02x\n",
		 ec->rpm, ec->temp_cpu, ec->temp2, ec->pwm, ec->pwm_ceiling,
		 ec->mode_flag);

	if (ec->mode_flag & EC_MODE_FAN0)
		dev_warn(dev, "fan was already in manual mode; returning it to the firmware\n");

	/* Whatever state we found, start from the firmware's own curve. */
	mutex_lock(&ec->lock);
	ret = honor_ec_set_auto(ec);
	mutex_unlock(&ec->lock);
	if (ret)
		return ret;

	hwmon = devm_hwmon_device_register_with_info(dev, "honor_ec_fan", ec,
						    &honor_ec_chip_info,
						    honor_ec_groups);
	if (IS_ERR(hwmon))
		return PTR_ERR(hwmon);

	return 0;
}

/* Stop steering the fan and give it back to the firmware. */
static void honor_ec_release(struct honor_ec *ec, const char *why)
{
	cancel_delayed_work_sync(&ec->watchdog);

	mutex_lock(&ec->lock);
	if (honor_ec_set_auto(ec))
		dev_err(ec->dev, "FAILED to restore automatic mode on %s\n", why);
	else
		dev_info(ec->dev, "automatic mode restored on %s\n", why);
	mutex_unlock(&ec->lock);
}

static void honor_ec_remove(struct platform_device *pdev)
{
	honor_ec_release(platform_get_drvdata(pdev), "unload");
}

/*
 * Reached from kernel_restart_prepare() via device_shutdown(), which covers
 * reboot, poweroff and kexec alike -- process context, so the ACPI methods are
 * usable exactly as everywhere else.
 *
 * Without this the flag would survive into whatever runs next: the firmware
 * does not clear it by itself, and a kexec'd kernel would inherit a fan nobody
 * is steering. A cold boot is different only because the EC loses power.
 */
static void honor_ec_shutdown(struct platform_device *pdev)
{
	struct honor_ec *ec = platform_get_drvdata(pdev);

	if (!ec->manual)
		return;
	honor_ec_release(ec, "shutdown");
}

/*
 * The flag's behaviour across suspend is not established on hardware, and the
 * firmware is known to clear it on some power transitions anyway. Give the fan
 * back before sleeping and let userspace re-take it after resume.
 */
static int honor_ec_suspend(struct device *dev)
{
	struct honor_ec *ec = dev_get_drvdata(dev);

	cancel_delayed_work_sync(&ec->watchdog);

	mutex_lock(&ec->lock);
	if (ec->manual && suspend_restore) {
		dev_info(dev, "suspend: returning fan to automatic mode\n");
		if (honor_ec_set_auto(ec))
			dev_err(dev, "suspend: could not restore automatic mode\n");
	} else if (ec->manual) {
		dev_warn(dev, "suspend: leaving manual mode set (suspend_restore=0)\n");
	}
	ec->valid = false;
	mutex_unlock(&ec->lock);

	return 0;
}

/*
 * Nothing to restore here on purpose: re-taking the fan is userspace's job.
 * What we must do is pick supervision back up if we still hold the fan, and not
 * count the time spent asleep against the deadman -- userspace was frozen and
 * had no chance to confirm.
 */
static int honor_ec_resume(struct device *dev)
{
	struct honor_ec *ec = dev_get_drvdata(dev);

	mutex_lock(&ec->lock);
	ec->valid = false;
	if (ec->manual) {
		ec->confirmed = jiffies;
		honor_ec_watchdog_arm(ec);
		dev_info(dev, "resume: still in manual mode, watchdog re-armed\n");
	}
	mutex_unlock(&ec->lock);

	return 0;
}

static DEFINE_SIMPLE_DEV_PM_OPS(honor_ec_pm, honor_ec_suspend, honor_ec_resume);

static struct platform_driver honor_ec_driver = {
	.driver = {
		.name = "honor_ec_fan",
		.pm = pm_sleep_ptr(&honor_ec_pm),
	},
	.probe = honor_ec_probe,
	.remove = honor_ec_remove,
	.shutdown = honor_ec_shutdown,
};

static struct platform_device *honor_ec_pdev;

static const struct dmi_system_id honor_ec_dmi[] = {
	{
		.matches = {
			DMI_MATCH(DMI_SYS_VENDOR, "HONOR"),
			DMI_MATCH(DMI_PRODUCT_NAME, "BRI-XX"),
		},
	},
	{ }
};
MODULE_DEVICE_TABLE(dmi, honor_ec_dmi);

static int __init honor_ec_init(void)
{
	int ret;

	if (!dmi_check_system(honor_ec_dmi) && !force) {
		pr_info("honor_ec_fan: unsupported machine, pass force=1 to override\n");
		return -ENODEV;
	}

	ret = platform_driver_register(&honor_ec_driver);
	if (ret)
		return ret;

	honor_ec_pdev = platform_device_register_simple("honor_ec_fan", -1, NULL, 0);
	if (IS_ERR(honor_ec_pdev)) {
		platform_driver_unregister(&honor_ec_driver);
		return PTR_ERR(honor_ec_pdev);
	}

	return 0;
}

static void __exit honor_ec_exit(void)
{
	platform_device_unregister(honor_ec_pdev);
	platform_driver_unregister(&honor_ec_driver);
}

module_init(honor_ec_init);
module_exit(honor_ec_exit);

MODULE_DESCRIPTION("Fan control and thermal telemetry for HONOR MagicBook BRI-XX");
MODULE_AUTHOR("kira");
MODULE_LICENSE("GPL");
