#!/bin/sh
# 把 OAF 特征库补装到设备的 /etc/fwxd/ 并重启采样器。
#
# 为什么需要这个脚本：官方特征库是买来的私有库（文件头写明「仅限购买者个人
# 使用，严禁公开给任何第三方或集成到固件中出售」），所以它不随本仓库分发、
# 也不进固件构建。而 /etc 在 overlayfs 上，重启不丢、**刷机才丢** —— 每次
# sysupgrade 之后跑一遍本脚本即可，不需要重新编译固件。
#
# 注意：本项目自己写的补充库 root/etc/fwxd/feature.local.cfg 是随固件装的，
# 刷完机就有。这个脚本只补「官方库」那两份文件（以及顺手把补充库对齐到当前版本）。
#
# 用法：
#   tools/install-feature-lib.sh                     # 用默认源目录和 192.168.13.1
#   tools/install-feature-lib.sh /path/to/fwxd       # 指定源目录
#   OAF_HOST=192.168.1.1 tools/install-feature-lib.sh
#   OAF_PASS=xxx tools/install-feature-lib.sh        # 免交互（否则提示输入）
#
# 源目录里需要有 feature.cfg（明文，优先）或 feature.bin（官方加密版），
# feature.local.cfg 可选。三者都在时全部安装。

set -e

SRC="${1:-${OAF_FEATURE_DIR:-../_ref/ponwrt/files/etc/fwxd}}"
HOST="${OAF_HOST:-192.168.13.1}"
USER="${OAF_USER:-root}"
PASS="${OAF_PASS:-}"

if [ ! -d "$SRC" ]; then
	echo "!! 源目录不存在: $SRC" >&2
	echo "   用法: $0 [特征库目录]" >&2
	exit 1
fi

FILES=""
for f in feature.cfg feature.bin feature.local.cfg; do
	[ -f "$SRC/$f" ] && FILES="$FILES $SRC/$f"
done

# feature.local.cfg 是本项目自己的补充库（补官方私有库覆盖不到的 CDN 域名），
# 跟 feature.cfg/bin 不是一回事：后者是买来的、不能进仓库，前者是我们写的。
# 所以源目录里没有它时，回落到包里的 root/etc/fwxd/feature.local.cfg —— 这份
# 是随固件一起装的（Makefile 的 (d) 段铺 root/ 树），正常情况下设备上已经有；
# 这里再推一遍是为了固件升级后版本对齐，不是缺文件才需要。
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
case " $FILES " in
*" feature.local.cfg "*)
	;;
*)
	if [ -f "$SELF_DIR/../root/etc/fwxd/feature.local.cfg" ]; then
		FILES="$FILES $SELF_DIR/../root/etc/fwxd/feature.local.cfg"
		echo "→ feature.local.cfg 用包内置版本: $SELF_DIR/../root/etc/fwxd/feature.local.cfg"
	fi
	;;
esac

if [ -z "$FILES" ]; then
	echo "!! $SRC 里没有 feature.cfg / feature.bin" >&2
	exit 1
fi

if [ -z "$PASS" ]; then
	printf 'root@%s 的密码: ' "$HOST"
	stty -echo 2>/dev/null || true
	read -r PASS
	stty echo 2>/dev/null || true
	echo
fi

ASKPASS=$(mktemp)
# shellcheck disable=SC2064
trap "rm -f '$ASKPASS'" EXIT INT TERM
printf '#!/bin/sh\necho %s\n' "$(printf '%s' "$PASS" | sed "s/'/'\\\\''/g")" > "$ASKPASS"
chmod +x "$ASKPASS"

run_ssh() {
	SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
	ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
	    -o LogLevel=ERROR -o PreferredAuthentications=password \
	    -o PubkeyAuthentication=no -o ConnectTimeout=10 \
	    "$USER@$HOST" "$@" < /dev/null
}

run_scp() {
	SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
	scp -O -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
	    -o LogLevel=ERROR -o PreferredAuthentications=password \
	    -o PubkeyAuthentication=no -o ConnectTimeout=10 \
	    "$@" < /dev/null
}

echo "==> 目标 $USER@$HOST:/etc/fwxd/"
run_ssh 'mkdir -p /etc/fwxd'

for f in $FILES; do
	echo "    推 $(basename "$f")"
	# shellcheck disable=SC2086
	run_scp "$f" "$USER@$HOST:/etc/fwxd/$(basename "$f")"
done

echo "==> 重启 oaf-lite"
run_ssh '/etc/init.d/oaf-lite restart >/dev/null 2>&1; sleep 10
	/etc/init.d/oaf-lite status 2>&1 | head -1
	echo -n "app_names.json: "
	if [ -s /tmp/oaf-lite/app_names.json ]; then
		wc -c < /tmp/oaf-lite/app_names.json | tr -d " " | sed "s/\$/ 字节/"
	else
		echo "缺失（特征库没被识别？看 logread -e oaf-lite）"
	fi
	echo -n "已识别的应用: "
	grep -oE "\"name\":\"[^\"]+\"" /tmp/oaf-lite/apps.json 2>/dev/null \
		| cut -d\" -f4 | sort -u | tr "\n" " "
	echo'

echo "==> 完成。页面硬刷新（Ctrl+F5）后「应用」列就有名字了。"
