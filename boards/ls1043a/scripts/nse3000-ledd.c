/*
 * Cambium NSE 3000 front-panel LED daemon (C rewrite of nse3000-ledd).
 *
 * Controls ONLY two active-low bits on PCA9555 (i2c-0, addr 0x20) via strict
 * read-modify-write. NEVER alter any other bits — OUT1 bit 0x10 is WAN1 SFP
 * TX_DISABLE (active-high) and OUT1 bit 0x40 is WAN2 SFP TX_DISABLE.
 *
 *   - OUT0 (reg 2), bit 0x40: Cloud LED  (0 = ON,    1 = OFF)
 *   - OUT1 (reg 3), bit 0x02: System LED (0 = Amber, 1 = Green)
 *
 * Behavior:
 *   - Startup: System LED Green, 3 quick Cloud LED blinks (100 ms ON/OFF).
 *   - Priority 1 (System error, health checked every 5 s):
 *       System LED steady Amber, Cloud LED 5 Hz blink (100 ms ON/OFF).
 *       Triggers:
 *         * Any /sys/class/thermal/thermal_zone* /temp >= 80000 mC (80 C)
 *         * Any bman-err / qman-err / fman-err IRQ count > 0
 *         * /sys/module/fdo missing or not a directory
 *         * fe_arm "Faulted ports:" non-empty and != "(none)" (if readable)
 *         * systemd NFailedUnits > 0 (raw D-Bus over /run/dbus/system_bus_socket)
 *   - Priority 2 (Healthy + WAN up):
 *       System LED steady Green, Cloud LED steady ON.
 *   - Priority 3 (Healthy + WAN down):
 *       System LED steady Amber, Cloud LED OFF.
 *   - SIGTERM / SIGINT: restore System LED Green, Cloud LED OFF, exit 0.
 *
 * Usage:
 *   nse3000-ledd [-w <iface>] [--status]
 *   Environment: NSE3000_WAN_IFACE overrides default "eth2".
 */

#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/i2c-dev.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define I2C_DEV           "/dev/i2c-0"
#define PCA9555_ADDR      0x20
#define PCA9555_REG_OUT0  2
#define PCA9555_REG_OUT1  3
#define CLOUD_LED_MASK    0x40u /* OUT0 active-low: 0 = ON,    1 = OFF */
#define SYS_AMBER_MASK    0x02u /* OUT1 active-low: 0 = Amber, 1 = Green */

#define DEFAULT_WAN_IFACE "eth2"
#define TEMP_LIMIT_MC     80000L

#define HEALTH_INTERVAL_S 5.0
#define NORMAL_POLL_MS    1000
#define STROBE_HALF_MS    100
#define DBUS_SOCKET_PATH  "/run/dbus/system_bus_socket"

static const char *const FE_ARM_PATHS[] = {
    "/sys/kernel/debug/fman_pcd/0/fe_arm",
    "/sys/kernel/debug/fdo/fe_arm",
};

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig)
{
    (void)sig;
    g_stop = 1;
}

static double monotonic_sec(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0.0;
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void sleep_ms(int ms)
{
    if (ms <= 0 || g_stop)
        return;
    struct timespec req = {
        .tv_sec = ms / 1000,
        .tv_nsec = (long)(ms % 1000) * 1000000L,
    };
    (void)nanosleep(&req, NULL);
}

static bool read_line_file(const char *path, char *buf, size_t sz)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    ssize_t n = read(fd, buf, sz - 1);
    close(fd);
    if (n <= 0)
        return false;
    buf[n] = '\0';
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' ||
                     buf[n - 1] == ' ' || buf[n - 1] == '\t'))
        buf[--n] = '\0';
    return true;
}

/* ---- PCA9555 LED control (strict 2-bit RMW) ---- */

struct leds {
    int fd;
    int cloud_on;  /* -1 unknown, 0 OFF, 1 ON */
    int sys_amber; /* -1 unknown, 0 Green, 1 Amber */
};

static int leds_open(struct leds *l)
{
    l->fd = open(I2C_DEV, O_RDWR | O_CLOEXEC);
    if (l->fd < 0) {
        perror("nse3000-ledd: open " I2C_DEV);
        return -1;
    }
    if (ioctl(l->fd, I2C_SLAVE, PCA9555_ADDR) < 0) {
        perror("nse3000-ledd: ioctl I2C_SLAVE");
        close(l->fd);
        l->fd = -1;
        return -1;
    }
    l->cloud_on = -1;
    l->sys_amber = -1;
    return 0;
}

static int i2c_read_reg(int fd, uint8_t reg, uint8_t *val)
{
    if (write(fd, &reg, 1) != 1)
        return -1;
    if (read(fd, val, 1) != 1)
        return -1;
    return 0;
}

static int i2c_write_reg(int fd, uint8_t reg, uint8_t val)
{
    uint8_t buf[2] = { reg, val };
    return (write(fd, buf, 2) == 2) ? 0 : -1;
}

static int leds_rmw_bit(int fd, uint8_t reg, uint8_t mask, bool clear_bit)
{
    uint8_t cur = 0;
    if (i2c_read_reg(fd, reg, &cur) != 0)
        return -1;
    uint8_t nxt = clear_bit ? (uint8_t)(cur & ~mask) : (uint8_t)(cur | mask);
    if (nxt != cur) {
        if (i2c_write_reg(fd, reg, nxt) != 0)
            return -1;
    }
    return 0;
}

static void leds_set(struct leds *l, bool cloud_on, bool sys_amber)
{
    if (l->fd < 0)
        return;
    if (l->sys_amber != (int)sys_amber) {
        if (leds_rmw_bit(l->fd, PCA9555_REG_OUT1, SYS_AMBER_MASK, sys_amber) == 0)
            l->sys_amber = (int)sys_amber;
    }
    if (l->cloud_on != (int)cloud_on) {
        if (leds_rmw_bit(l->fd, PCA9555_REG_OUT0, CLOUD_LED_MASK, cloud_on) == 0)
            l->cloud_on = (int)cloud_on;
    }
}

static void leds_close(struct leds *l)
{
    if (l->fd >= 0) {
        leds_set(l, false, false); /* Cloud OFF, System Green */
        close(l->fd);
        l->fd = -1;
    }
}

/* ---- WAN link check ---- */

static bool check_wan_up(const char *iface)
{
    char path[128];
    char buf[32];

    int n = snprintf(path, sizeof(path), "/sys/class/net/%s/carrier", iface);
    if (n <= 0 || (size_t)n >= sizeof(path))
        return false;
    if (!read_line_file(path, buf, sizeof(buf)) || buf[0] != '1')
        return false;

    n = snprintf(path, sizeof(path), "/sys/class/net/%s/operstate", iface);
    if (n <= 0 || (size_t)n >= sizeof(path))
        return false;
    if (!read_line_file(path, buf, sizeof(buf)))
        return false;

    return (strcmp(buf, "up") == 0 || strcmp(buf, "unknown") == 0);
}

/* ---- Health / error checks ---- */

static bool check_thermal(void)
{
    DIR *d = opendir("/sys/class/thermal");
    if (!d)
        return false;

    bool hot = false;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "thermal_zone", 12) != 0)
            continue;
        char path[PATH_MAX];
        char buf[32];
        int n = snprintf(path, sizeof(path), "/sys/class/thermal/%s/temp", ent->d_name);
        if (n <= 0 || (size_t)n >= sizeof(path))
            continue;
        if (!read_line_file(path, buf, sizeof(buf)))
            continue;
        char *end = NULL;
        errno = 0;
        long temp = strtol(buf, &end, 10);
        if (errno == 0 && end != buf && *end == '\0' && temp >= TEMP_LIMIT_MC) {
            hot = true;
            break;
        }
    }
    closedir(d);
    return hot;
}

static bool check_err_irqs(void)
{
    FILE *fp = fopen("/proc/interrupts", "r");
    if (!fp)
        return false;

    bool err = false;
    char line[1024];
    while (fgets(line, sizeof(line), fp) != NULL) {
        if (!strstr(line, "bman-err") &&
            !strstr(line, "qman-err") &&
            !strstr(line, "fman-err"))
            continue;
        char *p = strchr(line, ':');
        if (!p)
            continue;
        p++;
        while (*p != '\0') {
            while (*p == ' ' || *p == '\t')
                p++;
            if (!isdigit((unsigned char)*p))
                break;
            char *end = NULL;
            errno = 0;
            unsigned long cnt = strtoul(p, &end, 10);
            if (errno == 0 && end != p && cnt > 0) {
                err = true;
                break;
            }
            p = end;
        }
        if (err)
            break;
    }
    fclose(fp);
    return err;
}

static bool check_fdo_missing(void)
{
    struct stat st;
    return (stat("/sys/module/fdo", &st) != 0 || !S_ISDIR(st.st_mode));
}

static bool check_fe_arm_faulted(void)
{
    for (size_t i = 0; i < sizeof(FE_ARM_PATHS) / sizeof(FE_ARM_PATHS[0]); i++) {
        FILE *fp = fopen(FE_ARM_PATHS[i], "r");
        if (!fp)
            continue;
        bool fault = false;
        char line[512];
        while (fgets(line, sizeof(line), fp) != NULL) {
            if (strncmp(line, "Faulted ports:", 14) != 0)
                continue;
            char *val = line + 14;
            while (*val == ' ' || *val == '\t')
                val++;
            size_t len = strlen(val);
            while (len > 0 && (val[len - 1] == '\n' || val[len - 1] == '\r' ||
                               val[len - 1] == ' ' || val[len - 1] == '\t'))
                val[--len] = '\0';
            if (len > 0 && strcmp(val, "(none)") != 0)
                fault = true;
            break;
        }
        fclose(fp);
        return fault;
    }
    return false;
}

/* ---- Minimal raw D-Bus client for systemd NFailedUnits ---- */

struct wbuf {
    uint8_t data[256];
    size_t len;
};

static bool wb_bytes(struct wbuf *b, const void *src, size_t n)
{
    if (b->len + n > sizeof(b->data))
        return false;
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return true;
}

static bool wb_u8(struct wbuf *b, uint8_t v)
{
    return wb_bytes(b, &v, 1);
}

static bool wb_pad(struct wbuf *b, size_t align)
{
    size_t rem = b->len % align;
    if (rem == 0)
        return true;
    size_t pad = align - rem;
    if (b->len + pad > sizeof(b->data))
        return false;
    memset(b->data + b->len, 0, pad);
    b->len += pad;
    return true;
}

static bool wb_u32_le(struct wbuf *b, uint32_t v)
{
    uint8_t le[4] = {
        (uint8_t)(v & 0xffu),
        (uint8_t)((v >> 8) & 0xffu),
        (uint8_t)((v >> 16) & 0xffu),
        (uint8_t)((v >> 24) & 0xffu),
    };
    return wb_pad(b, 4) && wb_bytes(b, le, 4);
}

static bool wb_str(struct wbuf *b, const char *s)
{
    size_t n = strlen(s);
    return wb_u32_le(b, (uint32_t)n) && wb_bytes(b, s, n) && wb_u8(b, 0);
}

static bool wb_sig(struct wbuf *b, const char *s)
{
    size_t n = strlen(s);
    return wb_u8(b, (uint8_t)n) && wb_bytes(b, s, n) && wb_u8(b, 0);
}

static bool wb_hdr_field_str(struct wbuf *b, uint8_t code, const char *sig, const char *val)
{
    return wb_pad(b, 8) && wb_u8(b, code) && wb_sig(b, sig) && wb_str(b, val);
}

static bool wb_hdr_field_sig(struct wbuf *b, uint8_t code, const char *val)
{
    return wb_pad(b, 8) && wb_u8(b, code) && wb_sig(b, "g") && wb_sig(b, val);
}

static uint32_t read_u32_le(const uint8_t *p)
{
    return ((uint32_t)p[0]) |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static void put_u32_le(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static bool write_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, p + off, len - off, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR && !g_stop)
                continue;
            return false;
        }
        if (n == 0)
            return false;
        off += (size_t)n;
    }
    return true;
}

static bool read_exact(int fd, void *buf, size_t len)
{
    uint8_t *p = (uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, p + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR && !g_stop)
                continue;
            return false;
        }
        if (n == 0)
            return false;
        off += (size_t)n;
    }
    return true;
}

static bool dbus_auth_external(int fd)
{
    static const char auth_req[] = "\0AUTH EXTERNAL\r\nDATA\r\n";
    if (!write_all(fd, auth_req, sizeof(auth_req) - 1))
        return false;

    char line[256];
    size_t pos = 0;
    bool saw_ok = false;

    for (int i = 0; i < 512 && !saw_ok; i++) {
        char c;
        if (!read_exact(fd, &c, 1))
            return false;
        if (pos + 1 < sizeof(line))
            line[pos++] = c;
        if (c == '\n') {
            line[pos] = '\0';
            if (strncmp(line, "OK ", 3) == 0 && pos >= 2 &&
                line[pos - 2] == '\r' && line[pos - 1] == '\n') {
                saw_ok = true;
            } else if (strncmp(line, "REJECTED", 8) == 0 ||
                       strncmp(line, "ERROR", 5) == 0) {
                return false;
            }
            pos = 0;
        }
    }
    if (!saw_ok)
        return false;

    static const char begin_cmd[] = "BEGIN\r\n";
    return write_all(fd, begin_cmd, sizeof(begin_cmd) - 1);
}

static bool dbus_send_hello(int fd)
{
    struct wbuf m = { .len = 0 };
    uint8_t fixed[16] = { 'l', 1, 0, 1 };
    if (!wb_bytes(&m, fixed, sizeof(fixed)))
        return false;
    if (!wb_hdr_field_str(&m, 1, "o", "/org/freedesktop/DBus") ||
        !wb_hdr_field_str(&m, 3, "s", "Hello") ||
        !wb_hdr_field_str(&m, 2, "s", "org.freedesktop.DBus") ||
        !wb_hdr_field_str(&m, 6, "s", "org.freedesktop.DBus"))
        return false;
    uint32_t flen = (uint32_t)(m.len - 16);
    if (!wb_pad(&m, 8))
        return false;
    put_u32_le(m.data + 4, 0);
    put_u32_le(m.data + 8, 1);
    put_u32_le(m.data + 12, flen);
    return write_all(fd, m.data, m.len);
}

static bool dbus_send_get_failed(int fd)
{
    struct wbuf body = { .len = 0 };
    if (!wb_str(&body, "org.freedesktop.systemd1.Manager") ||
        !wb_str(&body, "NFailedUnits"))
        return false;

    struct wbuf m = { .len = 0 };
    uint8_t fixed[16] = { 'l', 1, 0, 1 };
    if (!wb_bytes(&m, fixed, sizeof(fixed)))
        return false;
    if (!wb_hdr_field_str(&m, 1, "o", "/org/freedesktop/systemd1") ||
        !wb_hdr_field_str(&m, 3, "s", "Get") ||
        !wb_hdr_field_str(&m, 2, "s", "org.freedesktop.DBus.Properties") ||
        !wb_hdr_field_str(&m, 6, "s", "org.freedesktop.systemd1") ||
        !wb_hdr_field_sig(&m, 8, "ss"))
        return false;
    uint32_t flen = (uint32_t)(m.len - 16);
    if (!wb_pad(&m, 8))
        return false;
    if (!wb_bytes(&m, body.data, body.len))
        return false;
    put_u32_le(m.data + 4, (uint32_t)body.len);
    put_u32_le(m.data + 8, 2);
    put_u32_le(m.data + 12, flen);
    return write_all(fd, m.data, m.len);
}

static uint32_t parse_reply_serial(const uint8_t *fbuf, size_t flen)
{
    uint32_t reply_serial = 0;
    size_t pos = 0;
    while (pos < flen) {
        size_t rem = pos % 8;
        if (rem != 0)
            pos += 8 - rem;
        if (pos + 3 > flen)
            break;
        uint8_t code = fbuf[pos++];
        uint8_t sig_len = fbuf[pos++];
        if (pos + sig_len + 1 > flen)
            break;
        char sig = (char)fbuf[pos];
        pos += (size_t)sig_len + 1;
        if (sig_len != 1)
            break;
        switch (sig) {
        case 'y':
            if (pos + 1 > flen)
                return reply_serial;
            pos += 1;
            break;
        case 'u': {
            size_t r = pos % 4;
            if (r != 0)
                pos += 4 - r;
            if (pos + 4 > flen)
                return reply_serial;
            uint32_t v = read_u32_le(fbuf + pos);
            if (code == 5)
                reply_serial = v;
            pos += 4;
            break;
        }
        case 's':
        case 'o': {
            size_t r = pos % 4;
            if (r != 0)
                pos += 4 - r;
            if (pos + 4 > flen)
                return reply_serial;
            uint32_t slen = read_u32_le(fbuf + pos);
            pos += 4;
            if (pos + slen + 1 > flen)
                return reply_serial;
            pos += (size_t)slen + 1;
            break;
        }
        case 'g': {
            if (pos + 1 > flen)
                return reply_serial;
            uint8_t glen = fbuf[pos++];
            if (pos + glen + 1 > flen)
                return reply_serial;
            pos += (size_t)glen + 1;
            break;
        }
        default:
            return reply_serial;
        }
    }
    return reply_serial;
}

static int query_failed_units(void)
{
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return -1;

    struct timeval tv = { .tv_sec = 2, .tv_usec = 0 };
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, DBUS_SOCKET_PATH, sizeof(addr.sun_path) - 1);

    int result = -1;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0)
        goto out;
    if (!dbus_auth_external(fd))
        goto out;
    if (!dbus_send_hello(fd) || !dbus_send_get_failed(fd))
        goto out;

    for (int i = 0; i < 16; i++) {
        uint8_t hdr[16];
        if (!read_exact(fd, hdr, sizeof(hdr)))
            break;
        if (hdr[0] != 'l')
            break;
        uint8_t mtype = hdr[1];
        uint32_t blen = read_u32_le(hdr + 4);
        uint32_t flen = read_u32_le(hdr + 12);
        if (flen > 65536u || blen > 65536u)
            break;
        size_t hdr_pad = (8u - (flen % 8u)) % 8u;
        size_t ftotal = (size_t)flen + hdr_pad;

        uint8_t *fbuf = (ftotal > 0) ? malloc(ftotal) : NULL;
        uint8_t *bbuf = (blen > 0) ? malloc(blen) : NULL;
        if ((ftotal > 0 && !fbuf) || (blen > 0 && !bbuf)) {
            free(fbuf);
            free(bbuf);
            break;
        }
        bool ok = (ftotal == 0 || read_exact(fd, fbuf, ftotal)) &&
                  (blen == 0 || read_exact(fd, bbuf, blen));
        if (!ok) {
            free(fbuf);
            free(bbuf);
            break;
        }

        uint32_t reply_serial = (fbuf != NULL) ? parse_reply_serial(fbuf, flen) : 0;
        if (reply_serial == 2) {
            if (mtype == 2 && blen >= 8 && bbuf[0] == 1 && bbuf[1] == 'u' && bbuf[2] == 0) {
                uint32_t v = read_u32_le(bbuf + 4);
                result = (v > (uint32_t)INT_MAX) ? INT_MAX : (int)v;
            }
            free(fbuf);
            free(bbuf);
            break;
        }
        free(fbuf);
        free(bbuf);
    }

out:
    close(fd);
    return result;
}

struct health {
    bool thermal;
    bool irq;
    bool fdo_missing;
    bool fe_arm;
    int failed_units;
    bool error;
};

static struct health check_health(void)
{
    struct health h = {
        .thermal = check_thermal(),
        .irq = check_err_irqs(),
        .fdo_missing = check_fdo_missing(),
        .fe_arm = check_fe_arm_faulted(),
        .failed_units = query_failed_units(),
    };
    h.error = h.thermal || h.irq || h.fdo_missing || h.fe_arm || (h.failed_units > 0);
    return h;
}

int main(int argc, char **argv)
{
    const char *wan_iface = getenv("NSE3000_WAN_IFACE");
    if (!wan_iface || wan_iface[0] == '\0')
        wan_iface = DEFAULT_WAN_IFACE;
    bool status_only = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--status") == 0) {
            status_only = true;
        } else if (strcmp(argv[i], "-w") == 0 && i + 1 < argc) {
            wan_iface = argv[++i];
        } else {
            fprintf(stderr, "Usage: %s [-w <iface>] [--status]\n", argv[0]);
            return 2;
        }
    }

    if (status_only) {
        bool wan_up = check_wan_up(wan_iface);
        struct health h = check_health();
        printf("wan=%s:%d err=%d thermal=%d irq=%d fdo_missing=%d fe_arm=%d failed_units=%d\n",
               wan_iface, wan_up ? 1 : 0, h.error ? 1 : 0,
               h.thermal ? 1 : 0, h.irq ? 1 : 0,
               h.fdo_missing ? 1 : 0, h.fe_arm ? 1 : 0,
               h.failed_units);
        return 0;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; /* interrupt sleeps immediately on SIGTERM/SIGINT */
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    struct leds led;
    if (leds_open(&led) != 0)
        return 1;

    /* Startup: System LED Green, 3 quick Cloud LED blinks */
    for (int i = 0; i < 3 && !g_stop; i++) {
        leds_set(&led, true, false);
        sleep_ms(STROBE_HALF_MS);
        if (g_stop)
            break;
        leds_set(&led, false, false);
        sleep_ms(STROBE_HALF_MS);
    }

    double last_health = -HEALTH_INTERVAL_S;
    bool in_error = false;
    bool strobe_on = false;

    while (!g_stop) {
        double now = monotonic_sec();
        if (now - last_health >= HEALTH_INTERVAL_S) {
            struct health h = check_health();
            in_error = h.error;
            last_health = now;
        }

        if (in_error) {
            strobe_on = !strobe_on;
            leds_set(&led, strobe_on, true); /* Cloud 5 Hz blink, System Amber */
            sleep_ms(STROBE_HALF_MS);
            continue;
        }

        strobe_on = false;
        if (check_wan_up(wan_iface))
            leds_set(&led, true, false);  /* Cloud steady ON, System steady Green */
        else
            leds_set(&led, false, true);  /* Cloud OFF, System steady Amber */

        sleep_ms(NORMAL_POLL_MS);
    }

    leds_close(&led);
    return 0;
}
