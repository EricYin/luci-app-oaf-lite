#!/bin/sh
# ---------------------------------------------------------------------------
# sync-from-ponwrt.sh —— 从上游 ponwrt 重新同步 oaf-lite 文件
#
# 上游更新后（改了 .c、改了页面、加了图标），跑一次这个脚本，然后 git diff
# 看改了什么。不要在本地手改从上游来的文件，会被覆盖。
#
# 用法：
#   sh scripts/sync-from-ponwrt.sh /path/to/Actions-OpenWrt-ponwrt
#
# 目录映射关系和 README「目录结构」一节一致。
# ---------------------------------------------------------------------------
set -eu

UP="${1:-}"
[ -n "$UP" ] || { echo "用法: $0 <上游仓库根目录>" >&2; exit 1; }
[ -d "$UP/package/luci-app-oaf-lite/src" ] || { echo "不像 ponwrt 仓库: $UP" >&2; exit 1; }

HERE=$(cd "$(dirname "$0")/.." && pwd)
F="$UP/files"

echo "== 1/6 C 源码（只同步 .c/.h，src/Makefile 是本地改过的，不覆盖）=="
cp -a "$UP/package/luci-app-oaf-lite/src/"*.c "$UP/package/luci-app-oaf-lite/src/"*.h "$HERE/src/"

echo "== 2/6 luasrc =="
cp -a "$F/usr/lib/lua/luci/controller/." "$HERE/luasrc/controller/"
rm -rf "$HERE/luasrc/model/cbi/oaf_status" "$HERE/luasrc/view/oaf_status"
cp -a "$F/usr/lib/lua/luci/model/cbi/oaf_status" "$HERE/luasrc/model/cbi/"
cp -a "$F/usr/lib/lua/luci/view/oaf_status" "$HERE/luasrc/view/"

echo "== 3/6 htdocs =="
cp -a "$F/www/cgi-bin/oaf_live" "$HERE/htdocs/cgi-bin/"
rm -rf "$HERE/htdocs/luci-static/resources/oaf_status" "$HERE/htdocs/luci-static/resources/oaf"
cp -a "$F/www/luci-static/resources/oaf_status" "$HERE/htdocs/luci-static/resources/"
cp -a "$F/www/luci-static/resources/oaf" "$HERE/htdocs/luci-static/resources/"

echo "== 4/6 root/usr/lib/lua =="
cp -a "$F/usr/lib/lua/luci/oaf_lite.lua" "$F/usr/lib/lua/luci/oaf_app_names.lua" \
      "$HERE/root/usr/lib/lua/luci/"
cp -a "$F/usr/lib/lua/luci/i18n/oaf_status.zh-cn.lmo" "$HERE/root/usr/lib/lua/luci/i18n/"

echo "== 5/6 root/etc =="
cp -a "$F/etc/config/oaf-lite" "$HERE/root/etc/config/"
cp -a "$F/etc/init.d/oaf-lite" "$HERE/root/etc/init.d/"
cp -a "$F/etc/uci-defaults/99-oaf-lite" "$HERE/root/etc/uci-defaults/"
rm -rf "$HERE/root/etc/oaf-lite"
cp -a "$F/etc/oaf-lite" "$HERE/root/etc/"

echo "== 6/6 root/usr/share =="
rm -rf "$HERE/root/usr/share/oaf_status"
cp -a "$F/usr/share/oaf_status" "$HERE/root/usr/share/"

echo "== 修执行位（cp -a 有时会丢，git 检出也会丢）=="
chmod 0755 "$HERE/htdocs/cgi-bin/oaf_live" \
           "$HERE/root/etc/init.d/oaf-lite" \
           "$HERE/root/etc/uci-defaults/99-oaf-lite" 2>/dev/null || true

echo
echo "同步完成。下一步："
echo "  git status --short"
echo "  git diff --stat"
echo
echo "src/Makefile 未被覆盖（本地加了 compile/install/selftest 路径参数）。"
echo "如果上游给 src 加了新的 .c 文件，记得同步改一下 SRCS 变量。"
