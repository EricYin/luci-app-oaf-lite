#!/bin/sh
# 从一个 OpenWrt / ImmortalWrt SDK（或完整源码树）里单独编出本包的安装包。
#
# 为什么要它：整机固件两个多小时，而本包是纯用户态，几十秒就能出 .apk。
# 改页面、改采样逻辑、改配置时用这个闭环，不要动固件仓库。
#
# 用法：
#   tools/build-apk.sh ~/sdk                          # SDK 目录
#   tools/build-apk.sh ~/sdk/openwrt                  # 完整源码树也行
#   SDK_AUTO=1 tools/build-apk.sh                     # 自己下最新 SDK（~400 MB）
#
# 产物：打印出 .apk/.ipk 的绝对路径，并拷到当前目录。
# 设备侧安装（apk 基座）：
#   apk add --allow-untrusted ./luci-app-oaf-lite-*.apk
#   /etc/init.d/oaf-lite restart
#
# 前置：Linux（或 WSL）。SDK 自带交叉工具链，不需要额外装 aarch64 gcc。

set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
TARGET_DIR="${TARGET_DIR:-https://downloads.immortalwrt.org/snapshots/targets/airoha/an7581}"

SRC="$1"
if [ -z "$SRC" ] && [ "${SDK_AUTO:-0}" = "1" ]; then
	NAME=$(curl -fsSL --max-time 60 "$TARGET_DIR/" \
	       | grep -oE 'immortalwrt-sdk-airoha-an7581[^"<>]*\.tar\.zst' | head -1)
	[ -n "$NAME" ] || { echo "!! $TARGET_DIR 里没有 SDK" >&2; exit 1; }
	WORK="${WORK:-$HOME/oaf-sdk}"
	mkdir -p "$WORK"
	echo "→ 下载 $NAME"
	curl -fL --retry 3 --max-time 1800 -o "$WORK/sdk.tar.zst" "$TARGET_DIR/$NAME"
	echo "→ 解包到 $WORK"
	tar -I unzstd -xf "$WORK/sdk.tar.zst" -C "$WORK" 2>/dev/null \
		|| tar --use-compress-program=unzstd -xf "$WORK/sdk.tar.zst" -C "$WORK"
	SRC=$(find "$WORK" -maxdepth 1 -mindepth 1 -type d | head -1)
fi
[ -n "$SRC" ] || { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ -f "$SRC/rules.mk" ] || { echo "!! $SRC 不像 OpenWrt SDK/源码树（缺 rules.mk）" >&2; exit 1; }

echo "→ 源码树: $SRC"
DEST="$SRC/package/luci-app-oaf-lite"
rm -rf "$DEST"
mkdir -p "$DEST"
# 排除 .git 和本地构建产物：4 MB 的 .git 会被打进包，CRLF 和权限位也容易出岔子
if command -v rsync >/dev/null 2>&1; then
	rsync -a --exclude '.git' --exclude 'src/*.o' --exclude 'src/oaf-lite' \
		"$HERE/" "$DEST/"
else
	( cd "$HERE" && tar -cf - --exclude=.git --exclude='src/*.o' --exclude=src/oaf-lite . ) \
		| ( cd "$DEST" && tar -xf - )
fi

echo "→ 选中本包（不动固件其它选项）"
cd "$SRC"
sed -i '/CONFIG_PACKAGE_luci-app-oaf-lite/d' .config 2>/dev/null || true
echo 'CONFIG_PACKAGE_luci-app-oaf-lite=m' >> .config
make defconfig >/dev/null
grep -q '^CONFIG_PACKAGE_luci-app-oaf-lite=' .config \
	|| { echo "!! 包没进 .config" >&2; exit 1; }

echo "→ 编译"
make package/luci-app-oaf-lite/compile V=s -j"$(nproc 2>/dev/null || echo 4)"

F=$(find bin/packages -name 'luci-app-oaf-lite*.apk' -o -name 'luci-app-oaf-lite*.ipk' 2>/dev/null | head -1)
[ -n "$F" ] || { echo "!! 没找到包文件" >&2; find bin -name '*oaf*' | head; exit 1; }

cp "$F" "$HERE/$F.tmp" 2>/dev/null || true
OUT="$HERE/$(basename "$F")"
cp -f "$F" "$OUT"
rm -f "$HERE/$F.tmp"
echo
echo "完成: $OUT"
ls -l "$OUT"
sha256sum "$OUT"
echo
echo "设备侧安装:"
echo "  scp $(basename "$OUT") root@192.168.13.1:/tmp/"
echo "  ssh root@192.168.13.1 'apk add --allow-untrusted /tmp/$(basename "$OUT") && /etc/init.d/oaf-lite restart'"
