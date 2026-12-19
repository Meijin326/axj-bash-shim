// verpick.m —— AXJ(YOY) 版本选择页：自写数据源 + 新机在前 + ≥18 伪装钳制到 ≤17
//
// 背景（2026-12-19，阶段 1）
//   - 运行期定论：屏幕顺序 == IFIOSVersionSelector 的 _groups 数组正序；
//     版本页每行显示 = 分组对象 -nJBJB... 数组[行]（= 选中回调传出的字符串）。
//     -tableView:didSelectRowAtIndexPath: 单选时把该字符串交给 ivar 0x7b4 的回调块
//     （block(section, row, value)）；回调里做 [deviceEnv setSystemVersion:value]，
//     再用 [gYCnMNGZ BnaEM...:value] 查出 build/webkit 等字段写入身份。
//   - 伪装 systemVersion 的 major ≥ 18 会让 PVZ2 自判异常 exit(0)，实测定论上限 = 17。
//
// 本文件做的事（全部运行期，不再改 App 二进制）
//   1. 接管 IFIOSVersionSelector 的表格数据源/代理：分组按 iOS 大版本降序
//      （27 → 26 → 18 → 17 → 16 → 15 → 14 → 13；其它 <13 的分组不显示）。
//   2. 分组标签原样保留（如 IOS 27 / IOS 26 / IOS 18，外观仍是 13~27）。
//   3. major ≥ 18 的分组：行文本照旧显示（如 27.0.1），但真正传给回调的 value
//      换成 iOS 17 分组里的原始行串（如 17.7）—— 该串本身是 App 内置版本配置
//      认得的 key，所以 setSystemVersion: 与 build/webkit 查询都能命中，
//      实际落盘/生成的 systemVersion 必然是 ≤17 的身份。
//      major ≤ 17 的分组：value == 显示文本，行为与原版一致。
//   4. 行文本、分组标签、可用版本串全部在运行期从原版 _groups 读取（不硬编码数据），
//      原版数据没准备好时回退原实现。
//
// 依赖的 ivar 偏移（运行期从 offset 表读，App 7.3.7 / iOS 14.3）：
//   0x7b4 onSelected 块；0x7b8 当前值（systemVersion，用于勾选）；
//   0x7bc productDisplayName；0x7c0 是否为多选；0x7cc _groups。
//   若 offsets 不合法（换了 App 版本）则不安装任何 hook，完全不干预原版。
//
// 诊断日志（多路径回退，与 verorder 相同）：
//   /var/mobile/Documents/axjverpick.log -> /var/mobile/axjverpick.log
//   -> $HOME/axjverpick.log -> /tmp/axjverpick.log

#import <substrate.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <stdarg.h>
#import <time.h>
#import <unistd.h>
#import <dlfcn.h>
#import <pthread.h>
#import <sys/stat.h>

#define VP_LOG_MAX 256 * 1024

#define VP_SLOT_BASE 0x400000u
#define VP_OFF_BLOCK 0x7b4u
#define VP_OFF_NAME 0x7b8u
#define VP_OFF_PROD 0x7bcu
#define VP_OFF_MULTI 0x7c0u
#define VP_OFF_GROUPS 0x7ccu

#define VP_SEL_LABEL "bKUzXkYeElqHVKDUDRazsjKaJnIPwNyvQIkwBwlW"
#define VP_SEL_ROWS "nJBJBszfFUGEzPJBVhxIggoNkYyJNJjYIuRhioHK"
#define VP_SEL_KEY "TheojRJwVaYVRPhRvLprwmNQJsVDUlZRTPzBPjNv"
#define VP_SEL_ARR_UW "nNXQFrkBJriShsBjDKeRaYvXPUKftfBzhRTbrMor"
#define VP_SEL_ARR_US "BPHEOHxYOHwpiaWBxjxqOKVzusOiPyPRAQizNyHQ"
#define VP_SEL_ARR_UV "IPaElWwKDsgirmXpCsJxQWvzFYBcKsOdIfESwyBV"
#define VP_SEL_ARR_VC "JiYHnRwtqhbmbIHTNTglxvUmZvVFVxPyPvSmTulp"
#define VP_SEL_ARR_UM "ovQjgbfvndXARTdhTFPiNeSmsGsVjJHLsUGWkaKv"

#define VP_CELL_ID "axjverpick.cell"

// ---------------------------------------------------------------- log

static const char *vp_log_path(void) {
    static char chosen[1024];
    if (chosen[0] != '\0') return chosen;

    char homep[900];
    homep[0] = '\0';
    const char *home = getenv("HOME");
    if (home != NULL && home[0] != '\0') snprintf(homep, sizeof(homep), "%s/axjverpick.log", home);

    const char *cands[4];
    cands[0] = "/var/mobile/Documents/axjverpick.log";
    cands[1] = "/var/mobile/axjverpick.log";
    cands[2] = (homep[0] != '\0') ? homep : NULL;
    cands[3] = "/tmp/axjverpick.log";

    for (int i = 0; i < 4; i++) {
        if (cands[i] == NULL) continue;
        FILE *f = fopen(cands[i], "a");
        if (f != NULL) {
            fclose(f);
            strncpy(chosen, cands[i], sizeof(chosen) - 1);
            chosen[sizeof(chosen) - 1] = '\0';
            return chosen;
        }
    }
    chosen[0] = '\0';
    return NULL;
}

static void vp_log(const char *fmt, ...) {
    const char *path = vp_log_path();
    if (path == NULL) return;

    struct stat st;
    if (stat(path, &st) == 0 && st.st_size > VP_LOG_MAX) unlink(path);

    FILE *f = fopen(path, "a");
    if (f == NULL) return;

    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    fprintf(f, "[%02d:%02d:%02d] ", tmv.tm_hour, tmv.tm_min, tmv.tm_sec);

    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

// ---------------------------------------------------------------- 运行期偏移


// 取主程序(YOY)的 image base：_dyld_get_image_header(0) 在 Dopamine 注入早期不一定
// 指向主程序（实测曾返回 systemhook.dylib → 读 +0x4007b4 直接 SIGSEGV），
// 所以按可执行路径在已加载镜像里查找，匹配不到再退 index 0。
static uintptr_t axj_main_base(void) {
    static uintptr_t cached = 0;
    if (cached != 0) return cached;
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
        for (uint32_t i = 0; i < n; i++) {
            const char *nm = _dyld_get_image_name(i);
            if (nm != NULL && strstr(nm, "/YOY.app/YOY") != NULL) {
                cached = (uintptr_t)_dyld_get_image_header(i);
                return cached;
            }
        }
    }
    cached = (uintptr_t)_dyld_get_image_header(0);
    return cached;
}

static int32_t vp_slot(uint32_t slot) {
    uintptr_t base = axj_main_base();
    if (base == 0) return -1;
    return *(int32_t *)(base + VP_SLOT_BASE + slot);
}

static BOOL vp_offsets_ok(void) {
    int32_t o[5];
    o[0] = vp_slot(VP_OFF_BLOCK);
    o[1] = vp_slot(VP_OFF_NAME);
    o[2] = vp_slot(VP_OFF_PROD);
    o[3] = vp_slot(VP_OFF_MULTI);
    o[4] = vp_slot(VP_OFF_GROUPS);
    // 偏移表里 block/name 的顺序并不固定（实测 iPhone12,5: 0x28/0x18；
    // iPad6,3 15.2: 0x3b0/0x3a0），不能要求递增，只校验范围、对齐与互不相同。
    for (int i = 0; i < 5; i++) {
        if (o[i] < 0x80 || o[i] > 0x3000) return NO;
        if ((o[i] & 3) != 0) return NO;
        for (int j = 0; j < i; j++) {
            if (o[i] == o[j]) return NO;
        }
    }
    return YES;
}

static id vp_ivar_obj(id self, uint32_t slot) {
    int32_t off = vp_slot(slot);
    if (off <= 0) return nil;
    void *p = (char *)(__bridge void *)self + off;
    return (__bridge id)(*(void **)p);
}

static BOOL vp_ivar_bool(id self, uint32_t slot) {
    int32_t off = vp_slot(slot);
    if (off <= 0) return NO;
    uint8_t *p = (uint8_t *)(__bridge void *)self + off;
    return (*p != 0);
}

// ---------------------------------------------------------------- 安全取值

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

static id vp_call_obj(id obj, const char *selName) {
    if (obj == nil) return nil;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return nil;
    NSMethodSignature *sig = [obj methodSignatureForSelector:s];
    if (sig == nil) return nil;
    const char *rt = [sig methodReturnType];
    if (rt == NULL || rt[0] != '@') return nil;
    return [obj performSelector:s];
}

#pragma clang diagnostic pop

static NSString *vp_str_of(id obj, const char *selName) {
    id v = vp_call_obj(obj, selName);
    if ([v isKindOfClass:[NSString class]]) return v;
    return nil;
}

// 从标签里取第一个连续数字段（"IOS 27" -> 27；"iOS 27.0" -> 27）
static NSInteger vp_major(NSString *label) {
    if (label == nil) return -1;
    const char *s = [label UTF8String];
    if (s == NULL) return -1;
    while (*s && (*s < '0' || *s > '9')) s++;
    if (*s == '\0') return -1;
    NSInteger n = 0;
    while (*s >= '0' && *s <= '9') {
        n = n * 10 + (*s - '0');
        if (n > 100000) break;
        s++;
    }
    return n;
}

// ---------------------------------------------------------------- 数据结构

@interface VPEntry : NSObject
@property (nonatomic, strong) id group;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, strong) NSArray *rows;       // 显示文本（原版 nJBJB...）
@property (nonatomic, strong) NSArray *mapRows;    // 钳制后传给回调的行串（仅 clamped 时用）
@property (nonatomic, assign) NSInteger major;
@property (nonatomic, assign) BOOL clamped;
@end

@implementation VPEntry
@end

// 读取当前 _groups 并转换为显示用条目；不可用返回 nil（调用方回退原实现）
static NSArray *vp_entries(id vc) {
    id groupsObj = vp_ivar_obj(vc, VP_OFF_GROUPS);
    if (![groupsObj isKindOfClass:[NSArray class]]) {
        static time_t last1 = 0; time_t now = time(NULL);
        if (now != last1) { last1 = now; vp_log("entries nil: groups=%s off=%d", groupsObj ? object_getClassName(groupsObj) : "nil", (int)vp_slot(VP_OFF_GROUPS)); }
        return nil;
    }
    NSArray *groups = (NSArray *)groupsObj;
    if (groups.count == 0) {
        static time_t last2 = 0; time_t now = time(NULL);
        if (now != last2) { last2 = now; vp_log("entries nil: groups empty (off=%d)", (int)vp_slot(VP_OFF_GROUPS)); }
        return nil;
    }

    NSMutableArray *list = [NSMutableArray array];
    for (id g in groups) {
        if (g == nil) continue;
        NSString *lab = vp_str_of(g, VP_SEL_LABEL);
        NSInteger major = vp_major(lab);
        if (major < 13) continue;                      // 只保留 13 及以上（含未来的更高版本）
        id rowsObj = vp_call_obj(g, VP_SEL_ROWS);
        NSArray *rows = [rowsObj isKindOfClass:[NSArray class]] ? (NSArray *)rowsObj : @[];

        VPEntry *e = [[VPEntry alloc] init];
        e.group = g;
        e.label = lab ? lab : [NSString stringWithFormat:@"IOS %ld", (long)major];
        e.major = major;
        e.rows = rows;
        [list addObject:e];
    }
    if (list.count == 0) return nil;

    // 钳制基准：优先 iOS 17 分组；否则取 ≤17 里 major 最大的非空分组
    VPEntry *base = nil;
    for (VPEntry *e in list) {
        if (e.major == 17 && e.rows.count > 0) { base = e; break; }
    }
    if (base == nil) {
        for (VPEntry *e in list) {
            if (e.major <= 17 && e.major >= 13 && e.rows.count > 0) {
                if (base == nil || e.major > base.major) base = e;
            }
        }
    }
    NSArray *baseRows = base ? base.rows : nil;

    for (VPEntry *e in list) {
        if (e.major >= 18 && baseRows.count > 0) {
            e.clamped = YES;
            e.mapRows = baseRows;
        } else {
            e.clamped = NO;
        }
    }

    [list sortUsingComparator:^NSComparisonResult(VPEntry *a, VPEntry *b) {
        if (a.major > b.major) return NSOrderedAscending;   // 大版本在前（27 在最顶）
        if (a.major < b.major) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return list;
}

// 日志：只在分组结构变化时打一次，避免每次 reload 刷屏
static void vp_log_snapshot(NSArray *list) {
    static char last[1024];
    char buf[1024];
    buf[0] = '\0';
    for (VPEntry *e in list) {
        char seg[96];
        snprintf(seg, sizeof(seg), "%s%s[%lu%s]",
                 buf[0] ? "," : "",
                 [e.label UTF8String] ?: "?",
                 (unsigned long)e.rows.count,
                 e.clamped ? ">17" : "");
        strncat(buf, seg, sizeof(buf) - strlen(buf) - 1);
    }
    if (strcmp(buf, last) == 0) return;
    strncpy(last, buf, sizeof(last) - 1);
    last[sizeof(last) - 1] = '\0';
    vp_log("sections: %s", buf);
}

// ---------------------------------------------------------------- hooks

static void (*vp_orig_viewDidLoad)(id, SEL);
static NSInteger (*vp_orig_numSections)(id, SEL, id);
static NSInteger (*vp_orig_numRows)(id, SEL, id, NSInteger);
static id (*vp_orig_title)(id, SEL, id, NSInteger);
static id (*vp_orig_cell)(id, SEL, id, id);
static void (*vp_orig_didSelect)(id, SEL, id, id);

static void vp_viewDidLoad(id self, SEL _cmd) {
    if (vp_orig_viewDidLoad) vp_orig_viewDidLoad(self, _cmd);
}

// 原始 _groups 概览（所有分组，不过滤），只在变化时打日志
static void vp_log_raw_groups(id vc) {
    id groupsObj = vp_ivar_obj(vc, VP_OFF_GROUPS);
    if (![groupsObj isKindOfClass:[NSArray class]]) return;
    NSArray *groups = (NSArray *)groupsObj;
    char buf[1024];
    int pos = snprintf(buf, sizeof(buf), "raw groups n=%lu:", (unsigned long)groups.count);
    for (id g in groups) {
        if (pos >= (int)sizeof(buf) - 96) break;
        NSString *lab = vp_str_of(g, VP_SEL_LABEL);
        id rowsObj = vp_call_obj(g, VP_SEL_ROWS);
        NSUInteger rc = [rowsObj isKindOfClass:[NSArray class]] ? [(NSArray *)rowsObj count] : 0;
        pos += snprintf(buf + pos, sizeof(buf) - pos, " {%s:%lu}",
                        lab ? ([lab UTF8String] ?: "?") : "nil", (unsigned long)rc);
    }
    static char last[1024];
    if (strcmp(buf, last) == 0) return;
    strncpy(last, buf, sizeof(last) - 1);
    last[sizeof(last) - 1] = '\0';
    vp_log("%s", buf);
}

// 一次性 dump 原版分组对象内部结构：label/key/rows + 5 条并行数组的实际值，
// 用于确定如何合成 iOS 14..27 分组（BnaEM...: 会按版本串在这些数组里取 build/webkit 等）。
static void vp_dump_group_list(NSArray *groups, const char *tag, int fullGroups) {
    const char *arrSels[5] = { VP_SEL_ARR_UW, VP_SEL_ARR_US, VP_SEL_ARR_UV, VP_SEL_ARR_VC, VP_SEL_ARR_UM };
    int gidx = 0;
    for (id g in groups) {
        vp_log("%s group[%d] class=%s", tag, gidx, object_getClassName(g) ?: "?");
        vp_log("  label=%s key=%s", [vp_str_of(g, VP_SEL_LABEL) UTF8String] ?: "(nil)",
               [vp_str_of(g, VP_SEL_KEY) UTF8String] ?: "(nil)");
        id rowsObj = vp_call_obj(g, VP_SEL_ROWS);
        NSArray *rows = [rowsObj isKindOfClass:[NSArray class]] ? (NSArray *)rowsObj : nil;
        int gn = 0;
        for (int a = 0; a < 5; a++) {
            id ar = vp_call_obj(g, arrSels[a]);
            NSArray *arr = [ar isKindOfClass:[NSArray class]] ? (NSArray *)ar : nil;
            vp_log("  arr[%d] class=%s n=%lu", a, ar ? object_getClassName(ar) : "nil",
                   (unsigned long)(arr ? arr.count : 0));
            if (arr) gn = (int)arr.count;
        }
        long nr = (long)rows.count;
        vp_log("  rows n=%ld arrN=%d", nr, gn);
        long lim = (gidx < fullGroups) ? nr : (nr > 0 ? 1 : 0);
        for (long i = 0; i < lim; i++) {
            char line[1400];
            int p = snprintf(line, sizeof(line), "  row[%ld] o=%s r=%s", i,
                             [rows[i] isKindOfClass:[NSString class]] ? [[rows[i] description] UTF8String] : object_getClassName(rows[i]),
                             [[rows[i] description] UTF8String] ?: "?");
            for (int a = 0; a < 5; a++) {
                id ar = vp_call_obj(g, arrSels[a]);
                NSArray *arr = [ar isKindOfClass:[NSArray class]] ? (NSArray *)ar : nil;
                NSString *v = (arr && i < (long)arr.count) ? [arr[i] description] : nil;
                p += snprintf(line + p, sizeof(line) - p, " |%d=%s", a, v ? [v UTF8String] : "-");
            }
            vp_log("%s", line);
        }
        gidx++;
    }
}

static void vp_dump_groups(id vc) {
    static int done = 0;
    if (done) return;
    id groupsObj = vp_ivar_obj(vc, VP_OFF_GROUPS);
    if (![groupsObj isKindOfClass:[NSArray class]]) return;
    NSArray *groups = (NSArray *)groupsObj;
    if (groups.count == 0) return;
    done = 1;
    vp_log("DUMP _groups n=%lu", (unsigned long)groups.count);
    vp_dump_group_list(groups, "DUMP", 2);
}

// 直接调用 +[gYCnMNGZ ZbRBQUYRL]（BnaEM...: 查表用的目录）并 dump，不依赖 UI
static void vp_dump_catalog(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    Class c = objc_getClass("gYCnMNGZtUPLhkOEwpMnppksRbNZTpyhdfbtDSCl");
    if (c == NULL) { vp_log("catalog: class missing"); return; }
    SEL sel = NSSelectorFromString(@"ZbRBQUYRLqrpbPnJWXpbeTYnqKJReATFKjQBUiMM");
    if (![c respondsToSelector:sel]) { vp_log("catalog: selector missing"); return; }
    @try {
        id arr = ((id (*)(id, SEL))objc_msgSend)((id)c, sel);
        vp_log("catalog arr=%p class=%s", arr, arr ? object_getClassName(arr) : "nil");
        if ([arr isKindOfClass:[NSArray class]]) {
            NSArray *a = (NSArray *)arr;
            vp_log("catalog n=%lu", (unsigned long)a.count);
            vp_dump_group_list(a, "CAT", 1);
        }
    } @catch (NSException *e) {
        vp_log("catalog exception: %s", [[e description] UTF8String] ?: "?");
    }
}

static void *vp_catalog_thread(void *arg) {
    (void)arg;
    sleep(6);
    vp_dump_catalog();
    return NULL;
}

static NSInteger vp_numSections(id self, SEL _cmd, id tv) {
    @try {
        vp_log_raw_groups(self);
        vp_dump_groups(self);
        NSArray *list = vp_entries(self);
        if (list != nil) {
            vp_log_snapshot(list);
            return (NSInteger)list.count;
        }
    } @catch (NSException *e) {
        vp_log("exception(numSections): %s", [[e description] UTF8String] ?: "?");
    }
    if (vp_orig_numSections) return vp_orig_numSections(self, _cmd, tv);
    return 0;
}

static NSInteger vp_numRows(id self, SEL _cmd, id tv, NSInteger section) {
    @try {
        NSArray *list = vp_entries(self);
        if (list != nil && section >= 0 && section < (NSInteger)list.count) {
            VPEntry *e = list[(NSUInteger)section];
            return (NSInteger)e.rows.count;
        }
    } @catch (NSException *e) {
        vp_log("exception(numRows): %s", [[e description] UTF8String] ?: "?");
    }
    if (vp_orig_numRows) return vp_orig_numRows(self, _cmd, tv, section);
    return 0;
}

static id vp_title(id self, SEL _cmd, id tv, NSInteger section) {
    @try {
        NSArray *list = vp_entries(self);
        if (list != nil && section >= 0 && section < (NSInteger)list.count) {
            VPEntry *e = list[(NSUInteger)section];
            return e.label;
        }
    } @catch (NSException *e) {
        vp_log("exception(title): %s", [[e description] UTF8String] ?: "?");
    }
    if (vp_orig_title) return vp_orig_title(self, _cmd, tv, section);
    return nil;
}

static id vp_cell(id self, SEL _cmd, id tvObj, id indexPathObj) {
    @try {
        NSArray *list = vp_entries(self);
        if (list != nil && [tvObj isKindOfClass:[UITableView class]] && [indexPathObj isKindOfClass:[NSIndexPath class]]) {
            UITableView *tv = (UITableView *)tvObj;
            NSIndexPath *ip = (NSIndexPath *)indexPathObj;
            NSInteger section = [ip section];
            NSInteger row = [ip row];
            if (section >= 0 && section < (NSInteger)list.count) {
                VPEntry *e = list[(NSUInteger)section];
                if (row >= 0 && row < (NSInteger)e.rows.count) {
                    id dispObj = e.rows[(NSUInteger)row];
                    NSString *disp = [dispObj isKindOfClass:[NSString class]] ? (NSString *)dispObj : [dispObj description];

                    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@VP_CELL_ID];
                    if (cell == nil) {
                        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                      reuseIdentifier:@VP_CELL_ID];
                    }
                    cell.textLabel.text = disp;
                    NSString *cur = vp_ivar_obj(self, VP_OFF_NAME);
                    BOOL checked = ([cur isKindOfClass:[NSString class]] && disp != nil && [disp isEqualToString:cur]);
                    cell.accessoryType = checked ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
                    return cell;
                }
            }
        }
    } @catch (NSException *e) {
        vp_log("exception(cell): %s", [[e description] UTF8String] ?: "?");
    }
    if (vp_orig_cell) return vp_orig_cell(self, _cmd, tvObj, indexPathObj);
    return nil;
}

static void vp_didSelect(id self, SEL _cmd, id tvObj, id indexPathObj) {
    @try {
        // 多选模式走原实现（版本页是单选，这里只是保险）
        if (vp_ivar_bool(self, VP_OFF_MULTI)) {
            if (vp_orig_didSelect) vp_orig_didSelect(self, _cmd, tvObj, indexPathObj);
            return;
        }
        NSArray *list = vp_entries(self);
        if (list != nil && [tvObj isKindOfClass:[UITableView class]] && [indexPathObj isKindOfClass:[NSIndexPath class]]) {
            UITableView *tv = (UITableView *)tvObj;
            NSIndexPath *ip = (NSIndexPath *)indexPathObj;
            NSInteger section = [ip section];
            NSInteger row = [ip row];
            if (section >= 0 && section < (NSInteger)list.count) {
                VPEntry *e = list[(NSUInteger)section];
                if (row >= 0 && row < (NSInteger)e.rows.count) {
                    id dispObj = e.rows[(NSUInteger)row];
                    NSString *disp = [dispObj isKindOfClass:[NSString class]] ? (NSString *)dispObj : [dispObj description];
                    id value = disp;
                    if (e.clamped && e.mapRows.count > 0) {
                        value = e.mapRows[(NSUInteger)row % e.mapRows.count];
                    }
                    vp_log("select label=%s row=%ld display=%s -> value=%s (clamped=%d)",
                           [e.label UTF8String] ?: "?", (long)row,
                           [disp UTF8String] ?: "?", [[value description] UTF8String] ?: "?",
                           e.clamped ? 1 : 0);

                    id blk = vp_ivar_obj(self, VP_OFF_BLOCK);
                    if (blk != nil) {
                        // block 布局: isa(0x0) flags(0x8) reserved(0xc) invoke(0x10)
                        void *raw = (__bridge void *)blk;
                        void *invoke = *(void **)((char *)raw + 0x10);
                        if (invoke != NULL) {
                            ((void (*)(void *, NSInteger, NSInteger, id))invoke)(raw, section, row, value);
                        }
                    }
                    [tv reloadData];
                    id nav = [(id)self navigationController];
                    [nav popViewControllerAnimated:YES];
                    return;
                }
            }
        }
    } @catch (NSException *e) {
        vp_log("exception(didSelect): %s", [[e description] UTF8String] ?: "?");
    }
    if (vp_orig_didSelect) vp_orig_didSelect(self, _cmd, tvObj, indexPathObj);
}

// ---------------------------------------------------------------- 反篡改扫描绕过
//
// 实测（2026-12-19，iPad）：点「随机参数」开关会崩在 -[IFMagicMainVC magicSettingValueChange:]
// +0x8e8（yoy+0xc16dc，读 0x28 的空指针）。原因是该函数末尾做了越狱/调试检测：
// 遍历 dyld 镜像，排除主程序和 bundlePath 后，只要镜像路径含
//   "/Applications/"、"libcycript.dylib"、"/Library/MobileSubstrate/DynamicLibraries"
// 就跳进一个故意解引用空指针的陷阱块。iPad 是 Dopamine rootless，
// YOY.app 路径是 .../procursus/Applications/YOY.app/（还带 ACLIENT.dylib），
// 必然命中 "/Applications/" → 必崩。
// 对来自 YOY 主程序的 dyld_image_count 返回 0（循环直接结束），其它调用原样返回。
static unsigned int (*vp_orig_dyld_image_count)(void);

static unsigned int vp_dyld_image_count(void) {
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    uintptr_t base = axj_main_base();
    if (base != 0 && ra >= base && ra < base + 0x600000) {
        static int logged = 0;
        if (logged < 12) { logged++; vp_log("dyld_image_count bypass yoy+%lx -> 0", (unsigned long)(ra - base)); }
        return 0;
    }
    return vp_orig_dyld_image_count ? vp_orig_dyld_image_count() : 0;
}

static const char *(*vp_orig_dyld_get_image_name)(unsigned int);

static const char *vp_dyld_get_image_name(unsigned int idx) {
    const char *nm = vp_orig_dyld_get_image_name ? vp_orig_dyld_get_image_name(idx) : NULL;
    if (nm == NULL) return nm;
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    uintptr_t base = axj_main_base();
    if (base != 0 && ra >= base && ra < base + 0x600000) {
        if (strstr(nm, "/Applications/") != NULL ||
            strstr(nm, "libcycript.dylib") != NULL ||
            strstr(nm, "/Library/MobileSubstrate/DynamicLibraries") != NULL) {
            static int logged = 0;
            if (logged < 5) { logged++; vp_log("image masked idx=%u %s", idx, nm); }
            return "/usr/lib/system/libdyld.dylib";
        }
    }
    return nm;
}

static void vp_log_images(void) {
    uint32_t n = _dyld_image_count();
    vp_log("dyld images n=%u", n);
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm != NULL) vp_log("  img[%u] %s", i, nm);
    }
}

// 诊断：点开关后进程无声消失（无 SIG 日志、无 .ips），怀疑是 App 主动 exit/kill。
static void (*vp_orig_exit)(int);
static void vp_exit(int code) {
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    uintptr_t base = axj_main_base();
    vp_log("EXIT called code=%d yoy+%lx", code, (base && ra >= base && ra < base + 0x600000) ? (unsigned long)(ra - base) : 0UL);
    if (vp_orig_exit) vp_orig_exit(code);
}
static void (*vp_orig__exit)(int);
static void vp__exit(int code) {
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    uintptr_t base = axj_main_base();
    vp_log("_EXIT called code=%d yoy+%lx", code, (base && ra >= base && ra < base + 0x600000) ? (unsigned long)(ra - base) : 0UL);
    if (vp_orig__exit) vp_orig__exit(code);
}
static int (*vp_orig_kill)(int, int);
static int vp_kill(int pid, int sig) {
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    uintptr_t base = axj_main_base();
    vp_log("KILL called pid=%d sig=%d yoy+%lx", pid, sig, (base && ra >= base && ra < base + 0x600000) ? (unsigned long)(ra - base) : 0UL);
    return vp_orig_kill ? vp_orig_kill(pid, sig) : -1;
}
static void (*vp_orig_msvc)(id, SEL, id);
static void vp_msvc(id self, SEL _cmd, id sender) {
    vp_log("msvc enter sender=%p cls=%s", sender, sender ? object_getClassName(sender) : "-");
    if (vp_orig_msvc) vp_orig_msvc(self, _cmd, sender);
    vp_log("msvc exit");
}

// ---------------------------------------------------------------- 版本列表接口接管
//
// viewDidLoad 会调用 YOY+0x928e8(type=2, block)，向服务器请求版本列表（cmd "dpicq"），
// 服务器返回 {"s":0,"h":..,"oids":"逗号分隔版本码","sids":"逗号分隔分组码"}，
// 0x928e8 再把 (oids, sids) 两个 NSString 交给 block；block 负责拆分并填充 _groups。
// iPad 上账号未激活，接口拿不到数据 → _groups 永远为空（16:10 实测 headers 无内容）。
// 这里直接接管 0x928e8：不联网，把从正常设备（11 Pro Max）抓到的真实 oids/sids
// 变成 NSString 交给原 block，让原版建组逻辑照常跑，后续 verpick/verorder 才能工作。
#define VP_OFF_VERFETCH 0x928e8u

static const char *kVPVerOids =
    "1325,1323,1321,1319,1317,1315,1313,1311,1309,1307,1305,1303,1301,1300,"
    "1231,1229,1227,1225,1223,1221,1219,1217,1215,1213,1211,1209,1207,1205,1203,1201,1200,"
    "1129,1127,1125,1123,1121,1119,1117,1115,1113,1111,1109,1107,1105,1103,1101,1100,"
    "1021,1019,1017,1015,1013,1011,1009,1007,1005,1003,1001,1000,"
    "921,919,917,915,913,911,909,907,905,903,901,900,"
    "819,817,815,813,811,809,807,805,803,801,800,"
    "717,715,713,711,709,707,705,703,701,700,"
    "617,615,613,611,609,607,605,603,601,600";
static const char *kVPVerSids =
    "1005,1003,921,1001,1000,919,911,917,915,913,909,907,"
    "1105,1103,1101,1019,1100,1021,1017,1015,1011,1009,1007,1013,"
    "1129,1127,1121,1119,1125,1123,1117,1115,1113,1109,1111,1107";

static void (*vp_orig_verfetch)(int, void *);

static void vp_verfetch(int type, void *block) {
    if (block == NULL) {
        if (vp_orig_verfetch) vp_orig_verfetch(type, block);
        return;
    }
    void *invoke = *(void **)((char *)block + 0x10);
    NSString *oids = [NSString stringWithUTF8String:kVPVerOids];
    NSString *sids = [NSString stringWithUTF8String:kVPVerSids];
    vp_log("verfetch hook type=%d block=%p invoke=%p oids=%lu sids=%lu",
           type, block, invoke,
           (unsigned long)oids.length, (unsigned long)sids.length);
    if (invoke == NULL) return;
    @try {
        void (*fn)(void *, __unsafe_unretained id, __unsafe_unretained id) =
            (void (*)(void *, __unsafe_unretained id, __unsafe_unretained id))invoke;
        fn(block, oids, sids);
        vp_log("verfetch block returned");
    } @catch (NSException *e) {
        vp_log("exception(verfetch): %s", [[e description] UTF8String] ?: "?");
    }
}

__attribute__((constructor)) static void vp_init(void) {
    @autoreleasepool {
        Class c = objc_getClass("IFIOSVersionSelector");
        if (c == NULL) return;   // 不是 YOY 进程（如 DHPDaemon）
        if (!vp_offsets_ok()) {
            vp_log("offsets invalid (block=%d name=%d prod=%d multi=%d groups=%d) -> skip",
                   (int)vp_slot(VP_OFF_BLOCK), (int)vp_slot(VP_OFF_NAME), (int)vp_slot(VP_OFF_PROD),
                   (int)vp_slot(VP_OFF_MULTI), (int)vp_slot(VP_OFF_GROUPS));
            return;
        }

        Method m;
        m = class_getInstanceMethod(c, sel_registerName("viewDidLoad"));
        if (m) { vp_orig_viewDidLoad = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)vp_viewDidLoad); }

        m = class_getInstanceMethod(c, sel_registerName("numberOfSectionsInTableView:"));
        if (m) { vp_orig_numSections = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)vp_numSections); }

        m = class_getInstanceMethod(c, sel_registerName("tableView:numberOfRowsInSection:"));
        if (m) { vp_orig_numRows = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)vp_numRows); }

        m = class_getInstanceMethod(c, sel_registerName("tableView:titleForHeaderInSection:"));
        if (m) { vp_orig_title = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)vp_title); }

        m = class_getInstanceMethod(c, sel_registerName("tableView:cellForRowAtIndexPath:"));
        if (m) { vp_orig_cell = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)vp_cell); }

        m = class_getInstanceMethod(c, sel_registerName("tableView:didSelectRowAtIndexPath:"));
        if (m) { vp_orig_didSelect = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)vp_didSelect); }

        // 反篡改扫描绕过：dyld_image_count 对 YOY 调用返回 0
        // 注意：C 头文件里声明的名字是 _dyld_image_count（带前导下划线），
        // dlsym 必须用 "_dyld_image_count"；1.5.4 首次误用 "dyld_image_count" 没找到。
        void *dic = dlsym(RTLD_DEFAULT, "_dyld_image_count");
        if (dic == NULL) dic = dlsym(RTLD_DEFAULT, "dyld_image_count");
        if (dic != NULL) {
            MSHookFunction(dic, (void *)vp_dyld_image_count, (void **)&vp_orig_dyld_image_count);
            vp_log("_dyld_image_count hooked at %p", dic);
        } else {
            vp_log("_dyld_image_count NOT found");
        }
        // 兜底：若还有别处直接用 _dyld_get_image_name 遍历，把敏感路径改名成主程序路径
        void *din = dlsym(RTLD_DEFAULT, "_dyld_get_image_name");
        if (din != NULL) {
            MSHookFunction(din, (void *)vp_dyld_get_image_name, (void **)&vp_orig_dyld_get_image_name);
            vp_log("_dyld_get_image_name hooked at %p", din);
        } else {
            vp_log("_dyld_get_image_name NOT found");
        }
        vp_log_images();
        pthread_t catth;
        if (pthread_create(&catth, NULL, vp_catalog_thread, NULL) == 0) pthread_detach(catth);

        // 诊断：hook exit/_exit/kill + 包一层 magicSettingValueChange:
        void *fex = dlsym(RTLD_DEFAULT, "exit");
        if (fex) { MSHookFunction(fex, (void *)vp_exit, (void **)&vp_orig_exit); vp_log("exit hooked"); }
        void *fex2 = dlsym(RTLD_DEFAULT, "_exit");
        if (fex2) { MSHookFunction(fex2, (void *)vp__exit, (void **)&vp_orig__exit); vp_log("_exit hooked"); }
        void *fkl = dlsym(RTLD_DEFAULT, "kill");
        if (fkl) { MSHookFunction(fkl, (void *)vp_kill, (void **)&vp_orig_kill); vp_log("kill hooked"); }
        Class mc = objc_getClass("IFMagicMainVC");
        if (mc != NULL) {
            Method mm = class_getInstanceMethod(mc, sel_registerName("magicSettingValueChange:"));
            if (mm) {
                vp_orig_msvc = (void *)method_getImplementation(mm);
                method_setImplementation(mm, (IMP)vp_msvc);
                vp_log("msvc hooked at %p", vp_orig_msvc);
            }
        }

        // 版本列表接口接管（先校验首指令 sub sp,sp,#0x80 = 0xd10203ff，版本不符不动）
        uintptr_t base = axj_main_base();
        uint32_t firstInsn = (base != 0) ? *(uint32_t *)(base + VP_OFF_VERFETCH) : 0;
        if (firstInsn == 0xd10203ffu) {
            MSHookFunction((void *)(base + VP_OFF_VERFETCH), (void *)vp_verfetch, (void **)&vp_orig_verfetch);
            vp_log("verfetch hooked at %p (first=%08x)", (void *)(base + VP_OFF_VERFETCH), firstInsn);
        } else {
            vp_log("verfetch NOT hooked: first=%08x base=%p", firstInsn, (void *)base);
        }

        vp_log("verpick installed (group off=%d block off=%d name off=%d) hooks: vd=%d ns=%d nr=%d tt=%d cc=%d ds=%d",
               (int)vp_slot(VP_OFF_GROUPS), (int)vp_slot(VP_OFF_BLOCK), (int)vp_slot(VP_OFF_NAME),
               vp_orig_viewDidLoad != NULL, vp_orig_numSections != NULL, vp_orig_numRows != NULL,
               vp_orig_title != NULL, vp_orig_cell != NULL, vp_orig_didSelect != NULL);
    }
}
