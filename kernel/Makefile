obj-m += honor_ec_fan.o

KDIR ?= /lib/modules/$(shell uname -r)/build
PWD  := $(CURDIR)

# Chimera builds its kernels with clang, so out-of-tree modules must match.
LLVM ?= 1

all:
	$(MAKE) -C $(KDIR) M=$(PWD) LLVM=$(LLVM) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) LLVM=$(LLVM) clean

# Lay out a clean source tree for ckms. Copying this directory wholesale would
# also carry the build artifacts and the test scripts, and ckms would then
# rebuild on top of objects from a different kernel -- or, as happened once,
# find everything up to date and register a module it never built.
CKMS_VERSION ?= 0.1
CKMS_DIR ?= /usr/src/honor_ec_fan-$(CKMS_VERSION)

ckms-src:
	install -d $(CKMS_DIR)
	install -m 644 honor_ec_fan.c Makefile ckms.ini $(CKMS_DIR)/
	@echo "laid out $(CKMS_DIR); next:"
	@echo "  ckms add $(CKMS_DIR)"
	@echo "  ckms build honor_ec_fan=$(CKMS_VERSION)"
	@echo "  ckms install honor_ec_fan=$(CKMS_VERSION)"

.PHONY: all clean ckms-src
