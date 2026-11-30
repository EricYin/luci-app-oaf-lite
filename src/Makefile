# SPDX-License-Identifier: GPL-2.0-or-later
#
# oaf-lite —— 独立的 C 采样器，被 luci-app-oaf-lite 的 Build/Compile 调用。
#
# 三个入口，别混用：
#   make                     本机 gcc 编译（快速语法/逻辑验证）
#   make selftest            跑内置协议/特征库自测
#   make install DESTDIR=..  OpenWrt 打包用（luci.mk 的 Build/Install/Default 会调）
#
# 交叉编译：OpenWrt 通过命令行传 CC/LDFLAGS，会覆盖下面的默认值，
# 所以这里不写死 CROSS 前缀，只用 CROSS 变量给手动交叉编译留口子。
#
# 相对原版的两处改动（迁移时必须保留，否则包编不出来）：
#   1. 新增 install 目标 —— luci.mk 的 Build/Install/Default 靠它把二进制放进包
#   2. selftest 的特征库路径改成可覆盖（原版写死 ../files/etc/fwxd/feature.cfg，
#      那个路径是 ponwrt 的叠加层，独立仓库里不存在）

CC      ?= gcc
CROSS   ?=
CFLAGS  ?= -O2 -Wall -Wextra -std=gnu99 -D_GNU_SOURCE
LDFLAGS ?=
PREFIX  ?= /usr
DESTDIR ?=

SRCS   = oaf_lite.c feature.c probe.c acct.c wifi.c ppe.c util.c
OBJS   = $(SRCS:.c=.o)
TARGET = oaf-lite

FEATURE_CFG ?= /etc/oaf-lite/feature.cfg

.PHONY: all compile clean install selftest

all: $(TARGET)

# luci.mk 的 Build/Compile 执行的是 `make clean compile`，不是 `make all`。
# 少了这个目标，编译期会报 "No rule to make target 'compile'"。
compile: $(TARGET)

$(TARGET): $(OBJS)
	$(CROSS)$(CC) $(LDFLAGS) -o $@ $(OBJS) -lm

%.o: %.c common.h
	$(CROSS)$(CC) $(CFLAGS) -c -o $@ $<

# luci.mk 的 Build/Install/Default 会执行 make install DESTDIR=<pkg_root>
install: $(TARGET)
	install -d $(DESTDIR)$(PREFIX)/bin
	install -m 0755 $(TARGET) $(DESTDIR)$(PREFIX)/bin/$(TARGET)

selftest: $(TARGET)
	./$(TARGET) --selftest -f $(FEATURE_CFG)

clean:
	rm -f $(OBJS) $(TARGET)
