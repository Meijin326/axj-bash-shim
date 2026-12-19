// probe.m —— 临时诊断探针（YOY 启动崩溃排查用，验证完即移除）
//
// 目的：
//   1) 轮询 ACLIENT.dylib 的若干私有全局（0x6ff98 / 0x6ffa0 / 0x6ffa8 / 0x6ffac / 0x702e0），
//      记录它们的值何时变化；这些值决定了崩溃点 0x1a2b4 里 x8 的地址。
//   2) 安装 SIGBUS/SIGSEGV/SIGABRT 处理器：在 0x1a2b4 (str w9,[x8]) 触发时打印完整寄存器
//      与栈帧，并按 /var/mobile/axjprobe.mode 的内容决定行为：
//         skip（默认）：跳过这条写指令继续执行
//         redirect    ：把 x8 改指向探针自己的可写 scratch，让 str 成功
//         exit        ：记录后直接退出
//      其它未知崩溃：记录后还原默认处理并重新 raise，保留系统 .ips。
//   日志写到 /var/mobile/axjprobe.log（失败退 /tmp/axjprobe.log）。

#ifndef _XOPEN_SOURCE
#define _XOPEN_SOURCE 700
#endif
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <sys/un.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <signal.h>
#import <ucontext.h>
#import <sys/ucontext.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <pthread.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#import <execinfo.h>

#define PROBE_LOG_A "/var/mobile/axjprobe.log"
#define PROBE_LOG_B "/tmp/axjprobe.log"

static uint8_t g_probe_scratch[64] __attribute__((aligned(16), unused));

static const char *probe_log_path(void) {
    static char chosen[256];
    if (chosen[0] != '\0') return chosen;
    const char *cands[2] = {PROBE_LOG_A, PROBE_LOG_B};
    for (int i = 0; i < 2; i++) {
        FILE *f = fopen(cands[i], "a");
        if (f != NULL) {
            fclose(f);
            strncpy(chosen, cands[i], sizeof(chosen) - 1);
            return chosen;
        }
    }
    chosen[0] = '\0';
    return NULL;
}

static void probe_log(const char *fmt, ...) {
    const char *p = probe_log_path();
    if (p == NULL) return;
    FILE *f = fopen(p, "a");
    if (f == NULL) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static uintptr_t probe_aclient_base(void) {
    static uintptr_t cached = 0;
    if (cached != 0) return cached;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm == NULL) continue;
        if (strstr(nm, "ACLIENT.dylib") != NULL) {
            cached = (uintptr_t)_dyld_get_image_header(i);
            return cached;
        }
    }
    return 0;
}

static int probe_rd(uintptr_t addr, void *out, size_t n) {
    if (addr < 0x1000) return 0;
    vm_size_t got = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr, n,
                                         (vm_address_t)out, &got);
    return (kr == KERN_SUCCESS && got == n);
}

static uint64_t probe_rd64(uintptr_t a) {
    uint64_t v = 0;
    probe_rd(a, &v, 8);
    return v;
}

static uint32_t probe_rd32(uintptr_t a) {
    uint32_t v = 0;
    probe_rd(a, &v, 4);
    return v;
}

static void __attribute__((unused)) *probe_thread(void *arg) {
    (void)arg;
    uint64_t p98 = ~0ULL, pa0 = ~0ULL, p2e0 = ~0ULL;
    uint32_t pac = ~0U;
    uint8_t pa8 = 0xFF;
    for (int i = 0; i < 1500; i++) {   // ~30s
        usleep(20000);
        uintptr_t b = probe_aclient_base();
        if (b == 0) continue;
        uint64_t v98 = probe_rd64(b + 0x6ff98);
        uint64_t va0 = probe_rd64(b + 0x6ffa0);
        uint64_t v2e0 = probe_rd64(b + 0x702e0);
        uint32_t vac = probe_rd32(b + 0x6ffac);
        uint8_t va8 = 0;
        probe_rd(b + 0x6ffa8, &va8, 1);
        if (v98 != p98 || va0 != pa0 || vac != pac || v2e0 != p2e0 || va8 != pa8) {
            probe_log("P pid=%d 6ff98=%llx 6ffa0=%llx 6ffa8=%u 6ffac=%x 702e0=%llx",
                      getpid(), (unsigned long long)v98, (unsigned long long)va0,
                      (unsigned)va8, (unsigned)vac, (unsigned long long)v2e0);
            p98 = v98; pa0 = va0; pac = vac; p2e0 = v2e0; pa8 = va8;
            if (v98 != 0) {
                uint64_t q = 0;
                if (probe_rd(v98, &q, 8)) {
                    probe_log("   *6ff98=%llx (+0x858=%llx)",
                              (unsigned long long)q,
                              (unsigned long long)(v98 + 0x858));
                }
            }
            if (v2e0 != 0) {
                uint64_t q = 0, q2 = 0;
                if (probe_rd(v2e0, &q, 8)) probe_log("   *702e0=%llx", (unsigned long long)q);
                if (probe_rd(v2e0 + 4, &q2, 8)) probe_log("   *702e0+4=%llx", (unsigned long long)q2);
            }
        }
    }
    probe_log("P thread done pid=%d", getpid());
    return NULL;
}

#if !defined(__arm64e__)
static uintptr_t probe_yoy_base(void);

static void __attribute__((unused)) probe_dump_fp(uint64_t fp) {
    for (int k = 0; k < 16 && fp != 0; k++) {
        uint64_t prev = 0, lr = 0;
        if (!probe_rd(fp, &prev, 8)) break;
        if (!probe_rd(fp + 8, &lr, 8)) break;
        probe_log("   fp[%d] lr=%llx", k, (unsigned long long)lr);
        if (prev <= fp || prev > 0x800000000000ULL) break;
        fp = prev;
    }
}

static void __attribute__((unused)) probe_sig(int sig, siginfo_t *info, void *uctx) {
    ucontext_t *uc = (ucontext_t *)uctx;
    if (uc == NULL || uc->uc_mcontext == NULL) {
        probe_log("SIG %d no mcontext pid=%d", sig, getpid());
        return;
    }
    struct __darwin_mcontext64 *mc = uc->uc_mcontext;
    uint64_t *x = (uint64_t *)&mc->__ss;
    uint64_t pc = x[32];
    uintptr_t b = probe_aclient_base();
    uintptr_t yb = probe_yoy_base();
    probe_log("SIG %d pid=%d addr=%p pc=%llx base=%llx off=%llx yoy=%llx yoff=%llx",
              sig, getpid(), info ? info->si_addr : NULL,
              (unsigned long long)pc, (unsigned long long)b,
              (unsigned long long)(b ? (pc - b) : 0),
              (unsigned long long)yb,
              (unsigned long long)(yb && pc >= yb && pc < yb + 0x800000 ? (pc - yb) : 0));
    probe_log("   x0=%llx x1=%llx x2=%llx x3=%llx x4=%llx x5=%llx x6=%llx x7=%llx",
              (unsigned long long)x[0], (unsigned long long)x[1], (unsigned long long)x[2],
              (unsigned long long)x[3], (unsigned long long)x[4], (unsigned long long)x[5],
              (unsigned long long)x[6], (unsigned long long)x[7]);
    probe_log("   x8=%llx x9=%llx x19=%llx x20=%llx x21=%llx x22=%llx x23=%llx x24=%llx",
              (unsigned long long)x[8], (unsigned long long)x[9], (unsigned long long)x[19],
              (unsigned long long)x[20], (unsigned long long)x[21], (unsigned long long)x[22],
              (unsigned long long)x[23], (unsigned long long)x[24]);
    probe_log("   x25=%llx x26=%llx x27=%llx x28=%llx fp=%llx lr=%llx sp=%llx",
              (unsigned long long)x[25], (unsigned long long)x[26], (unsigned long long)x[27],
              (unsigned long long)x[28], (unsigned long long)x[29], (unsigned long long)x[30],
              (unsigned long long)x[31]);
    probe_dump_fp(x[29]);

    if (b != 0 && pc == b + 0x1a2b4) {
        probe_log("   HIT 1a2b4  [x24]=%llx [x19+0x70]=%llx [x19+0x7c]=%x",
                  (unsigned long long)probe_rd64(x[24]),
                  (unsigned long long)probe_rd64(x[19] + 0x70),
                  probe_rd32(x[19] + 0x7c));
        char mode[32];
        mode[0] = '\0';
        FILE *mf = fopen("/var/mobile/axjprobe.mode", "r");
        if (mf != NULL) {
            if (fgets(mode, sizeof(mode), mf) == NULL) mode[0] = '\0';
            fclose(mf);
        }
        if (strstr(mode, "redirect") != NULL) {
            x[8] = (uint64_t)(uintptr_t)g_probe_scratch;
            probe_log("   -> redirect x8=%p", g_probe_scratch);
            return;
        }
        if (strstr(mode, "exit") != NULL) {
            probe_log("   -> exit(77)");
            _exit(77);
        }
        x[32] = pc + 4;
        probe_log("   -> skip pc+4 -> %llx", (unsigned long long)x[32]);
        return;
    }

    // 其它崩溃：先还原默认处理再重新 raise，保留系统 .ips
    probe_log("   -> default re-raise");
    signal(sig, SIG_DFL);
    raise(sig);
}

static void __attribute__((unused)) probe_install(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = probe_sig;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    int r1 = sigaction(SIGBUS, &sa, NULL);
    int r2 = sigaction(SIGSEGV, &sa, NULL);
    int r3 = sigaction(SIGABRT, &sa, NULL);
    int r4 = sigaction(SIGILL, &sa, NULL);
    probe_log("P install sigaction bus=%d segv=%d abrt=%d ill=%d", r1, r2, r3, r4);
}
#endif


static uintptr_t probe_yoy_base(void) {
    static uintptr_t cached = 0;
    if (cached != 0) return cached;
    // 不要用 _dyld_get_image_name 的 "/YOY" 末尾匹配：verpick 的 mask hook 会把
    // YOY.app 路径改成 /usr/lib/system/libdyld.dylib，导致这里匹配不到（base=0，
    // DEC hook 装不上，随后走原 DEC 崩溃）。改用 _NSGetExecutablePath 精确匹配。
    char exe[1024];
    uint32_t exesz = sizeof(exe);
    if (_NSGetExecutablePath(exe, &exesz) == 0) {
        uint32_t n = _dyld_image_count();
        for (uint32_t i = 0; i < n; i++) {
            const char *nm = _dyld_get_image_name(i);
            if (nm != NULL && strcmp(nm, exe) == 0) {
                cached = (uintptr_t)_dyld_get_image_header(i);
                return cached;
            }
        }
    }
    return 0;
}

static void probe_hex(const char *tag, uintptr_t ptr, size_t n) {
    if (ptr == 0 || n == 0) { probe_log("   %s ptr=%p n=0", tag, (void*)ptr); return; }
    uint8_t buf[48];
    size_t k = n < sizeof(buf) ? n : sizeof(buf);
    if (!probe_rd(ptr, buf, k)) { probe_log("   %s ptr=%p n=%zu unreadable", tag, (void*)ptr, n); return; }
    char line[256]; int pos = 0;
    pos += snprintf(line + pos, sizeof(line) - pos, "   %s n=%zu ", tag, n);
    for (size_t i = 0; i < k && pos < (int)sizeof(line) - 4; i++)
        pos += snprintf(line + pos, sizeof(line) - pos, "%02x", buf[i]);
    probe_log("%s", line);
}

static void probe_rec(const char *pathfmt, char type, int fd, const void *buf, size_t n);

static long (*g_orig_yoy_dec)(uintptr_t in, long len, uintptr_t key, uintptr_t iv, uintptr_t out);
static long probe_yoy_dec_replace(uintptr_t in, long len, uintptr_t key, uintptr_t iv, uintptr_t out) {
    probe_log("DEC pid=%d in=%p len=%ld key=%p iv=%p out=%p", getpid(), (void*)in, len, (void*)key, (void*)iv, (void*)out);
    if (in != 0 && len > 0) probe_rec("/var/mobile/axjdec_%d.bin", 'I', 0, (const void *)in, (size_t)len);
    if (key != 0) probe_rec("/var/mobile/axjdec_%d.bin", 'K', 0, (const void *)key, 32);
    if (iv != 0) probe_rec("/var/mobile/axjdec_%d.bin", 'V', 0, (const void *)iv, 16);
    probe_log("   retaddr=%p", __builtin_return_address(0));
    probe_hex("in ", in, (size_t)(len > 0 ? (len < 48 ? len : 48) : 0));
    probe_hex("key", key, 32);
    probe_hex("iv ", iv, 16);
    /* 实验开关：/var/mobile/axjprobe.fake 存在时，
       不调用原函数，改把文件内容当作"解密结果"写回 out（用于绕过在线校验继续走流程）。
       注意容量：调用方按密文 len 在栈上分 roundup16(len) 字节缓冲区，并在 out[r] 补 NUL
       （yoy+0xcfb88 附近），所以 r 必须 <= len-1，否则踩栈溢出。
       完整 fake 放不下时依次回退 fake.short(57B) / fake.tiny(14B)。 */
    // App 有时用 in=0/len=0 调 DEC（探测/初始化路径），原 DEC 会 abort。
    // 直接返回 0：调用方 cmp w0,#1; b.lt 走返回 nil 的安全分支，不崩。
    if (in == 0 || len <= 0) {
        probe_log("DEC EMPTY in=%p len=%ld -> 0", (void *)in, len);
        return 0;
    }
    if (out != 0) {
        uint8_t fb[2048];
        long cap = len - 1;
        const char *cand[3] = { "/var/mobile/axjprobe.fake", "/var/mobile/axjprobe.fake.short", "/var/mobile/axjprobe.fake.tiny" };
        for (int ci = 0; ci < 3; ci++) {
            int fd = open(cand[ci], O_RDONLY);
            if (fd < 0) continue;
            long n = read(fd, fb, sizeof(fb) - 1);
            close(fd);
            if (n <= 0) continue;
            if (n > cap) {
                probe_log("DEC FAKE_SKIP %s n=%ld cap=%ld", cand[ci], n, cap);
                continue;
            }
            memcpy((void *)out, fb, (size_t)n);
            ((uint8_t *)out)[n] = 0;
            probe_log("DEC FAKE(%s) len=%ld cap=%ld -> %ld [%.*s]", cand[ci], len, cap, n, (int)(n > 100 ? 100 : n), (char *)fb);
            return n;
        }
    }
    long r = g_orig_yoy_dec(in, len, key, iv, out);
    probe_log("DEC ret=%ld", r);
    if (r > 0 && out != 0) {
        probe_rec("/var/mobile/axjdec_full_%d.bin", 'P', 0, (const void *)out, (size_t)r);
        probe_log("DEC PLAIN full=%ld -> /var/mobile/axjdec_full_%d.bin", r, getpid());
        probe_hex("plain", out, (size_t)(r < 160 ? r : 160));
        char pb[200];
        long pn = r < (long)sizeof(pb) - 1 ? r : (long)sizeof(pb) - 1;
        if (probe_rd(out, pb, (size_t)pn)) {
            pb[pn] = 0;
            probe_log("DEC PLAIN [%s]", pb);
        }
    }
    return r;
}


static id (*g_orig_yoy_b64)(id);
static id probe_yoy_b64_replace(id str) {
    NSUInteger l = 0;
    const char *cls = object_getClassName(str);
    NSString *s = (NSString *)str;
    if ([str isKindOfClass:[NSString class]]) l = [s length];
    probe_log("B64IN cls=%s len=%lu", cls ? cls : "?", (unsigned long)l);
    if (l > 0 && l < 2000 && [str isKindOfClass:[NSString class]]) {
        const char *u = [s UTF8String];
        if (u != NULL) {
            size_t ul = strlen(u);
            char head[81]; size_t hk = ul < 80 ? ul : 80;
            memcpy(head, u, hk); head[hk] = 0;
            const char *tail = ul > 32 ? u + ul - 32 : u;
            probe_log("B64IN utf8len=%zu head=%.80s tail=%s", ul, head, tail);
        }
    }
    id r = g_orig_yoy_b64(str);
    NSUInteger rl = 0;
    if (r != nil && [r isKindOfClass:[NSData class]]) rl = [(NSData *)r length];
    probe_log("B64OUT r=%p len=%lu", r, (unsigned long)rl);
    if (r == nil && l > 0 && [str isKindOfClass:[NSString class]]) {
        NSData *t = [[NSData alloc] initWithBase64EncodedString:s options:1];
        probe_log("B64 SELFTEST opt1 len=%lu", (unsigned long)(t ? [t length] : 0));
    }
    return r;
}

static int g_dec_hooked = 0;
static void probe_hook_yoy_dec(void) {
    if (g_dec_hooked) return;
    uintptr_t b = probe_yoy_base();
    probe_log("P yoy base=%p", (void*)b);
    if (b == 0) return;
    MSHookFunction((void *)(b + 0x68b18), (void *)probe_yoy_dec_replace, (void **)&g_orig_yoy_dec);
    probe_log("P hooked yoy+0x68b18 -> %p", (void*)g_orig_yoy_dec);
    MSHookFunction((void *)(b + 0x945b4), (void *)probe_yoy_b64_replace, (void **)&g_orig_yoy_b64);
    probe_log("P hooked yoy+0x945b4 -> %p", (void*)g_orig_yoy_b64);
    g_dec_hooked = 1;
}

// constructor 早期镜像可能还没注册全，延迟重试直到 hook 装上
static void *probe_dec_retry_thread(void *arg) {
    (void)arg;
    for (int i = 0; i < 200 && !g_dec_hooked; i++) {   // 最多 ~20s
        probe_hook_yoy_dec();
        if (g_dec_hooked) break;
        usleep(100000);
    }
    return NULL;
}
static void probe_install_dec_retry(void) {
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    if (pthread_create(&th, &attr, probe_dec_retry_thread, NULL) != 0)
        probe_log("P dec retry pthread_create failed");
    pthread_attr_destroy(&attr);
}



static void probe_rec(const char *pathfmt, char type, int fd, const void *buf, size_t n) {
    char path[160];
    snprintf(path, sizeof(path), pathfmt, getpid());
    FILE *f = fopen(path, "ab");
    if (f == NULL) return;
    uint8_t hdr[9];
    hdr[0] = (uint8_t)type;
    memcpy(hdr + 1, &fd, 4);
    uint32_t ln = (uint32_t)n;
    memcpy(hdr + 5, &ln, 4);
    fwrite(hdr, 1, 9, f);
    if (buf != NULL && n > 0) fwrite(buf, 1, n, f);
    fclose(f);
}

static int (*g_orig_connect)(int, const struct sockaddr *, socklen_t);
static int probe_connect_replace(int fd, const struct sockaddr *sa, socklen_t len) {
    char ip[80] = "?";
    int port = 0;
    int fam = sa ? (int)sa->sa_family : -1;
    if (sa != NULL) {
        if (sa->sa_family == AF_INET) {
            const struct sockaddr_in *s4 = (const struct sockaddr_in *)sa;
            inet_ntop(AF_INET, &s4->sin_addr, ip, sizeof(ip));
            port = ntohs(s4->sin_port);
        } else if (sa->sa_family == AF_INET6) {
            const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)sa;
            inet_ntop(AF_INET6, &s6->sin6_addr, ip, sizeof(ip));
            port = ntohs(s6->sin6_port);
        } else if (sa->sa_family == AF_UNIX) {
            const struct sockaddr_un *su = (const struct sockaddr_un *)sa;
            snprintf(ip, sizeof(ip), "unix:%.*s", (int)sizeof(su->sun_path), su->sun_path);
        }
    }
    int r = g_orig_connect(fd, sa, len);
    int er = errno;
    probe_log("NET connect fd=%d fam=%d %s:%d -> %d errno=%d", fd, fam, ip, port, r, er);
    return r;
}

static int g_net_logs = 0;
static void probe_buf_hex(const char *tag, const void *buf, long n) {
    if (g_net_logs > 120) return;
    const uint8_t *b = (const uint8_t *)buf;
    char line[256]; int pos = 0;
    pos += snprintf(line + pos, sizeof(line) - pos, "%s n=%ld ", tag, n);
    long k = n < 32 ? n : 32;
    for (long i = 0; i < k && pos < (int)sizeof(line) - 4; i++)
        pos += snprintf(line + pos, sizeof(line) - pos, "%02x", b[i]);
    probe_log("%s", line);
}

static void probe_bt(const char *tag) {
    void *bt[24];
    int n = backtrace(bt, 24);
    uintptr_t b = probe_yoy_base();
    uintptr_t ab = probe_aclient_base();
    char line[640]; int pos = 0;
    pos += snprintf(line + pos, sizeof(line) - pos, "BT %s n=%d", tag, n);
    for (int i = 0; i < n && pos < (int)sizeof(line) - 32; i++) {
        uintptr_t a = (uintptr_t)bt[i];
        if (b != 0 && a >= b && a < b + 0x1000000)
            pos += snprintf(line + pos, sizeof(line) - pos, " y+%lx", (unsigned long)(a - b));
        else if (ab != 0 && a >= ab && a < ab + 0x100000)
            pos += snprintf(line + pos, sizeof(line) - pos, " a+%lx", (unsigned long)(a - ab));
        else
            pos += snprintf(line + pos, sizeof(line) - pos, " %p", (void *)a);
    }
    probe_log("%s", line);
}

static ssize_t (*g_orig_send)(int, const void *, size_t, int);
static ssize_t probe_send_replace(int fd, const void *buf, size_t len, int flags) {
    if (len > 100 && g_net_logs < 20) probe_bt("send");
    probe_rec("/var/mobile/axjnet_%d.bin", 'S', fd, buf, len);
    if (g_net_logs++ < 120) {
        probe_log("NET send fd=%d len=%zu", fd, len);
        probe_buf_hex("   out", buf, (long)len);
    }
    ssize_t r = g_orig_send(fd, buf, len, flags);
    if (g_net_logs < 120) probe_log("NET send ret=%ld errno=%d", (long)r, errno);
    return r;
}

static ssize_t (*g_orig_recv)(int, void *, size_t, int);
static ssize_t probe_recv_replace(int fd, void *buf, size_t len, int flags) {
    ssize_t r = g_orig_recv(fd, buf, len, flags);
    if (r > 0) probe_rec("/var/mobile/axjnet_%d.bin", 'R', fd, buf, (size_t)r);
    if (g_net_logs++ < 120) {
        probe_log("NET recv fd=%d len=%zu -> %ld errno=%d", fd, len, (long)r, errno);
        if (r > 0) probe_buf_hex("   in ", buf, (long)r);
    }
    return r;
}

static size_t (*g_orig_cccrypt)(int op, int alg, int options, const void *key, size_t keyLen,
                                const void *iv, const void *in, size_t inLen,
                                void *out, size_t outAvail, size_t *outMoved);
static size_t probe_cccrypt_replace(int op, int alg, int options, const void *key, size_t keyLen,
                                    const void *iv, const void *in, size_t inLen,
                                    void *out, size_t outAvail, size_t *outMoved) {
    probe_log("CCCrypt op=%d alg=%d opt=%x keyLen=%zu inLen=%zu", op, alg, options, keyLen, inLen);
    probe_hex("   ckey", (uintptr_t)key, keyLen < 48 ? keyLen : 48);
    probe_hex("   civ ", (uintptr_t)iv, 16);
    probe_hex("   cin ", (uintptr_t)in, inLen < 128 ? inLen : 128);
    size_t r = g_orig_cccrypt(op, alg, options, key, keyLen, iv, in, inLen, out, outAvail, outMoved);
    probe_log("CCCrypt ret=%zu moved=%zu", r, outMoved ? *outMoved : 0);
    if (out != NULL) probe_hex("   cout", (uintptr_t)out, outAvail < 128 ? outAvail : 128);
    return r;
}

static void (*g_orig_abort)(void);
// 已知 App 网络层(BoringSSL)在假响应下会走断言，返回地址 y+0x2112ec / y+0x210e74
// （调用链全在 y+1e8xxx..y+2e4xxx 的 C++ 网络库，与 JSON 解析无关）。
// 对这些点直接跳过 abort，让 App 继续渲染页面。
static void probe_abort_replace(void) {
    void *bt[24];
    int n = backtrace(bt, 24);
    uintptr_t base = probe_yoy_base();
    int skip = 0;
    unsigned long hit = 0;
    for (int i = 0; i < n; i++) {
        uintptr_t a = (uintptr_t)bt[i];
        if (base != 0 && a >= base && a < base + 0x600000) {
            unsigned long off = (unsigned long)(a - base);
            if (off == 0x2112ec || off == 0x2112f0 || off == 0x210e74 || off == 0x210e78) {
                skip = 1; hit = off; break;
            }
        }
    }
    probe_log("ABORT pid=%d skip=%d hit=%lx", getpid(), skip, hit);
    if (skip) {
        probe_bt("abort-skip");
        return;
    }
    probe_bt("abort");
    if (g_orig_abort) g_orig_abort();
    _exit(134);
}

static void *probe_warm_thread(void *arg) {
    (void)arg;
    for (int i = 0; i < 3000; i++) {   // 最多 ~30s
        uintptr_t b = probe_aclient_base();
        if (b != 0) {
            probe_log("P aclient base=%p", (void *)b);
            return NULL;
        }
        usleep(10000);
    }
    return NULL;
}

static void probe_install_warm(void) {
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    if (pthread_create(&th, &attr, probe_warm_thread, NULL) != 0) {
        probe_log("P warm pthread_create failed");
    }
    pthread_attr_destroy(&attr);
}

static void probe_hook_net(void) {
    void *p;
    /* 1.4.3: 网络/CCCrypt 钩子会让 ACLIENT 反篡改检测更易崩溃，默认关闭 */
    if (0) {
        p = dlsym(RTLD_DEFAULT, "CCCrypt");
        if (p) { MSHookFunction(p, (void *)probe_cccrypt_replace, (void **)&g_orig_cccrypt); probe_log("P hooked CCCrypt"); }
        p = dlsym(RTLD_DEFAULT, "connect");
        if (p) { MSHookFunction(p, (void *)probe_connect_replace, (void **)&g_orig_connect); probe_log("P hooked connect"); }
        p = dlsym(RTLD_DEFAULT, "send");
        if (p) { MSHookFunction(p, (void *)probe_send_replace, (void **)&g_orig_send); probe_log("P hooked send"); }
        p = dlsym(RTLD_DEFAULT, "recv");
        if (p) { MSHookFunction(p, (void *)probe_recv_replace, (void **)&g_orig_recv); probe_log("P hooked recv"); }
    }
    p = dlsym(RTLD_DEFAULT, "abort");
    if (p) { MSHookFunction(p, (void *)probe_abort_replace, (void **)&g_orig_abort); probe_log("P hooked abort"); }
}

static void *probe_version_thread(void *arg) {
    (void)arg;
    sleep(8);
    uintptr_t b = probe_yoy_base();
    if (b == 0) { probe_log("VERFN no yoy base"); return NULL; }
    probe_log("VERFN call 0x928e8 base=%p", (void *)b);
    typedef void (*vfn_t)(int, void *);
    vfn_t fn = (vfn_t)(b + 0x928e8);
    void (^cb)(id, id) = ^(id oids, id sids) {
        NSUInteger lo = 0, ls = 0;
        if ([oids isKindOfClass:[NSString class]]) lo = [(NSString *)oids length];
        if ([sids isKindOfClass:[NSString class]]) ls = [(NSString *)sids length];
        probe_log("VERCB oids=%p(%lu) sids=%p(%lu)", oids, (unsigned long)lo, sids, (unsigned long)ls);
        if (lo > 0) {
            const char *u = [(NSString *)oids UTF8String];
            FILE *f = fopen("/var/mobile/axjver_oids.txt", "w");
            if (f) { fwrite(u, 1, strlen(u), f); fclose(f); }
        }
        if (ls > 0) {
            const char *u = [(NSString *)sids UTF8String];
            FILE *f = fopen("/var/mobile/axjver_sids.txt", "w");
            if (f) { fwrite(u, 1, strlen(u), f); fclose(f); }
        }
    };
    fn(2, (__bridge void *)cb);
    probe_log("VERFN returned");
    return NULL;
}

static void probe_install_version_fetch(void) {
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    if (pthread_create(&th, &attr, probe_version_thread, NULL) != 0)
        probe_log("VERFN pthread_create failed");
    pthread_attr_destroy(&attr);
}

__attribute__((constructor)) static void probe_init(void) {
    probe_log("=== PROBE LOADED pid=%d uid=%d ===", getpid(), getuid());
#if !defined(__arm64e__)
    probe_install();
#endif
    probe_hook_yoy_dec();
    probe_install_dec_retry();
    probe_hook_net();
    probe_install_warm();
    probe_install_version_fetch();
}
