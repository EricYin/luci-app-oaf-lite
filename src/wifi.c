/* Per-station byte counters, read from the WiFi driver.
 *
 * ── 为什么需要这一路 ─────────────────────────────────────────────────────
 * 本项目其余的字节来源全都是 conntrack 派生的：/proc/net/nf_conntrack 两帧
 * 快照 + `conntrack -E` 的 DESTROY 事件。流一旦被卸载到 PPE/WED 硬件路径，
 * conntrack 的字节计数就**冻住**（实测：111.8 MB 下载，18 秒内
 * packets=26 bytes=46965 一动不动），于是每个 WiFi 客户端看起来都几乎没流量。
 *
 * WiFi 芯片自己维护 802.11 per-station 计数，**不关心包是谁转发的**，卸载也
 * 照数。AN7581 上实测验证（WED TX offload 生效中）：59 秒内单个站点
 * tx bytes +1089.02 MB，同期 WAN 口 rx +1096.33 MB，比值 99.33%；
 * 上行方向 40.49 MB 对 41.44 MB（97.7%）。差值来自以太网/IP 头开销口径差异，
 * 说明驱动计数**确实包含卸载流量**。
 *
 * ── 怎么用 ───────────────────────────────────────────────────────────────
 *   wifi_poll()   每拍扫一遍所有无线接口，更新累计值并累出本拍增量
 *   wifi_take()   取走某个 MAC 的本拍增量（取一次就清零，避免重复记账）
 *
 * acct.c 只把「硬件增量 − conntrack 已经记过的量」这个**差额**补进去，并且
 * 用 WAN 接口的本拍增量做总预算上限。这样：
 *   - 应用归类仍然全部来自 conntrack（不破坏已有归因）
 *   - 每客户端总量变成硬件真值
 *   - WiFi 客户端访问局域网 NAS 不会被算成"上网流量"（WAN 预算≈0 → 不补）
 *
 * ── 方向约定 ─────────────────────────────────────────────────────────────
 *   iw station dump 的 rx bytes = 从该站点**收到**的字节 = 客户端上行
 *   iw station dump 的 tx bytes = 向该站点**发出**的字节 = 客户端下行
 *   与 client_t.up / client_t.down 的语义一致。
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <dirent.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

#include "common.h"

#define WIFI_MAX_IF   8
#define WIFI_MAX_STA  96
#define WIFI_MISS_MAX 3     /* 连续这么多拍没出现才丢弃，防止一次读失败就清表 */

typedef struct {
    int      used;
    char     mac[18];       /* 大写，和 client_get() 的键一致 */
    uint64_t rx, tx;        /* 驱动累计值 */
    uint64_t d_up, d_down;  /* 本拍增量，wifi_take() 取走即清零 */
    int      miss;
} wifi_sta_t;

static wifi_sta_t sta[WIFI_MAX_STA];
static int   sta_n;
static char  ifs[WIFI_MAX_IF][32];
static int   n_ifs;
static int   ready = -1;    /* -1 未探测，0 不可用，1 可用 */

/* ── 接口发现 ────────────────────────────────────────────────────────────
 * 不用 `iw dev` 去解析接口名：/sys/class/net/<if>/phy80211 这个 symlink 只有
 * 无线接口才有，一次 readdir + stat 就够，且不依赖 iw 的输出格式。 */
static int scan_ifaces(void)
{
    DIR *d = opendir("/sys/class/net");
    struct dirent *e;
    char path[128];
    int n = 0;

    if (!d) return 0;
    while ((e = readdir(d)) != NULL && n < WIFI_MAX_IF) {
        if (e->d_name[0] == '.') continue;
        snprintf(path, sizeof(path), "/sys/class/net/%s/phy80211", e->d_name);
        if (access(path, F_OK) != 0) continue;
        snprintf(ifs[n], sizeof(ifs[n]), "%s", e->d_name);
        n++;
    }
    closedir(d);
    return n;
}

/* ── 解析 ──────────────────────────────────────────────────────────────── */
static uint64_t after_kv(const char *line, const char *key)
{
    const char *p = strstr(line, key);
    if (!p) return 0;
    p += strlen(key);
    while (*p && !isdigit((unsigned char)*p)) p++;
    return strtoull(p, NULL, 10);
}

static void mac_upper(const char *in, char *out, size_t cap)
{
    size_t i = 0;
    while (in[i] && !isspace((unsigned char)in[i]) && i + 1 < cap) {
        out[i] = (char)toupper((unsigned char)in[i]);
        i++;
    }
    out[i] = '\0';
}

static wifi_sta_t *sta_find(const char *mac, int create)
{
    int i;
    for (i = 0; i < sta_n; i++)
        if (strcmp(sta[i].mac, mac) == 0) return &sta[i];
    if (!create || sta_n >= WIFI_MAX_STA) return NULL;
    memset(&sta[sta_n], 0, sizeof(sta[sta_n]));
    snprintf(sta[sta_n].mac, sizeof(sta[sta_n].mac), "%s", mac);
    sta[sta_n].used = 1;
    return &sta[sta_n++];
}

/* 提交一次读数：累计值涨了就累进增量；变小说明站点重新关联、计数归零，
 * 这时不能把「旧值」当增量记进去（会凭空爆出一个大数），直接从新基线开始。 */
static void sta_commit(const char *mac, uint64_t rx, uint64_t tx)
{
    wifi_sta_t *s = sta_find(mac, 1);
    if (!s) return;
    s->miss = 0;
    if (s->rx == 0 && s->tx == 0) {         /* 首次见到：只建立基线 */
        s->rx = rx; s->tx = tx;
        return;
    }
    if (rx >= s->rx) { s->d_up   += rx - s->rx; s->rx = rx; }
    else             { s->rx = rx; }
    if (tx >= s->tx) { s->d_down += tx - s->tx; s->tx = tx; }
    else             { s->tx = tx; }
}

static void read_iface(const char *ifname)
{
    char cmd[96], line[256], mac[18] = "";
    uint64_t rx = 0, tx = 0;
    FILE *p;

    snprintf(cmd, sizeof(cmd), "iw dev %s station dump 2>/dev/null", ifname);
    p = popen(cmd, "r");
    if (!p) return;
    while (fgets(line, sizeof(line), p)) {
        if (strncmp(line, "Station ", 8) == 0) {
            if (mac[0]) sta_commit(mac, rx, tx);
            mac_upper(line + 8, mac, sizeof(mac));
            rx = tx = 0;
        } else if (strstr(line, "rx bytes:")) {
            rx = after_kv(line, "rx bytes:");
        } else if (strstr(line, "tx bytes:")) {
            tx = after_kv(line, "tx bytes:");
        }
    }
    if (mac[0]) sta_commit(mac, rx, tx);
    pclose(p);
}

/* ── 对外接口 ──────────────────────────────────────────────────────────── */

/* 扫一拍。返回当前站点数；<0 表示本机拿不到 per-station 计数（无无线接口、
 * 或 iw 不存在），调用方应静默跳过。 */
int wifi_poll(void)
{
    int i;

    if (ready == 0) return -1;
    if (ready < 0) {
        n_ifs = scan_ifaces();
        if (n_ifs <= 0) {
            ready = 0;
            ol_log("wifi: no wireless interface, per-station bytes disabled");
            return -1;
        }
        ready = 1;
        ol_log("wifi: tracking per-station bytes on %d interface(s): %s%s%s",
               n_ifs, ifs[0], n_ifs > 1 ? " " : "",
               n_ifs > 1 ? ifs[1] : "");
    }

    for (i = 0; i < sta_n; i++) sta[i].miss++;
    for (i = 0; i < n_ifs; i++) read_iface(ifs[i]);

    /* 连续几拍都没出现的站点回收掉（手机断开）。回收时残留的增量一并丢掉：
     * 站点已经不在，那些字节没有归属对象了。 */
    for (i = sta_n - 1; i >= 0; i--) {
        if (sta[i].miss < WIFI_MISS_MAX) continue;
        sta[i] = sta[sta_n - 1];
        sta_n--;
    }
    return sta_n;
}

/* 取走某 MAC 本拍增量。返回 1 表示这个 MAC 是 WiFi 站点（增量为 0 也算），
 * 返回 0 表示不是（有线客户端 / 未知 MAC）。 */
int wifi_take(const char *mac, uint64_t *up, uint64_t *down)
{
    char key[18];
    wifi_sta_t *s;

    if (!mac || !*mac || ready != 1) return 0;
    mac_upper(mac, key, sizeof(key));
    s = sta_find(key, 0);
    if (!s) return 0;
    if (up)   *up   = s->d_up;
    if (down) *down = s->d_down;
    s->d_up = s->d_down = 0;
    return 1;
}

int wifi_ready(void) { return ready == 1; }
int wifi_station_count(void) { return sta_n; }

/* 这个 MAC 现在有没有关联在这个 AP 上。
 *
 * 和 wifi_take() 的区别：take 问的是「这一拍有没有字节增量」，这里问的是
 * 「人还在不在」。两者不能混用 —— 一台连着的手机可能一整分钟没有增量，
 * 而一台已经关机的手机，它的 conntrack 条目还能挂 7440 秒（两个多小时），
 * 拿 flows > 0 当在线会把这两小时一起算进上网时长。
 *
 * miss 由 wifi_poll() 每拍 ++，读到时 miss == 0 就是这一拍扫到它了。
 * 返回 0 既表示「没关联」也表示「压根不是无线站点」，调用方先用
 * client_t.is_wifi 区分，别拿它判断有线终端。 */
int wifi_sta_online(const char *mac)
{
    char key[18];
    wifi_sta_t *s;

    if (!mac || !*mac || ready != 1) return 0;
    mac_upper(mac, key, sizeof(key));
    s = sta_find(key, 0);
    return (s && s->miss == 0) ? 1 : 0;
}
