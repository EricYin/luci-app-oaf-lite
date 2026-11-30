# luci-app-oaf-lite

终端流量统计（User List）。自包含的 OpenWrt 插件包：一个 C 采样器 + LuCI 页面 + 配置 + 服务。

---

## 目录结构

```
luci-app-oaf-lite/
├── Makefile                        # 包定义（package.mk 显式装配）
├── src/                            # C 采样器 → /usr/bin/oaf-lite
│   ├── Makefile                    # all / compile / install / selftest / clean
│   ├── oaf_lite.c                  # 主程序
│   ├── acct.c                      # 流量记账（conntrack + 硬件计数器取大）
│   ├── ppe.c                       # AN7581 PPE 每流硬件计数（/sys/kernel/debug/ppe）
│   ├── wifi.c                      # 无线 per-station 硬件计数（iw station dump）
│   ├── probe.c                     # 首包采样（TLS/HTTP/QUIC/DNS）
│   ├── feature.c                   # OAF 特征库解析
│   ├── util.c
│   └── common.h
├── luasrc/                         # → /usr/lib/lua/luci/
│   ├── controller/oaf_status_users.lua
│   ├── model/cbi/oaf_status/{user_list,user_detail,settings}.lua
│   └── view/oaf_status/{user_list,user_detail,settings}.htm
├── htdocs/                         # → /www/
│   ├── cgi-bin/oaf_live            # 实时查询 CGI（必须 0755）
│   └── luci-static/resources/
│       ├── oaf_status/             # 页面 JS/CSS + echarts + jquery
│       └── oaf/app_icons/          # 应用图标（3.4MB）
├── root/                           # → 原样铺到 /
│   ├── etc/config/oaf-lite
│   ├── etc/init.d/oaf-lite
│   ├── etc/uci-defaults/99-oaf-lite
│   ├── etc/oaf-lite/nicknames.json
│   ├── etc/fwxd/feature.local.cfg  # 项目自带的补充库（独立库按授权不入库）
│   ├── usr/lib/lua/luci/{oaf_lite.lua,oaf_app_names.lua}
│   ├── usr/lib/lua/luci/i18n/oaf_status.zh-cn.lmo
│   └── usr/share/oaf_status/{vendors.json,i18n-base64/}
├── tools/
│   ├── build-apk.sh                # 从 SDK 单独编出 .apk（见下）
│   ├── deploy-binary.sh            # 只换设备上的 /usr/bin/oaf-lite
│   └── install-feature-lib.sh      # 给已刷好的设备补特征库
├── scripts/sync-from-ponwrt.sh     # 从 ponwrt 上游同步同名文件
└── .github/workflows/
    ├── build-binary.yml            # CI 出裸二进制（秒级）
    └── build-apk.yml               # CI 出完整 .apk（分钟级）
```

装配用 `package.mk` 显式写死，不依赖 `feeds/luci/luci.mk` 的自动铺层：`Build/Prepare` 把 `src/` 摊到 `$(PKG_BUILD_DIR)`，`Build/Compile` 调 `src/Makefile` 的 `all`，`Package/install` 逐条 `$(CP)` 落 `htdocs/`→`/www`、`luasrc/`→`/usr/lib/lua/luci`、`root/`→`/`。

> 为什么不用 luci.mk：它对 `src/` 的约定是 `make clean compile`（不是 `make all`），还要求 `feeds/luci` 已装、`LUCI_*` 变量齐全。约定对不上的报错会发生在编译 40 分钟之后。`package.mk` 的写法是从 ponwrt（`61555012/Actions-OpenWrt-ponwrt`）里实际编过、刷过机的同名包照搬的。

---

## 引入到构建仓库

在 `diy-part1.sh` 末尾加一块（`PKG_DIR` 是该脚本里已定义的 `package/custom`，`clone()` 是它自带的函数）：

```sh
# ╔══════════════════════════════════════════════════════════════════════╗
# ║ [BLOCK-02a] luci-app-oaf-lite（终端流量统计）                         ║
# ║ 关闭：BLOCK_02_OAF_LITE_ENABLE=false，或本块整体行首加 #               ║
# ╚══════════════════════════════════════════════════════════════════════╝
BLOCK_02_OAF_LITE_ENABLE=true
if [ "$BLOCK_02_OAF_LITE_ENABLE" = "true" ]; then
  clone https://github.com/xxosdev/luci-app-oaf-lite "$PKG_DIR/luci-app-oaf-lite" main
  # clone() 失败只打 warning 不中断，这里升级成硬失败，避免白跑两小时编译
  if [ ! -f "$PKG_DIR/luci-app-oaf-lite/Makefile" ]; then
    echo "::error::luci-app-oaf-lite 拉取失败或缺 Makefile"; exit 1
  fi
fi
```

再在 `diy-part2.sh`（`make defconfig` 之前）里选中：

```sh
sed -i '/^# CONFIG_PACKAGE_luci-app-oaf-lite is not set$/d' .config
grep -q '^CONFIG_PACKAGE_luci-app-oaf-lite=y' .config \
  || echo 'CONFIG_PACKAGE_luci-app-oaf-lite=y' >> .config
```

> `=y` 而不是 `=m`：固件要自带这个包，不能让人刷完机再手动装。

---

## 只编安装包（不用整机编译）

本包是**纯用户态**（静态链接的 C 采样器 + Lua 页面 + 配置），所以能脱离固件单独出包。
改页面、改采样逻辑、改配置时走这条路，几十秒到几分钟出包，不用动固件仓库。

基座是 ImmortalWrt SNAPSHOT（`airoha/an7581`），官方发布对应 SDK：

```
https://downloads.immortalwrt.org/snapshots/targets/airoha/an7581/
  immortalwrt-sdk-airoha-an7581_gcc-14.4.0_musl.Linux-x86_64.tar.zst
```

两条路，产出完全一样：

| 方式 | 命令 | 耗时 |
|---|---|---|
| CI（推荐） | push 到 `main` 自动跑，产物在 Release `apk-latest` | 首次 ~10 分钟（含下 SDK），之后有缓存 |
| 本地（Linux/WSL） | `tools/build-apk.sh ~/sdk` 或 `SDK_AUTO=1 tools/build-apk.sh` | 下 SDK ~2 分钟，编译几十秒 |

产物路径：`bin/packages/aarch64_cortex-a53/base/luci-app-oaf-lite-<ver>-r<n>.apk`

设备侧安装（**apk 基座**，本机型 `apk-tools 3.0.5`，没有 opkg）：

```sh
scp luci-app-oaf-lite-*.apk root@192.168.13.1:/tmp/
ssh root@192.168.13.1 'apk add --allow-untrusted /tmp/luci-app-oaf-lite-*.apk'
ssh root@192.168.13.1 '/etc/init.d/oaf-lite restart; rm -rf /tmp/luci-modulecache/*'
```

> 为什么 `--allow-untrusted`：本地/SDK 编出来的包没有 ImmortalWrt 的签名密钥。
> 从官方仓库装的包不需要这个参数。
>
> 升级只需重跑一次 `apk add --allow-untrusted`（同包名高版本会覆盖）。
> `PKG_RELEASE` 改了才会被识别成新版本 —— 只改代码不改 `PKG_RELEASE` 的话
> `apk` 会认为「已经是这个版本」，得先 `apk del luci-app-oaf-lite`。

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

### 改特征库：列表页右上角的齿轮

`状态 → 用户列表` 右上角、视图切换按钮旁边有一枚齿轮，进去是设置页。目前只有一项功能：
直接编辑 `/etc/fwxd/feature.local.cfg` 和 `/etc/fwxd/feature.cfg`（`feature.bin` 是加密格式，不给编辑）。

- 保存前按 `feature.c` 同一套规则扫一遍，一行有效规则都没有就拒绝写入（避免把库写成空的）。
- 落盘顺序：`.bak` 留旧内容 → 写 `.tmp` → `rename` 原子替换 → `stop` / 删运行时产物 / `start`。
  用新进程写出的 `app_names.json` 确认真的读到了新文件；重启后一个应用名都没加载出来会自动回滚。
- 一次保存约 5 秒：采样器收到 SIGTERM 后要等 conntrack 子进程收尾，procd 才拉得起新实例。

> **2026-11-29 修正**：原版 `oaf_lite.c` 在 `feature_load()` 失败时直接 `return 1`，`/etc/init.d/oaf-lite` 也无条件 `return 1` —— 也就是「没有特征库 = 守护进程根本不起」。这与上面那句「没有特征库也能跑」矛盾。现在两处都改成只告警、带空规则集启动，所有流落到 `OTHER`。原因很实际：ponwrt 源码树并不带 `/etc/fwxd/feature.cfg`，自包含安装必然踩到。

> **不要**把 OAF 的 `feature.cfg` 提交进本仓库：文件头写明是私有特征库，仅限购买者个人使用、禁止公开或随固件分发。

要重新生成 `src/Makefile` 的 selftest 数据，得先有 `feature.cfg`，否则 `make selftest` 会报找不到文件。

---

## 许可

代码 `GPL-2.0-or-later`（沿用上游）。

---

## 已验证

- 推送到 https://github.com/xxosdev/luci-app-oaf-lite（main 分支）
- 匿名访问 OK（`raw.githubusercontent.com` 返回 200）→ 构建仓库可以不带令牌直接 clone
- 索引行尾：文本 LF、`.png`/`.lmo` 标 binary；四个可执行文件 100755
- **交叉编译已验证**：`aarch64-linux-musl-cc -O2 -Wall -Wextra -std=gnu99 -static`
  零警告；设备上跑的就是这个二进制（`md5` 与本地构建一致）
- **上机验证（2026-11-30，设备 192.168.13.1，ImmortalWrt SNAPSHOT）**：
  `--selftest` 0 失败；记账对 WAN 口 99.1%（845 Mbps 四并发 60 秒），
  扣掉以太网帧头后层内误差 0.05~0.3%；空闲内存 `VmHWM == VmRSS ≈ 3.4 MB`
- **未验证**：`build-apk.yml` 这条 SDK 出包路径（2026-11-30 新增，
  首次 CI 运行后才能确认；基座 SDK 的 feeds 若变动可能要调）

---

<sub>本项目由 <a href="https://github.com/61555012/Actions-OpenWrt-ponwrt">61555012/Actions-OpenWrt-ponwrt</a> 的 luci-app-oaf-lite 与 files/ 叠加层合并而来，已改为标准插件包结构，可直接被任意 OpenWrt / ImmortalWrt 构建仓库 clone 使用。</sub>
