/* PPE per-flow byte counters, read from /sys/kernel/debug/ppe/entries.
 *
 * ── 为什么需要这一路 ─────────────────────────────────────────────────────
 * conntrack 的 bytes= 在流被 PPE 接管之后就冻住了。2026-11-30 实测：
 * 有线机 192.168.13.220 从 aliyun 镜像站下载 ISO，16 秒里
 * /proc/net/nf_conntrack 对应流只从 3.80 MB 涨到 3.92 MB（+120 KB），
 * 同期 PPE 表项 bytes= 合计在 6.6～20.7 MB 之间跳动（表项回收换槽，
 * 合计不可加）。用户在页面上看到的就是「测速了但流量不动」。
 *
 * WiFi 客户端走 WED（etype=00c1），表项 bytes 恒 0，那一路由 wifi.c 的
 * per-station 计数负责；这一路补的是 WED **之前**的 CPU 直通流
 * （etype=8002/8008），也就是有线终端。
 *
 * ── 表项格式（AN7581, 6.18 + 991/992 补丁）──────────────────────────────
 *   00030 UNB IPv4 5T orig=157.148.63.107:14000->192.168.10.117:10853
 *                  new=71.173.75.66:20496->49.244.198.152:268
 *                  eth=54:0a:77:8e:23:c0->00:e0:b4:59:21:86
 *                  etype=8008 data=187f1800 vlan=0,0 ib1=... ib2=...
 *                  packets=0 bytes=0
 * 每行是一个方向的流：orig 的 dst 是 LAN 侧 → 下行，orig 的 src 是 LAN 侧
 * → 上行。判定「哪一侧是客户端」不靠网段猜（本机同时有 192.168.13.x 和
 * 192.168.10.x 两个 LAN 段），而是问 acct.c 注入的 ppe_is_client_ip()：
 * 它在客户端表里查得到才算，省掉一堆前缀匹配的坑。
 *
 * ── 计数口径 ─────────────────────────────────────────────────────────────
 * 表项会被回收再分配给别的流，bytes 归零重来。所以不能累加「表项合计」，
 * 只能按表项下标做增量：
 *   - 下标槽里记的指纹相同且 bytes 没变小时 → 增量 = bytes - last
 *   - 指纹变了（换流了）或 bytes 变小了（回收了）→ 增量 = bytes 整份
 * 首次扫描只记录基线不计数（否则刚启动就把现存表项的累计值全吐给客户端）。
 *
 * 和 wifi.c 一样，acct.c 只把「硬件增量 − conntrack 已记量」的差额补进去，
 * 并用 WAN 口本拍增量做预算上限，所以这一路只影响总量、不改应用归因。
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/stat.h>

#include "common.h"

#define PPE_PATH   "/sys/kernel/debug/ppe/entries"
#define PPE_SLOTS  1024          /* 表项下标是 16 位内的小整数，取低位散列 */
#define PPE_LINE   512

int (*ppe_is_client_ip)(const char *ip);

/* 表项下标 -> (流指纹, 上次 bytes)。指纹用 orig+new 两串，NAT 重绑也算新流。 */
static struct {
	uint32_t sig;
	uint64_t last;
} ent[PPE_SLOTS];

/* 本拍按客户端 IP 汇总的增量 */
static struct {
	char     ip[46];
	uint64_t up, down;
} tick[OL_MAX_CLIENTS];
static int n_tick;

static int  primed;          /* 首次扫描只建基线 */
static int  entries_seen;    /* 上一次扫描读到的表项数（自检用） */
static int  ready;           /* entries 文件存在过 */

static uint32_t fnv(const char *s)
{
	uint32_t h = 2166136261u;
	while (*s) { h ^= (unsigned char)*s++; h *= 16777619u; }
	return h;
}

/* 从 "a.b.c.d:port" / "[v6]:port" 里拆出 IP；返回 0 表示格式不认识 */
static int split_hp(const char *s, size_t len, char *ip, size_t cap)
{
	const char *colon = NULL;
	size_t i;

	if (!s || len < 3 || len >= 96) return 0;
	for (i = len; i > 0; i--) {
		if (s[i - 1] == ':') { colon = s + i - 1; break; }
	}
	if (!colon || colon == s) return 0;
	len = (size_t)(colon - s);
	if (s[0] == '[') { s++; len -= 2; }     /* [v6] 去掉方括号 */
	if (len == 0 || len >= cap) return 0;
	memcpy(ip, s, len);
	ip[len] = '\0';
	return 1;
}

/* "iph:port->iph:port" -> 两个 IP */
static int split_tuple(const char *t, char *sip, size_t cap1,
                       char *dip, size_t cap2)
{
	const char *arrow = strstr(t, "->");
	if (!arrow) return 0;
	if (!split_hp(t, (size_t)(arrow - t), sip, cap1)) return 0;
	if (!split_hp(arrow + 2, strlen(arrow + 2), dip, cap2)) return 0;
	return 1;
}

static void bump(const char *ip, int up, uint64_t delta)
{
	int i;

	for (i = 0; i < n_tick; i++) {
		if (strcmp(tick[i].ip, ip) == 0) {
			if (up) tick[i].up += delta; else tick[i].down += delta;
			return;
		}
	}
	if (n_tick >= OL_MAX_CLIENTS) return;
	snprintf(tick[n_tick].ip, sizeof(tick[n_tick].ip), "%s", ip);
	tick[n_tick].up = up ? delta : 0;
	tick[n_tick].down = up ? 0 : delta;
	n_tick++;
}

int ppe_poll(void)
{
	FILE *f;
	char line[PPE_LINE];
	int count = 0;

	n_tick = 0;
	f = fopen(PPE_PATH, "r");
	if (!f) {
		/* 没开 debugfs 或内核没打统计补丁：静默降级，别刷日志 */
		ready = 0;
		return 0;
	}
	ready = 1;

	while (fgets(line, sizeof(line), f)) {
		char orig[96], newt[96], sip[46], dip[46], nip[46], ndip[46];
		char *p, *sp;
		unsigned long idx;
		uint64_t bytes = 0;
		uint32_t sig;
		int slot, delta_fresh;
		const char *client = NULL;
		int up = 0;

		/* 1) 表项下标（十六进制，行首） */
		idx = strtoul(line, &sp, 16);
		if (sp == line) continue;
		count++;

		/* 2) orig= / new= / bytes= */
		p = strstr(line, "orig=");
		if (!p) continue;
		sp = strchr(p + 5, ' ');
		if (!sp || (size_t)(sp - (p + 5)) >= sizeof(orig)) continue;
		memcpy(orig, p + 5, (size_t)(sp - (p + 5)));
		orig[sp - (p + 5)] = '\0';

		p = strstr(line, "new=");
		if (!p) continue;
		sp = strchr(p + 4, ' ');
		if (!sp || (size_t)(sp - (p + 4)) >= sizeof(newt)) continue;
		memcpy(newt, p + 4, (size_t)(sp - (p + 4)));
		newt[sp - (p + 4)] = '\0';

		p = strstr(line, "bytes=");
		if (!p) continue;
		bytes = strtoull(p + 6, NULL, 10);

		/* 3) 哪一侧是客户端 */
		if (!split_tuple(orig, sip, sizeof(sip), dip, sizeof(dip))) continue;
		if (ppe_is_client_ip && ppe_is_client_ip(dip)) {
			client = dip; up = 0;          /* 下行：客户端是目的 */
		} else if (ppe_is_client_ip && ppe_is_client_ip(sip)) {
			client = sip; up = 1;          /* 上行：客户端是源 */
		} else if (split_tuple(newt, nip, sizeof(nip), ndip, sizeof(ndip)) &&
		           ppe_is_client_ip && ppe_is_client_ip(nip)) {
			client = nip; up = 1;          /* NAT 后 orig 丢了 LAN 侧，兜底看 new */
		} else if (split_tuple(newt, nip, sizeof(nip), ndip, sizeof(ndip)) &&
		           ppe_is_client_ip && ppe_is_client_ip(ndip)) {
			client = ndip; up = 0;
		}
		if (!client) continue;

		/* 4) 按表项下标做增量 */
		sig = fnv(orig) ^ (fnv(newt) << 1);
		slot = (int)(idx & (PPE_SLOTS - 1));
		if (ent[slot].sig == sig && bytes >= ent[slot].last) {
			delta_fresh = 0;
			if (bytes > ent[slot].last) {
				if (primed) bump(client, up, bytes - ent[slot].last);
			}
		} else {
			/* 换流或回收：整份都算新量 */
			delta_fresh = 1;
			if (primed) bump(client, up, bytes);
		}
		(void)delta_fresh;
		ent[slot].sig = sig;
		ent[slot].last = bytes;
	}
	fclose(f);
	entries_seen = count;
	primed = 1;
	return count > 0;
}

int ppe_take(const char *ip, uint64_t *up, uint64_t *down)
{
	int i;

	*up = *down = 0;
	if (!ip || !*ip) return 0;
	for (i = 0; i < n_tick; i++) {
		if (strcmp(tick[i].ip, ip) != 0) continue;
		*up = tick[i].up;
		*down = tick[i].down;
		/* 取一次就清零：一个客户端一拍只会被取一次，但保险起见不留给别人 */
		tick[i].up = tick[i].down = 0;
		return (*up || *down);
	}
	return 0;
}

int ppe_ready(void)      { return ready; }
int ppe_entry_count(void) { return entries_seen; }
