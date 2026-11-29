# SPDX-License-Identifier: GPL-2.0-or-later
#
# luci-app-oaf-lite —— 终端流量统计（User List）
#
# 自包含：C 采样器 + LuCI 页面 + 配置 + 服务，一个包装全部内容。
#
# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ 为什么用 package.mk 而不是 feeds/luci/luci.mk                            ║
# ╠══════════════════════════════════════════════════════════════════════════╣
# ║ luci.mk 会自动铺 src/luasrc/htdocs/root 四层，但它对 src/ 的约定是        ║
# ║ `make clean compile`（不是 make all），且要求 feeds/luci 已安装、         ║
# ║ LUCI_* 变量齐全。这些约定一旦对不上，报错发生在编译 40 分钟之后。        ║
# ║                                                                          ║
# ║ 这里改用 ponwrt（61555012/Actions-OpenWrt-ponwrt）里已经跑通的           ║
# ║ package.mk 写法：Build/Prepare + Build/Compile + Package/install 全部     ║
# ║ 显式，四层文件由 install 段逐条拷贝。代价多 10 行，收益是编译行为完全     ║
# ║ 可预测 —— 这条路线在 ponwrt 上实际编过、刷过机。                          ║
# ╚══════════════════════════════════════════════════════════════════════════╝
#
# 单独编译本包（在 openwrt 源码根目录，包放 package/ 下任意子目录）：
#   make package/luci-app-oaf-lite/compile V=s
#
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-oaf-lite
PKG_VERSION:=1.0.0
PKG_RELEASE:=3
PKG_LICENSE:=GPL-2.0-or-later
PKG_MAINTAINER:=xxosdev <https://github.com/xxosdev>

include $(INCLUDE_DIR)/package.mk

# ┌──────────────────────────────────────────────────────────────────────────┐
# │ 依赖说明                                                                 │
# ├──────────────────────────────────────────────────────────────────────────┤
# │ +luci-base        菜单框架                                                │
# │ +luci-compat      Lua controller / CBI 在新版 LuCI 上的兼容层             │
# │ +luci-lib-jsonc   页面读 JSON（luci.oaf_lite 用）                         │
# │ +luci-lib-nixio   CGI 里的文件/时间操作                                   │
# │ +libuci-lua       luci.oaf_lite 读 /etc/config/oaf-lite                   │
# │ +lua              /www/cgi-bin/oaf_live 的 shebang 是 #!/usr/bin/lua      │
# │ +conntrack        acct.c 用 `conntrack -E` 收 DESTROY 事件（有 fallback） │
# │ +iw               wifi.c 用 `iw dev X station dump` 读 WiFi per-station  │
# │                   硬件计数。没有它也能跑，只是 WiFi 客户端的流量只能退回  │
# │                   conntrack，卸载流会冻住 → 数字偏小                     │
# │                                                                          │
# │ 刻意不写 +libpthread —— 源码里没有任何 pthread_ 调用，musl 目标下少一个   │
# │ 可能解析不到的依赖就少一个坑。                                            │
# └──────────────────────────────────────────────────────────────────────────┘
define Package/luci-app-oaf-lite
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=User List · 终端流量统计（lightweight L7 sampler）
  URL:=https://github.com/xxosdev/luci-app-oaf-lite
  DEPENDS:=+luci-base +luci-compat +luci-lib-jsonc +luci-lib-nixio +libuci-lua +lua +conntrack +iw
  CONFLICTS:=luci-app-oaf
endef

define Package/luci-app-oaf-lite/description
  Client list / detail pages backed by a self-contained C sampler. Reads the
  OAF plaintext feature library for app names, samples the first packets of
  each flow, and accounts bytes through conntrack or the Airoha AN7581 PPE
  per-flow counters.
endef

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ [1/4] Build/Prepare —— src/ 摊平到 PKG_BUILD_DIR                         ║
# ╚══════════════════════════════════════════════════════════════════════════╝
define Build/Prepare
	$(INSTALL_DIR) $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ [2/4] Build/Compile —— 调 src/Makefile 的默认目标（all → oaf-lite）       ║
# ╠══════════════════════════════════════════════════════════════════════════╣
# ║ CROSS= 必须留空：OpenWrt 的 TARGET_CC 已经是完整路径的交叉编译器，         ║
# ║ 再拼前缀会变成 "xxx-gcc/path/to/gcc"。                                    ║
# ║ CFLAGS 里 -std=gnu99 / -D_GNU_SOURCE 必须显式给 —— 命令行赋值会覆盖       ║
# ║ src/Makefile 里的 `CFLAGS ?=` 默认值。                                    ║
# ╚══════════════════════════════════════════════════════════════════════════╝
define Build/Compile
	$(MAKE) -C $(PKG_BUILD_DIR) \
		CC="$(TARGET_CC)" \
		CROSS= \
		CFLAGS="$(TARGET_CFLAGS) -O2 -Wall -Wextra -std=gnu99 -D_GNU_SOURCE" \
		LDFLAGS="$(TARGET_LDFLAGS)"
endef

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ [3/4] Package/install —— 四层文件逐条落盘                                 ║
# ╠══════════════════════════════════════════════════════════════════════════╣
# ║ 全部用 $(CP)（= cp -fpR）：-p 保住执行位，oaf_live / init.d 必须 0755。    ║
# ║ `./xxx/.` 是把目录内容铺进目标目录，而不是多套一层同名目录。              ║
# ╚══════════════════════════════════════════════════════════════════════════╝
define Package/luci-app-oaf-lite/install
	# (a) 采样器二进制
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/oaf-lite $(1)/usr/bin/oaf-lite

	# (b) htdocs/ → /www（页面静态资源 + cgi-bin/oaf_live）
	#     ├─ oaf/app_icons/<id>.png   应用图标（569 个官方 id + 20011 微软）
	#     └─ oui/                     IEEE 前缀表 + 38 个品牌 logo + oui.js
	#         ↑ 前端 user_list.htm 里 OUI_BASE='<%=resource%>/oui'，
	#           vendors-*.json 和 <brand>.svg 都从这里取；少了它控制台会刷
	#           "vendors-d337209f8c00.json 404" / "xiaomi.svg 404"，
	#           设备头像全部退化成线稿。整目录随 htdocs 一起铺，不需要额外规则。
	$(INSTALL_DIR) $(1)/www
	$(CP) ./htdocs/. $(1)/www/

	# (c) luasrc/ → /usr/lib/lua/luci（controller / model / view）
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci
	$(CP) ./luasrc/. $(1)/usr/lib/lua/luci/

	# (d) root/ → 根（etc/config、etc/init.d、etc/uci-defaults、
	#     usr/lib/lua/luci/{oaf_lite.lua,oaf_app_names.lua,i18n}、usr/share/oaf_status）
	$(INSTALL_DIR) $(1)
	$(CP) ./root/. $(1)/
endef

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ [4/4] postinst —— 兜执行位 + 开服务 + 刷菜单缓存                          ║
# ╠══════════════════════════════════════════════════════════════════════════╣
# ║ 为什么需要：某些检出方式（zip 下载、CI 的 actions/checkout）会丢 0755，    ║
# ║ 导致 CGI 500。这里装完再修一次，幂等且全部容错。                          ║
# ╚══════════════════════════════════════════════════════════════════════════╝
define Package/luci-app-oaf-lite/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	chmod 0755 /www/cgi-bin/oaf_live 2>/dev/null
	chmod 0755 /etc/init.d/oaf-lite 2>/dev/null
	[ -x /etc/init.d/oaf-lite ] && /etc/init.d/oaf-lite enable
	rm -f /tmp/luci-indexcache* 2>/dev/null
	rm -rf /tmp/luci-modulecache/ 2>/dev/null
	/etc/init.d/rpcd reload 2>/dev/null
	exit 0
}
endef

$(eval $(call BuildPackage,luci-app-oaf-lite))
