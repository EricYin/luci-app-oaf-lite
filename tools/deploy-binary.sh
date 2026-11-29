#!/bin/sh
# 只替换设备上的 /usr/bin/oaf-lite，不刷固件。
#
# 为什么要这个脚本：整机固件编译两个多小时，而 oaf-lite 是纯用户态程序，
# CI 里交叉编译只要几十秒。改采样/归因逻辑时用这个闭环，改内核或 LuCI
# 静态资源时再走整机编译。
#
# 用法：
#   tools/deploy-binary.sh                  # 从 CI 的 binary-latest 下载再推
#   tools/deploy-binary.sh ./oaf-lite       # 用本地已编好的二进制
#   OAF_HOST=192.168.1.1 OAF_PASS=xxx tools/deploy-binary.sh
#
# 安全网：覆盖前先把旧二进制备份成 /usr/bin/oaf-lite.bak，回滚只需把它
# 拷回来重启。脚本最后会跑一次 --selftest 并打印归因表的恢复情况。

set -e

HOST="${OAF_HOST:-192.168.13.1}"
USER="${OAF_USER:-root}"
PASS="${OAF_PASS:-}"
REPO="${OAF_REPO:-xxosdev/luci-app-oaf-lite}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

BIN="$1"
if [ -z "$BIN" ]; then
	BIN="$TMP/oaf-lite"
	echo "→ 从 CI 取 binary-latest（$REPO）"
	URL="https://github.com/$REPO/releases/download/binary-latest/oaf-lite"
	if command -v curl >/dev/null 2>&1; then
		curl -fL --noproxy '*' --retry 3 -o "$BIN" "$URL"
	else
		wget -O "$BIN" "$URL"
	fi
fi

[ -f "$BIN" ] || { echo "!! 找不到二进制: $BIN" >&2; exit 1; }

# 本地先确认它真的是 aarch64：拿错架构推上去，设备会起不来采样器。
if command -v file >/dev/null 2>&1; then
	file "$BIN"
	case "$(file -b "$BIN")" in
	*ARM\ aarch64*|*aarch64*) ;;
	*) echo "!! 这不是 aarch64 二进制，停止" >&2; exit 1;;
	esac
fi
ls -l "$BIN"

if [ -z "$PASS" ]; then
	printf 'root@%s 的密码: ' "$HOST"
	stty -echo 2>/dev/null || true
	read -r PASS
	stty echo 2>/dev/null || true
	echo
fi

ASKPASS="$TMP/askpass"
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

echo "→ 推到 $HOST:/tmp/oaf-lite.new"
run_scp "$BIN" "$USER@$HOST:/tmp/oaf-lite.new"

echo "→ 停服务、备份旧二进制、换新、起服务"
run_ssh '
set -e
/etc/init.d/oaf-lite stop 2>/dev/null || true
if [ -f /usr/bin/oaf-lite ] && [ ! -f /usr/bin/oaf-lite.bak ]; then
	cp /usr/bin/oaf-lite /usr/bin/oaf-lite.bak
fi
chmod 755 /tmp/oaf-lite.new
mv /tmp/oaf-lite.new /usr/bin/oaf-lite
/etc/init.d/oaf-lite start
sleep 4
echo "--- 进程 ---"
ps w | grep -v grep | grep oaf-lite || { echo "!! 没起来"; exit 1; }
echo "--- 归因表恢复情况 ---"
logread -e oaf 2>/dev/null | tail -8
echo "--- 数据目录 ---"
ls -l /tmp/oaf-lite/ipmap.tsv 2>/dev/null || echo "（还没有 ipmap.tsv，等一次全量快照）"
'

echo "→ 跑一次自测（需要设备上有特征库）"
run_ssh 'oaf-lite -f /etc/fwxd/feature.cfg --selftest 2>&1 | tail -25' || true

echo
echo "完成。回滚：ssh $USER@$HOST 'cp /usr/bin/oaf-lite.bak /usr/bin/oaf-lite && /etc/init.d/oaf-lite restart'"
