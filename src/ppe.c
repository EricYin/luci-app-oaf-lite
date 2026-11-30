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
 * 只能按**流指纹**（orig+new 两串的 FNV）做增量：
 *   - 指纹查得到、且 bytes 没变小 → 增量 = bytes - last
 *   - 指纹查不到、或 bytes 变小了（同一五元组重开）→ 整份算新量
 *
 * 这里踩过的坑：最早按下标（idx & 1023）记状态，注释写「表项下标是 16 位
 * 内的小整数」——错的。AN7581 这张表有 4096 个下标（实测最大 0xfec），
 * 低位掩码让两条互不相干的流抢同一个槽，每拍都当成换流、整份重记。
 * 实测 60 秒窗口里一台机器的下行累出 47 GB（WAN 只有 3.9 GB）。
 * 改按指纹之后，撞槽不存在，表项被重新散列换了下标也能接着算。
 *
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
#define PPE_LINE   1024          /* IPv6 表项一行能到 300+ 字节，留足余量 */
#define PPE_FLOWS  4096          /* 8 万条流同时在线也够用；一条 16 字节 */

int (*ppe_is_client_ip)(const char *ip);

/* 流指纹 -> (上次 bytes)。按指纹记，不按下标。
 *
 * 之前按下标（idx & 1023）是错的：AN7581 这张表实际有 4096 个下标
 * （实测最大 0xfec），低位掩码会让两条互不相干的流抢同一个槽，每次
 * 轮询都「换人」，于是每拍都把整份 bytes 当新量记一遍。60 秒窗口里
 * 一台机器的下行能累出 47 GB（WAN 只有 3.9 GB），客户端合计冲到
 * WAN 的 12 倍。改按指纹之后：撞槽不存在，表项被重新散列换了下标
 * 也能接着算增量，换流（bytes 变小或指纹不同）才整份计。
 */
static struct {
	uint32_t sig;
	uint32_t age;            /* 0 = 空槽；越大越新，溢出时淘汰最旧的 */
	uint64_t last;
} fl[PPE_FLOWS];
static uint32_t fl_tick;

/* 本拍按客户端 IP 汇总的增量（累加器，等 acct 来 drain） */
static struct {
	char     ip[46];
	uint64_t up, down;
} acc[OL_MAX_CLIENTS];
static int n_acc;

static int  primed;          /* 首次扫描只建基线 */
static int  entries_seen;    /* 上一次扫描读到的表项数（自检用） */
static int  ready;           /* entries 文件存在过 */
static uint64_t bumped_total;   /* 累计记录到的字节，用来判断「有没有在跑」 */
static int      busy;           /* 粘滞标志：有字节就置位，连续几拍安静才清 */
static int      quiet_polls;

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

/* 找这个指纹的记录。*fresh = 1 表示是新流（调用方要整份计）。
 * 线性探测 16 个槽；都不合适就淘汰这一簇里最旧的（age 最小）。 */
static int fl_get(uint32_t sig, uint64_t **last, int *fresh)
{
	uint32_t h = sig & (PPE_FLOWS - 1);
	uint32_t i, victim = h, oldest = 0xffffffffu;
	int have_empty = 0;

	for (i = 0; i < 16; i++) {
		uint32_t k = (h + i) & (PPE_FLOWS - 1);
		if (fl[k].age && fl[k].sig == sig) {
			*last = &fl[k].last;
			*fresh = 0;
			return (int)k;
		}
		if (!fl[k].age && !have_empty) { victim = k; have_empty = 1; }
		if (!have_empty && fl[k].age < oldest) { oldest = fl[k].age; victim = k; }
	}
	/* 新流落位 */
	fl[victim].sig = sig;
	fl[victim].last = 0;
	fl[victim].age = ++fl_tick;
	*last = &fl[victim].last;
	*fresh = 1;
	return (int)victim;
}

static void bump(const char *ip, int up, uint64_t delta)
{
	int i;

	for (i = 0; i < n_acc; i++) {
		if (strcmp(acc[i].ip, ip) == 0) {
			if (up) acc[i].up += delta; else acc[i].down += delta;
			bumped_total += delta;
			return;
		}
	}
	if (n_acc >= OL_MAX_CLIENTS) return;
	snprintf(acc[n_acc].ip, sizeof(acc[n_acc].ip), "%s", ip);
	acc[n_acc].up = up ? delta : 0;
	acc[n_acc].down = up ? 0 : delta;
	bumped_total += delta;
	n_acc++;
}

int ppe_poll(void)
{
	FILE *f;
	char line[PPE_LINE];
	int count = 0;
	uint64_t before = bumped_total;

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
		uint64_t bytes = 0, *last = NULL;
		uint32_t sig;
		int fresh = 0;
		const char *client = NULL;
		int up = 0;

		/* 1) 表项下标（十六进制，行首）。只用来确认这行是表项，不参与寻址 */
		idx = strtoul(line, &sp, 16);
		if (sp == line) continue;
		(void)idx;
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

		/* 4) 按流指纹做增量（不按下标：这张表有 4096 个下标，掩码会撞槽） */
		sig = fnv(orig) ^ (fnv(newt) << 1);
		fl_get(sig, &last, &fresh);
		if (fresh || bytes < *last) {
			/* 新流 / 表项被回收后重来：整份都算新量 */
			if (primed) bump(client, up, bytes);
		} else if (bytes > *last) {
			if (primed) bump(client, up, bytes - *last);
		}
		*last = bytes;
	}
	fclose(f);
	entries_seen = count;

	/* 这一拍涨没涨字节，决定下一次多久再来读（见 common.h 的说明）。
	 * 门限 1 MB/拍：低于这个量的背景噪声（心跳、推送、DNS）不值得用
	 * 1 秒的节奏去读整张表 —— 一次读就是 200 ms 的 sys 时间。
	 * 连续 3 拍都安静才转回慢节奏，避免「一停下来就变慢、再起步丢一段」。 */
	if (bumped_total - before > (1u << 20)) {
		busy = 1;
		quiet_polls = 0;
	} else if (busy && ++quiet_polls >= 3) {
		busy = 0;
		quiet_polls = 0;
	}

	primed = 1;
	return count > 0;
}

/* 取走某个 IP 自上次 drain 以来累计的硬件增量（取一次就清零）。
 * 累加而不是「本拍覆盖」是精度的关键：轮询比快照快得多（见 oaf_lite.c 的
 * 分片等待），中间那几次轮的增量必须攒下来，否则只留最后一轮的，
 * 前面几轮白读。 */
int ppe_take(const char *ip, uint64_t *up, uint64_t *down)
{
	int i;

	*up = *down = 0;
	if (!ip || !*ip) return 0;
	for (i = 0; i < n_acc; i++) {
		if (strcmp(acc[i].ip, ip) != 0) continue;
		*up = acc[i].up;
		*down = acc[i].down;
		acc[i].up = acc[i].down = 0;
		return (*up || *down);
	}
	return 0;
}

int ppe_ready(void)      { return ready; }
int ppe_entry_count(void) { return entries_seen; }

/* 最近有没有在跑流量（粘滞标志，只读不改状态）。 */
int ppe_busy(void)
{
	return busy;
}
