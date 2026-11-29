# SPDX-License-Identifier: GPL-2.0-or-later
#
# luci-app-oaf-lite —— 终端流量统计（User List）
#
# 本仓库自包含：C 采样器 + LuCI 页面 + 配置 + 服务，一个包出全部内容。
# 目录约定（全部由 feeds/luci/luci.mk 自动处理）：
#   src/       → 编译成 /usr/bin/oaf-lite（make clean compile install）
#   luasrc/    → /usr/lib/lua/luci/{controller,model,view}/
#   htdocs/    → /www/
#   root/      → 原样铺到根（etc/、usr/share/ 等非标准路径都放这里）
#
# 单独编译本包：
#   make package/luci-app-oaf-lite/compile V=s
#
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-oaf-lite
PKG_VERSION:=1.0.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0-or-later
PKG_MAINTAINER:=xxosdev <https://github.com/xxosdev>

LUCI_TITLE:=User List · 终端流量统计（lightweight L7 sampler）
LUCI_URL:=https://github.com/xxosdev/luci-app-oaf-lite
LUCI_DEPENDS:=+luci-compat +luci-lib-jsonc +luci-lib-nixio +libuci-lua +libpthread +conntrack
LUCI_DESCRIPTION:=Client list / detail pages backed by a self-contained C sampler. \
	Reads the OAF plaintext feature library for app names, samples the first packets \
	of each flow, and accounts bytes through conntrack or the Airoha AN7581 PPE \
	per-flow counters.

# 说明：luci.mk 生成的 Package 定义不支持 CONFLICTS 字段，所以这里不声明
# 「与完整版 oaf 互斥」。如果两个都装会抢 /www/cgi-bin 和 /etc/config 下的文件，
# 装之前先 opkg/apk del luci-app-oaf 即可。

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ postinst：兜执行位 + 刷新菜单缓存                                          ║
# ╠══════════════════════════════════════════════════════════════════════════╣
# ║ 为什么需要：htdocs/cgi-bin/oaf_live 是可执行脚本，某些检出方式（zip 下载、  ║
# ║ CI 的 actions/checkout）会丢掉 0755，导致页面 500。这里装完再修一次。      ║
# ║ 必须在 include luci.mk 之前定义，否则会被 luci.mk 的默认实现覆盖。          ║
# ╚══════════════════════════════════════════════════════════════════════════╝
define Package/luci-app-oaf-lite/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	chmod 0755 /www/cgi-bin/oaf_live 2>/dev/null
	chmod 0755 /etc/init.d/oaf-lite 2>/dev/null
	[ -x /etc/init.d/oaf-lite ] && /etc/init.d/oaf-lite enable
	rm -f /tmp/luci-indexcache*
	rm -rf /tmp/luci-modulecache/
	/etc/init.d/rpcd reload 2>/dev/null
	exit 0
}
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
