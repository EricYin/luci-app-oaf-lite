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
# ║ 显式，五段文件由 install 段逐条拷贝。代价多 10 行，收益是编译行为完全     ║
# ║ 可预测 —— 这条路线在 ponwrt 上实际编过、刷过机。                          ║
# ╚══════════════════════════════════════════════════════════════════════════╝
#
# 单独编译本包（在 openwrt 源码根目录，包放 package/ 下任意子目录）：
#   make package/luci-app-oaf-lite/compile V=s
#
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-oaf-lite
PKG_VERSION:=1.0.0
# r5：在线时长判据改看 AP 关联状态、act/onl 跨重启恢复、新增采样器总开关。
# 内容变了就升一格，否则固件里显示的还是 r4，跟上一版分不出谁是谁。
PKG_RELEASE:=5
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
# ║ [3/4] Package/install —— 五段文件逐条落盘                                 ║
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

	# (d) root/ → 根（etc/config、etc/init.d、etc/uci-defaults、etc/fwxd、
	#     usr/lib/lua/luci/{oaf_lite.lua,oaf_app_names.lua,i18n}、usr/share/oaf_status）
	#
	#     ★ etc/fwxd/feature.local.cfg 就在这棵树里，靠这一行装到
	#       /etc/fwxd/feature.local.cfg。它是应用名能不能显示的前提：
	#       oaf_lite.c 只在「正库同目录」找这个文件名，路径写死，不能挪。
	#       2026-11-30 那次刷机后 app 全是 OTHER、设备上 /etc/fwxd 根本不存在，
	#       原因就是这份文件当时还放在 tools/ 下、没有任何安装规则 ——
	#       只改了源码没改 install 段，编译必然「成功」但功能必然缺失。
	$(INSTALL_DIR) $(1)
	$(CP) ./root/. $(1)/

	# (e) 官方私有特征库：可选注入（**不入库**）
	#     feature.cfg / feature.bin 是购买来的库，文件头写明「仅限购买者个人
	#     使用，严禁公开给任何第三方或集成到固件中出售」。本仓库是公开的，所以
	#     这两份文件不进 git（见 .gitignore 的 private/），只有本地私有编译时
	#     手动放进去：
	#         luci-app-oaf-lite/private/feature.bin
	#         luci-app-oaf-lite/private/feature.cfg
	#     放进去 → 编进固件，刷完机就有全部官方协议特征；
	#     没放   → 静默跳过，固件里只有 feature.local.cfg 那 40 多个高频域名，
	#              长尾应用落到 OTHER（不报错、不影响编译）。
	#     已经刷好机的设备想补库，不用重编：跑 tools/install-feature-lib.sh。
	#
	#     写法用 shell 的 if，不用 make 内建的 if 函数：后者按逗号切参数，echo
	#     里只要出现一个逗号就会被切成三段；而且最后一条命令是 INSTALL_DATA，
	#     它失败时整段返回非零，构建会红 —— 不会静默出一个没有特征库的固件。
	#     全程不用 shell 变量，回避 $$ 转义层数的问题。
	#
	#     ★ 这里的注释会被 make 求值：define 块在 BuildPackage 展开时整体
	#       变成变量值，# 已经不是 makefile 注释而只是普通文本。所以注释里
	#       绝不能出现 dollar 加左括号，否则会被当成 make 函数调用 ——
	#       2026-11-30 就是这么挂的：
	#         Makefile:97: *** insufficient number of arguments (1) to function 'if'.  Stop.
	if [ -f ./private/feature.cfg ]; then \
		echo "  + /etc/fwxd/feature.cfg (private 不入库)"; \
		$(INSTALL_DIR) $(1)/etc/fwxd; \
		$(INSTALL_DATA) ./private/feature.cfg $(1)/etc/fwxd/feature.cfg; \
	fi
	if [ -f ./private/feature.bin ]; then \
		echo "  + /etc/fwxd/feature.bin (private 不入库)"; \
		$(INSTALL_DIR) $(1)/etc/fwxd; \
		$(INSTALL_DATA) ./private/feature.bin $(1)/etc/fwxd/feature.bin; \
	fi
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
	chmod 0644 /etc/fwxd/feature.local.cfg 2>/dev/null
	# 特征库自检：官方库不进固件（私有授权），缺了只会让长尾应用变 OTHER。
	# 这里把话说明白，省得下次又变成「怎么协议库没安装」的悬案。
	if [ ! -s /etc/fwxd/feature.cfg ] && [ ! -s /etc/fwxd/feature.bin ]; then
		echo "  ! /etc/fwxd/ 下只有 feature.local.cfg（项目自带的补充库）。"
		echo "    官方私有特征库不随固件分发，需要的话把 feature.cfg/feature.bin"
		echo "    放进 /etc/fwxd/ 后 /etc/init.d/oaf-lite restart。"
	fi
	[ -x /etc/init.d/oaf-lite ] && /etc/init.d/oaf-lite enable
	rm -f /tmp/luci-indexcache* 2>/dev/null
	rm -rf /tmp/luci-modulecache/ 2>/dev/null
	/etc/init.d/rpcd reload 2>/dev/null
	exit 0
}
endef

$(eval $(call BuildPackage,luci-app-oaf-lite))
