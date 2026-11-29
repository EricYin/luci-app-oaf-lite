# luci-app-oaf-lite

终端流量统计（User List）。自包含的 OpenWrt 插件包：一个 C 采样器 + LuCI 页面 + 配置 + 服务。

从 [61555012/Actions-OpenWrt-ponwrt](https://github.com/61555012/Actions-OpenWrt-ponwrt) 的 `luci-app-oaf-lite` 与 `files/` 叠加层合并而来，改成标准插件包结构，可直接被任意 OpenWrt/ImmortalWrt 构建仓库 clone 使用。

---

## 目录结构

```
luci-app-oaf-lite/
├── Makefile                        # 包定义（package.mk 显式装配）
├── src/                            # C 采样器 → /usr/bin/oaf-lite
│   ├── Makefile                    # all / compile / install / selftest / clean
│   ├── oaf_lite.c                  # 主程序
│   ├── acct.c                      # 流量记账（conntrack 差分）
│   ├── probe.c                     # 首包采样（TLS/HTTP/QUIC/DNS）
│   ├── feature.c                   # OAF 特征库解析
│   ├── util.c
│   └── common.h
├── luasrc/                         # → /usr/lib/lua/luci/
│   ├── controller/oaf_status_users.lua
│   ├── model/cbi/oaf_status/{user_list,user_detail}.lua
│   └── view/oaf_status/{user_list,user_detail}.htm
├── htdocs/                         # → /www/
│   ├── cgi-bin/oaf_live            # 实时查询 CGI（必须 0755）
│   └── luci-static/resources/
│       ├── oaf_status/             # 页面 JS/CSS + echarts + jquery
│       └── oaf/app_icons/          # 应用图标（3.4MB）
└── root/                           # → 原样铺到 /
    ├── etc/config/oaf-lite
    ├── etc/init.d/oaf-lite
    ├── etc/uci-defaults/99-oaf-lite
    ├── etc/oaf-lite/nicknames.json
    ├── usr/lib/lua/luci/{oaf_lite.lua,oaf_app_names.lua}
    ├── usr/lib/lua/luci/i18n/oaf_status.zh-cn.lmo
    └── usr/share/oaf_status/{vendors.json,i18n-base64/}
```

装配用 `package.mk` 显式写死，不依赖 `feeds/luci/luci.mk` 的自动铺层：`Build/Prepare` 把 `src/` 摊到 `$(PKG_BUILD_DIR)`，`Build/Compile` 调 `src/Makefile` 的 `all`，`Package/install` 逐条 `$(CP)` 落 `htdocs/`→`/www`、`luasrc/`→`/usr/lib/lua/luci`、`root/`→`/`。

> 为什么不用 luci.mk：它对 `src/` 的约定是 `make clean compile`（不是 `make all`），还要求 `feeds/luci` 已装、`LUCI_*` 变量齐全。约定对不上的报错会发生在编译 40 分钟之后。`package.mk` 的写法是从 ponwrt（`61555012/Actions-OpenWrt-ponwrt`）里实际编过、刷过机的同名包照搬的。

---

## 引入到构建仓库

在 `diy-part1.sh` 里加一块（`PKG_DIR` 是该脚本里已定义的 `package/custom`）：

```sh
# ╔══════════════════════════════════════════════════════════════════════╗
# ║ [BLOCK-02] luci-app-oaf-lite（终端流量统计）                          ║
# ║ 关闭：BLOCK_02_OAF_LITE_ENABLE=false，或本块整体行首加 #               ║
# ╚══════════════════════════════════════════════════════════════════════╝
BLOCK_02_OAF_LITE_ENABLE=true
if [ "$BLOCK_02_OAF_LITE_ENABLE" = "true" ]; then
  clone https://github.com/xxosdev/luci-app-oaf-lite "$PKG_DIR/luci-app-oaf-lite" main
fi
```

再在机型 `.config`（或 `diy-part2.sh`）里选中：

```
CONFIG_PACKAGE_luci-app-oaf-lite=y
```

---

## 构建期容易踩的三个坑

### 1. `htdocs/cgi-bin/oaf_live` 丢执行位

`luci.mk` 用 `cp -pR` 装 htdocs，理论上保留权限，但 `actions/checkout` 和 zip 下载会丢掉 0755。丢了的表现是页面报 500、`/cgi-bin/oaf_live` 404。

已在 `Makefile` 的 `postinst` 里兜了一次 `chmod 0755`。改文件后记得本地 `git update-index --chmod=+x` 确认 git 里也是 0755：

```sh
git ls-files -s htdocs/cgi-bin/oaf_live     # 应为 100755
```

### 2. 文本文件必须是 LF（CRLF 会直接搞坏包）

上游是在 Windows 上检出/打包的，`core.autocrlf=true` 会给所有文本文件加 `\r\n`。后果：

- `#!/bin/sh\r` → 设备上 `/bin/sh: bad interpreter: No such file or directory`
- Makefile 的 recipe 行尾带 `\r` → `make: /bin/sh: not found` 或命令名后面多一个怪字符
- `.lua` 文件带 `\r` → Lua 语法还能过，但字符串/正则里会多字符

本仓库已加 `.gitattributes`（`* text=auto eol=lf`，`*.png` / `*.lmo` 标为 binary），
并在首次提交前把 603 个文件全量转过 LF。**以后改文件如果又出现 CRLF，先查编辑器设置。**

```sh
grep -rlc $'\r' --include='*.sh' --include='*.lua' --include='Makefile' .   # 应为空
```

### 3. i18n 域名和包名不一致

代码里翻译域名是 `oaf_status`（`luci.i18n.loadc("oaf_status")`），而 `luci.mk` 按包名推出的域名是 `oaf-lite`。放 `po/` 目录会生成 `oaf-lite.zh-cn.lmo`，页面找不到翻译，全变英文。

**处理办法：不放 `po/`，直接把预编译的 `.lmo` 塞进 `root/usr/lib/lua/luci/i18n/oaf_status.zh-cn.lmo`。** 绕开 luci.mk 的翻译流水线，包也更小。

要重新生成 lmo（改了翻译后）：

```sh
po2lmo oaf_status.zh-cn.po oaf_status.zh-cn.lmo
```

`root/usr/share/oaf_status/i18n-base64/*.b64` 是运行时可切换的语言包（页面里能装），和上面的 lmo 是两套东西，别删。

---

## 与上游的差异

| 文件 | 改动 | 原因 |
|---|---|---|
| `src/Makefile` | 新增 `compile` + `install` 目标 | `luci.mk` 走 `make clean compile`、`Build/Install` 走 `make install`；两个都补上，两条路线都不挑 |
| `src/Makefile` | `selftest` 的特征库路径改成 `FEATURE_CFG` 变量 | 原版写死 `../files/etc/fwxd/feature.cfg`，那是 ponwrt 的叠加层路径 |
| 全部文件 | 从 `files/` 叠加层移进包内 | 独立仓库没有叠加层 |
| `po/` | 不放，改放预编译 lmo | i18n 域名不一致（见上） |
| `Makefile` | `postinst` 加 `chmod 0755` | 丢执行位（见上） |

功能代码（`src/*.c`）**一行没改**。

---

## 依赖

```
+luci-compat  +luci-lib-jsonc  +luci-lib-nixio  +libuci-lua  +libpthread  +conntrack
```

- `luci-compat`：页面用的是 Lua CBI（`luci.model.cbi`），新 LuCI 需要兼容层
- `conntrack`：`acct.c` 用 `conntrack -E DESTROY` 兜底统计尾包
- `-lm`：`src/Makefile` 里静态链接数学库（`probe.c` 用到）

---

## 统计从哪里来

采样器有两条取数路径，运行时自动选：

1. **硬件每流统计**（`/proc/net/nf_conntrack` 里带 `OFFLOAD` 标记的条目 + 内核 `FLOW_CLS_STATS`）—— 需要固件开了 `CONFIG_NET_AIROHA_FLOW_STATS` 且驱动在直编模式下能读回统计槽。**没有这个能力时自动降级。**
2. **conntrack 差分记账** —— 两次快照 `/proc/net/nf_conntrack` 求差，配合 `conntrack -E DESTROY` 事件补最后的尾包。任何固件都能用，代价是秒级延迟和少量尾包误差。

所以本包**单独装也能用**，只是精度和实时性差一截。

---

## 特征库不在本包里

`src/feature.c` 读的是 OAF 的明文特征库，默认路径写死在 `oaf_lite.c:193`：

```c
feature = "/etc/fwxd/feature.cfg";
if (stat(feature, &st) != 0) feature = "/etc/fwxd/feature.bin";
```

**这个文件不由本包提供**（上游也是从别处放进 `files/` 的）。`/etc/config/oaf-lite` 里可以改：

```
option feature '/etc/fwxd/feature.cfg'
```

没有特征库也能跑：`probe.c` 会退化到端口猜测（443→TLS、80→HTTP、53→DNS），应用名识别率明显下降，但字节/包数统计不受影响。

> **2026-11-29 修正**：原版 `oaf_lite.c` 在 `feature_load()` 失败时直接 `return 1`，`/etc/init.d/oaf-lite` 也无条件 `return 1` —— 也就是「没有特征库 = 守护进程根本不起」。这与上面那句「没有特征库也能跑」矛盾。现在两处都改成只告警、带空规则集启动，所有流落到 `OTHER`。原因很实际：ponwrt 源码树并不带 `/etc/fwxd/feature.cfg`，自包含安装必然踩到。

> **不要**把 OAF 的 `feature.cfg` 提交进本仓库：文件头写明是私有特征库，仅限购买者个人使用、禁止公开或随固件分发。

要重新生成 `src/Makefile` 的 selftest 数据，得先有 `feature.cfg`，否则 `make selftest` 会报找不到文件。

---

## 许可

代码 `GPL-2.0-or-later`（沿用上游）。

需要注意再分发许可的两块**非代码资源**（都不在本包里，或需自行确认）：

- `htdocs/luci-static/resources/oaf/app_icons/`（3.4MB）—— 第三方应用图标，大概率来自各家 App 官方素材
- `/etc/fwxd/feature.cfg`、`feature.bin` —— OAF 项目的特征库，上游未声明许可

所以这个仓库**建议先建私有用**，等确认图标来源后再决定是否公开。

---

## 已验证（2026-11-29）

- 推送到 https://github.com/xxosdev/luci-app-oaf-lite（main 分支，603 文件）
- 匿名访问 OK（`raw.githubusercontent.com` 返回 200）→ 构建仓库可以不带令牌直接 clone
- 索引行尾：文本 LF、`.png`/`.lmo` 标 binary；四个可执行文件 100755
- ⚠️ 未经交叉编译验证：本机没有 gcc/OpenWrt 工具链，`src/*.c` 只做过静态核对（未改动上游代码）
