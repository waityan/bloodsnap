// bsocr shim: thin Objective-C bridge to Apple Vision.
// Recognition parameters replicate OCRSnap v1.0.2 (da1a2f2) exactly:
//   VNRecognizeTextRequest revision 2, accurate, languages [zh-Hans, en-US],
//   usesLanguageCorrection=YES, automaticallyDetectsLanguage=NO,
//   multi-scale vote 1.0/1.4/2.0 (+2.8 when image height <= 20px),
//   per-line majority vote (ties -> earliest scale, i.e. original first),
//   full-width symbol normalization + trailing-space/blank-line cleanup.
// Status codes: 0 ok, 1 invalid image, 2 vision error, 3 output buffer too small.
#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <sys/select.h>
#include <signal.h>
#include "bs_i18n.h"
#include "annotate.h"

extern void bs_app_toast(const uint8_t *utf8, size_t len);
extern void bs_app_log(const uint8_t *utf8, size_t len);
extern void bs_app_set_ocr_busy(bool busy);
static void bsocr_log(NSString *msg){const char *c=msg.UTF8String;bs_app_log((const uint8_t*)c,strlen(c));}

/* 引擎坏死自愈（2026-12-31 实证）：长运行进程内 Vision 自 04:47 起
   恒报错（keepwarm 125 次全 rc=2、真实 OCR status=2），重启进程
   即恢复（13:50 重启 keepwarm rc=0）。旧版 NSError 详情没记，
   根因只能定位到进程内状态坏死（疑睡眠唤醒/编译缓存回收后
   Vision 连接未恢复）。对策三层：①错误详情全记日志；
   ②降级参数重试（默认 revision/自动语言/快速模式）；
   ③仍失败判定引擎坏死 -> 保存待识别图 + 自重启（10 分钟冷却
   防循环），重启后自动补识别复制。 */
static NSString *g_bsocr_last_error = nil;
static int g_bsocr_consecutive_failures = 0;
static BOOL g_bsocr_restart_scheduled = NO;
extern bool bs_app_capture_active(void);
static int bsocr_warm_via_host(void);
static void bsocr_host_kill(NSString *reason);
static NSLock *g_bsocr_host_lock_fwd(void);
static NSString *bsocr_support_dir(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodSnap"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
void bsocr_last_error_text(char *buf, size_t cap) {
    snprintf(buf, cap, "%s",
             g_bsocr_last_error ? g_bsocr_last_error.UTF8String : "");
}
int bsocr_restart_scheduled(void) { return g_bsocr_restart_scheduled ? 1 : 0; }
static BOOL bsocr_restart_cooldown_ok(void) {
    NSString *stamp = [bsocr_support_dir()
        stringByAppendingPathComponent:@"ocr-restart-stamp"];
    NSDictionary *attrs = [[NSFileManager defaultManager]
        attributesOfItemAtPath:stamp error:nil];
    NSDate *mtime = attrs[NSFileModificationDate];
    if (mtime && -[mtime timeIntervalSinceNow] < 600) return NO;
    return YES;
}
static void bsocr_schedule_self_restart(NSString *reason) {
    if (g_bsocr_restart_scheduled) return;
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    if (![bundle hasSuffix:@".app"]) {
        bsocr_log([NSString stringWithFormat:
            @"ocr engine dead (%@) but not running from .app, "
            @"no self-restart", reason]);
        return;
    }
    if (!bsocr_restart_cooldown_ok()) {
        bsocr_log([NSString stringWithFormat:
            @"ocr engine dead (%@) but restart cooldown (<10min), "
            @"skip self-restart", reason]);
        return;
    }
    g_bsocr_restart_scheduled = YES;
    NSString *stamp = [bsocr_support_dir()
        stringByAppendingPathComponent:@"ocr-restart-stamp"];
    [[NSDate date].description writeToFile:stamp atomically:YES
        encoding:NSUTF8StringEncoding error:nil];
    bsocr_log([NSString stringWithFormat:
        @"ocr engine dead (%@), self-restart in 1.5s bundle=%@",
        reason, bundle]);
    dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSTask *task = [[NSTask alloc] init];
            task.launchPath = @"/bin/sh";
            task.arguments = @[@"-c",
                @"sleep 0.8; /usr/bin/open \"$1\"",
                @"bloodsnap-ocr-restart", bundle];
            [task launch];
            bsocr_log(@"ocr self-restart: relaunch scheduled, exiting");
            exit(0);
        });
    });
}

static CGImageRef bsocr_resized(CGImageRef image, double factor) {
    size_t w = (size_t)llround((double)CGImageGetWidth(image) * factor);
    size_t h = (size_t)llround((double)CGImageGetHeight(image) * factor);
    if (w == 0 || h == 0 || w >= 20000 || h >= 20000) return NULL;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out;
}


/* 识别语言可配（同步 OCRSnap ocrLanguages 习惯）：config.json
   ocr_languages 字符串 "zh-Hans,ja-JP,en-US" 或数组；含 zh-Hans
   时提到首位并去重（中文优先防脏值降级）。默认 zh-Hans,en-US。
   改语言配置会触发 Vision 新编译，保温与真实请求同走此函数。 */
static NSArray<NSString *> *bsocr_languages(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodSnap/config.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    id v = nil;
    if (data) {
        NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data
            options:0 error:nil];
        if ([d isKindOfClass:[NSDictionary class]]) v = d[@"ocr_languages"];
    }
    NSMutableArray<NSString *> *langs = [NSMutableArray array];
    if ([v isKindOfClass:[NSString class]]) {
        for (NSString *part in [(NSString *)v componentsSeparatedByString:@","]) {
            NSString *t = [part stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceCharacterSet]];
            if (t.length && ![langs containsObject:t]) [langs addObject:t];
        }
    } else if ([v isKindOfClass:[NSArray class]]) {
        for (id part in (NSArray *)v)
            if ([part isKindOfClass:[NSString class]] &&
                [(NSString *)part length] &&
                ![langs containsObject:part]) [langs addObject:part];
    }
    if (langs.count == 0) return @[@"zh-Hans", @"en-US"];
    if ([langs containsObject:@"zh-Hans"]) {
        [langs removeObject:@"zh-Hans"];
        [langs insertObject:@"zh-Hans" atIndex:0];
    }
    return langs;
}
static BOOL bsocr_config_bool(NSString *key, BOOL dflt) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodSnap/config.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return dflt;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data
        options:0 error:nil];
    id v = [d isKindOfClass:[NSDictionary class]] ? d[key] : nil;
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : dflt;
}
static double bsocr_config_double(NSString *key, double dflt) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodSnap/config.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return dflt;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data
        options:0 error:nil];
    id v = [d isKindOfClass:[NSDictionary class]] ? d[key] : nil;
    return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : dflt;
}

/* 引擎状态（同步 OCRSnap 菜单：热/上次预热/上次识别耗时字数） */
static NSDate *g_bsocr_last_warm = nil;
static double g_bsocr_last_warm_ms = 0;
static double g_bsocr_last_ms = 0;
static long g_bsocr_last_chars = 0;
static BOOL g_bsocr_warming = NO;

static NSString *bsocr_icon_filter(NSString *line, double conf);
static NSString *bsocr_recognize_variant(CGImageRef image, double *avgConf,
                                         int variant);
// One scale. Returns text (possibly empty) or nil on vision error.
static NSString *bsocr_recognize_single(CGImageRef image, double *avgConf) {
    return bsocr_recognize_variant(image, avgConf, 0);
}
/* variant: 0 主参数(rev2/配置语言/accurate) 1 默认 revision+自动
   语言 2 快速模式。主参数 Vision 报错时降级重试，任一成功即用。 */
static NSString *bsocr_recognize_variant(CGImageRef image, double *avgConf,
                                         int variant) {
    VNRecognizeTextRequest *request = getenv("BSOCR_COMPLETION")
        ? [[VNRecognizeTextRequest alloc] initWithCompletionHandler:
              ^(VNRequest *req, NSError *err) {}]
        : [[VNRecognizeTextRequest alloc] init];
    if (variant == 2) {
        request.recognitionLevel = VNRequestTextRecognitionLevelFast;
        request.recognitionLanguages = bsocr_languages();
        request.usesLanguageCorrection = YES;
        request.automaticallyDetectsLanguage = NO;
    } else if (variant == 1) {
        /* 默认 revision + 配置语言（自动语言实测会误判语种出乱码，不用） */
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.recognitionLanguages = bsocr_languages();
        request.automaticallyDetectsLanguage = NO;
        request.usesLanguageCorrection = YES;
    } else {
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.recognitionLanguages = bsocr_languages();
        request.usesLanguageCorrection = YES;
        request.automaticallyDetectsLanguage = NO;
        request.revision = getenv("BSOCR_SIMULATE_VISION_ERROR")
            ? 999 : 2;
    }
    VNImageRequestHandler *handler =
        [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    NSError *error = nil;
    BOOL ok = [handler performRequests:@[request] error:&error];
    if (!ok || error) {
        NSString *desc = error ? error.localizedDescription : @"no error object";
        g_bsocr_last_error = [NSString stringWithFormat:
            @"%@ %ld %@", error.domain ?: @"Vision",
            (long)error.code, desc];
        bsocr_log([NSString stringWithFormat:
            @"ocr vision error variant=%d image=%zux%zu domain=%@ "
            @"code=%ld desc=%@",
            variant, CGImageGetWidth(image), CGImageGetHeight(image),
            error.domain ?: @"(null)", (long)error.code, desc]);
        return nil;
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    double confSum = 0;
    for (VNRecognizedTextObservation *obs in request.results) {
        VNRecognizedText *candidate = [obs topCandidates:1].firstObject;
        if (!candidate) continue;
        NSString *keptLine = bsocr_icon_filter(candidate.string,
                                               candidate.confidence);
        if (!keptLine) continue;
        [lines addObject:keptLine];
        confSum += candidate.confidence;
    }
    if (avgConf) *avgConf = request.results.count ? confSum / request.results.count : 0;
    return [lines componentsJoinedByString:@"\n"];
}


/* 图标/装饰字形过滤（2026-12-30 推文样本）：Vision 把转发/点赞/
   分享/翻译/认证图标读成孤立字形（く/心/♥/G/•••），置信度
   0.3-0.5，真文字多为 1.0。观测层：低置信短行只保留其中的
   计数数字（セマ15/C15/包15 -> 15，♥137 -> 137），无数字则
   丢弃；低置信长行可能是真低清文字，保留。文本层归一化再
   兜底（置信度偶达 1.0 的图标行）。 */
static NSString *bsocr_icon_filter(NSString *line, double conf) {
    NSString *t = [line stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    if (conf > 0.5 || t.length == 0 || t.length > 8) return line;
    NSRegularExpression *digits = [NSRegularExpression
        regularExpressionWithPattern:@"\\d[\\d,]*\\s*[KkMm万亿]?"
        options:0 error:nil];
    NSTextCheckingResult *m = [digits firstMatchInString:t options:0
        range:NSMakeRange(0, t.length)];
    if (m && m.range.location > 0 &&
        m.range.location + m.range.length >= t.length - 1)
        return [t substringWithRange:m.range];
    if (!m) return nil; /* 纯图标字形行 */
    return line;
}

static BOOL bsocr_is_cjk(unichar c) {
    return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF);
}
static BOOL bsocr_is_ascii_alnum(unichar c) {
    return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
           (c >= 'a' && c <= 'z');
}
/* 中英数字空格归一（盘古之白）：CJK 与 ASCII 字母/数字之间统一
   加空格；日期时间单位（年月日时分秒号）与数字之间不加，
   @handle/URL/16GB 内部不动。 */
static NSString *bsocr_pangu(NSString *line) {
    NSMutableString *out = [NSMutableString stringWithCapacity:line.length + 8];
    NSUInteger n = line.length;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [line characterAtIndex:i];
        if (i > 0 && c != ' ') {
            unichar p = [line characterAtIndex:i - 1];
            BOOL need = NO;
            if (bsocr_is_cjk(p) && bsocr_is_ascii_alnum(c) &&
                !(c >= '0' && c <= '9' &&
                  [@"年月日时分秒" rangeOfString:
                      [line substringWithRange:NSMakeRange(i - 1, 1)]].location
                      != NSNotFound))
                need = YES;
            if (bsocr_is_cjk(p) &&
                (c == 0x2303 || c == 0x2325 ||
                 c == 0x21E7 || c == 0x2318))
                need = YES;
            if (bsocr_is_ascii_alnum(p) && bsocr_is_cjk(c) &&
                !(p >= '0' && p <= '9' &&
                  [@"年月日时分秒" rangeOfString:
                      [line substringWithRange:NSMakeRange(i, 1)]].location
                      != NSNotFound))
                need = YES;
            if (need) [out appendString:@" "];
        }
        [out appendFormat:@"%C", c];
    }
    return out;
}


/* 快捷键修饰键符号误读归一（2026-12-31 样本 ^gO 应为 ⌃⌘O）：
   Vision 读 ⌃ 多成 ^、⌘ 多成 g/9、⇧ 多成 ↑、⌥ 多成 ⎇。
   只在快捷键语境映射防误伤普通文本：修饰符串（至少一个强符号
   ^/↑/⎇/真字形，g/9 只在串内算 ⌘）+ 单个主键（A-Z0-9/F1-F12），
   前后不得粘 ASCII 字母数字；串长>=2 无条件修，单 ^ 串须行内
   有按/快捷键/热键/键位语境才修（防 ^2 数学式）。 */
static BOOL bsocr_is_modifier_glyph(unichar c) {
    return c == 0x2303 || c == 0x2325 || c == 0x21E7 || c == 0x2318;
}
static unichar bsocr_modifier_map(unichar c) {
    switch (c) {
        case '^': return 0x2303; /* ⌃ */
        case 0x2191: return 0x21E7; /* ↑ -> ⇧ */
        case 0x2387: return 0x2325; /* ⎇ -> ⌥ */
        case 'g': case '9': return 0x2318; /* ⌘ */
        default: return c;
    }
}
static BOOL bsocr_is_strong_modifier(unichar c) {
    return c == '^' || c == 0x2191 || c == 0x2387 ||
           bsocr_is_modifier_glyph(c);
}
static NSString *bsocr_fix_shortcuts(NSString *line) {
    NSUInteger n = line.length;
    BOOL context = [line rangeOfString:@"按"].location != NSNotFound ||
        [line rangeOfString:@"快捷键"].location != NSNotFound ||
        [line rangeOfString:@"热键"].location != NSNotFound ||
        [line rangeOfString:@"键位"].location != NSNotFound;
    NSMutableString *out = [NSMutableString stringWithCapacity:n];
    for (NSUInteger i = 0; i < n; ) {
        unichar c = [line characterAtIndex:i];
        BOOL start = bsocr_is_strong_modifier(c) ||
            ((c == 'g' || c == '9') && i + 1 < n &&
             bsocr_is_strong_modifier([line characterAtIndex:i + 1]));
        BOOL prevOk = i == 0 ||
            !bsocr_is_ascii_alnum([line characterAtIndex:i - 1]);
        if (!start || !prevOk) {
            [out appendFormat:@"%C", c]; i++; continue;
        }
        NSUInteger j = i;
        BOOL hasStrong = NO, hasMisread = NO;
        while (j < n) {
            unichar d = [line characterAtIndex:j];
            if (bsocr_is_strong_modifier(d)) {
                hasStrong = YES;
                if (!bsocr_is_modifier_glyph(d)) hasMisread = YES;
                j++;
            } else if ((d == 'g' || d == '9') && j + 1 < n &&
                       (bsocr_is_strong_modifier(
                            [line characterAtIndex:j + 1]) ||
                        (([line characterAtIndex:j + 1] >= 'A' &&
                          [line characterAtIndex:j + 1] <= 'Z') ||
                         ([line characterAtIndex:j + 1] >= '0' &&
                          [line characterAtIndex:j + 1] <= '9')))) {
                hasMisread = YES; j++;
            } else break;
        }
        NSUInteger runLen = j - i;
        NSUInteger keyLen = 0;
        if (j < n) {
            unichar k = [line characterAtIndex:j];
            if ((k >= 'A' && k <= 'Z') || (k >= '0' && k <= '9')) {
                keyLen = 1;
                if (k == 'F' && j + 1 < n &&
                    [line characterAtIndex:j + 1] >= '1' &&
                    [line characterAtIndex:j + 1] <= '9') {
                    keyLen = 2;
                    if (j + 2 < n &&
                        [line characterAtIndex:j + 2] >= '0' &&
                        [line characterAtIndex:j + 2] <= '9' &&
                        [line characterAtIndex:j + 1] == '1')
                        keyLen = 3;
                }
            }
        }
        BOOL nextOk = j + keyLen >= n ||
            !bsocr_is_ascii_alnum([line characterAtIndex:j + keyLen]);
        if (hasStrong && hasMisread && keyLen > 0 && nextOk &&
            (runLen >= 2 || context)) {
            for (NSUInteger t = i; t < j; t++)
                [out appendFormat:@"%C",
                    bsocr_modifier_map([line characterAtIndex:t])];
            [out appendString:[line substringWithRange:
                NSMakeRange(j, keyLen)]];
            i = j + keyLen;
        } else {
            [out appendFormat:@"%C", c]; i++;
        }
    }
    /* 同音形近词慎修：出发只在接 OCR/识别/快捷键等动作词时
       才可能是触发误读（出发去机场/明天出发不动）。 */
    NSRegularExpression *chufa = [NSRegularExpression
        regularExpressionWithPattern:
            @"出发(?=了?\\s*(?:[Oo][Cc][Rr]|识别|快捷键|热键|按钮|动作|浮层))"
        options:0 error:nil];
    return [chufa stringByReplacingMatchesInString:out options:0
        range:NSMakeRange(0, out.length) withTemplate:@"触发"];
}

/* 多倍率投票对齐（2026-12-30）：旧版按行下标投票，某倍率多/少
   一行图标（く/G）后全行错位，计数 15 被错位票打成 115。
   改以 1.0 倍率为参考行，其余倍率用 DP 按行相似度对齐后
   再逐参考行投票；未对齐的插入行（多为图标）丢弃。 */
static double bsocr_line_sim(NSString *a, NSString *b) {
    NSUInteger la = a.length, lb = b.length;
    if (la == 0 || lb == 0) return 0;
    if ([a isEqualToString:b]) return 1;
    NSUInteger prev[512], cur[512];
    if (lb >= 512) return 0;
    for (NSUInteger j = 0; j <= lb; j++) prev[j] = j;
    for (NSUInteger i = 1; i <= la; i++) {
        cur[0] = i;
        for (NSUInteger j = 1; j <= lb; j++) {
            NSUInteger cost = [a characterAtIndex:i - 1] ==
                              [b characterAtIndex:j - 1] ? 0 : 1;
            cur[j] = MIN(MIN(prev[j] + 1, cur[j - 1] + 1),
                         prev[j - 1] + cost);
        }
        memcpy(prev, cur, (lb + 1) * sizeof(NSUInteger));
    }
    return 1.0 - (double)prev[lb] / MAX(la, lb);
}
/* 把 vote 行对齐到 ref 行，返回每 ref 行对应的 vote 行或 NSNull */
static NSArray *bsocr_align_lines(NSArray<NSString *> *ref,
                                  NSArray<NSString *> *vote) {
    NSUInteger n = ref.count, m = vote.count;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) [out addObject:[NSNull null]];
    if (n == 0 || m == 0) return out;
    double *dp = calloc((n + 1) * (m + 1), sizeof(double));
    for (NSUInteger i = 1; i <= n; i++)
        for (NSUInteger j = 1; j <= m; j++) {
            double sim = bsocr_line_sim(ref[i - 1], vote[j - 1]);
            double match = dp[(i - 1) * (m + 1) + j - 1] +
                           (sim > 0.4 ? sim : -1);
            dp[i * (m + 1) + j] = MAX(match,
                MAX(dp[(i - 1) * (m + 1) + j] - 0.3,
                    dp[i * (m + 1) + j - 1] - 0.3));
        }
    NSUInteger i = n, j = m;
    while (i > 0 && j > 0) {
        double sim = bsocr_line_sim(ref[i - 1], vote[j - 1]);
        double match = dp[(i - 1) * (m + 1) + j - 1] +
                       (sim > 0.4 ? sim : -1);
        if (fabs(dp[i * (m + 1) + j] - match) < 1e-9 && sim > 0.4) {
            out[i - 1] = vote[j - 1]; i--; j--;
        } else if (dp[i * (m + 1) + j] ==
                   dp[(i - 1) * (m + 1) + j] - 0.3) i--;
        else j--;
    }
    free(dp);
    return out;
}

static NSString *bsocr_normalize(NSString *text) {
    static NSDictionary<NSString *, NSString *> *widthMap = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        widthMap = @{
            @"＊": @"*", @"＃": @"#", @"％": @"%", @"＆": @"&", @"＝": @"=", @"＋": @"+",
            @"／": @"/", @"＜": @"<", @"＞": @">", @"［": @"[", @"］": @"]", @"｛": @"{",
            @"｝": @"}", @"｜": @"|", @"＾": @"^", @"＿": @"_", @"￣": @"~",
            @"＠": @"@", @"＄": @"$", @"＂": @"\"", @"＇": @"'", @"｀": @"`",
            @"　": @" ",
        };
    });
    NSMutableString *mapped = [NSMutableString stringWithCapacity:text.length];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *sub, NSRange r, NSRange er, BOOL *stop) {
        [mapped appendString:widthMap[sub] ?: sub];
    }];
    NSArray<NSString *> *rawLines = [mapped componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSRegularExpression *iconPrefix = [NSRegularExpression
        regularExpressionWithPattern:
            @"^(?:[♥♡↻⟳•·…]|心(?=\\s|翻译))\\s*"
        options:0 error:nil];
    NSRegularExpression *countIcon = [NSRegularExpression
        regularExpressionWithPattern:@"^[♥♡↻⟳]\\s*(?=\\d)"
        options:0 error:nil];
    NSRegularExpression *multiSpace = [NSRegularExpression
        regularExpressionWithPattern:@" {2,}" options:0 error:nil];
    NSRegularExpression *spaceBeforePunct = [NSRegularExpression
        regularExpressionWithPattern:@" +([，。、；：！？）】」』])"
        options:0 error:nil];
    for (NSUInteger li = 0; li < rawLines.count; li++) {
        NSString *line = [rawLines[li] stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (line.length == 0) { [lines addObject:@""]; continue; }
        /* 纯符号行（•••/♥/—）丢弃 */
        NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
        BOOL hasAlnum = [line rangeOfCharacterFromSet:alnum].location
            != NSNotFound;
        BOOL hasCJK = NO;
        for (NSUInteger i = 0; i < line.length; i++)
            if (bsocr_is_cjk([line characterAtIndex:i])) { hasCJK = YES; break; }
        if (!hasAlnum && !hasCJK) continue;
        /* 孤立单字形行：假名/谚文单字必是图标误读；单拉丁字母
           行只在计数行之后（分享图标 G）丢弃，不误伤选项字母 */
        if (line.length == 1) {
            unichar c = [line characterAtIndex:0];
            if ((c >= 0x3040 && c <= 0x30FF) ||
                (c >= 0xAC00 && c <= 0xD7AF)) continue;
            if (bsocr_is_ascii_alnum(c) && !(c >= '0' && c <= '9') &&
                li > 0) {
                NSString *prev = lines.lastObject ?: @"";
                NSCharacterSet *digits =
                    [NSCharacterSet decimalDigitCharacterSet];
                if ([prev rangeOfCharacterFromSet:digits].location
                        != NSNotFound &&
                    [prev rangeOfCharacterFromSet:
                        [NSCharacterSet letterCharacterSet]].location
                        == NSNotFound)
                    continue;
            }
        }
        line = [countIcon stringByReplacingMatchesInString:line options:0
            range:NSMakeRange(0, line.length) withTemplate:@""];
        line = [iconPrefix stringByReplacingMatchesInString:line options:0
            range:NSMakeRange(0, line.length) withTemplate:@""];
        if ([line hasPrefix:@"心 "] || [line hasPrefix:@"心翻译"])
            line = [line substringFromIndex:1];
        line = [line stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        line = bsocr_fix_shortcuts(line);
        line = bsocr_pangu(line);
        line = [multiSpace stringByReplacingMatchesInString:line options:0
            range:NSMakeRange(0, line.length) withTemplate:@" "];
        line = [spaceBeforePunct stringByReplacingMatchesInString:line
            options:0 range:NSMakeRange(0, line.length)
            withTemplate:@"$1"];
        [lines addObject:line];
    }
    NSString *joined = [lines componentsJoinedByString:@"\n"];
    NSRegularExpression *blanks =
        [NSRegularExpression regularExpressionWithPattern:@"\n{3,}" options:0 error:nil];
    joined = [blanks stringByReplacingMatchesInString:joined options:0
        range:NSMakeRange(0, joined.length) withTemplate:@"\n\n"];
    return [joined stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static int bsocr_write_out(NSString *text, uint8_t *out, size_t outCap, size_t *outLen) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (outLen) *outLen = data.length;
    if (data.length > outCap) return 3;
    if (data.length) memcpy(out, data.bytes, data.length);
    return 0;
}


/* 诊断落盘（同步 OCRSnap Diagnostics）：最近一次识别输入图 +
   原始/归一化文本，设置里可打开核对。 */
static void bsocr_record_diag(NSData *png, NSString *raw, NSString *norm) {
    if (getenv("BSOCR_NO_DIAG")) return;
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Logs/BloodSnap-ocr-last"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    [png writeToFile:[dir stringByAppendingPathComponent:@"last.png"]
          atomically:YES];
    NSString *txt = [NSString stringWithFormat:
        @"== raw ==\n%@\n\n== normalized ==\n%@\n", raw ?: @"", norm ?: @""];
    [txt writeToFile:[dir stringByAppendingPathComponent:@"last.txt"]
          atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static int bsocr_recognize_inner(const uint8_t *imageBytes, size_t imageLen,
                    uint8_t *out, size_t outCap, size_t *outLen,
                    int64_t *confMilli, int64_t *observations) {
    @autoreleasepool {
        if (outLen) *outLen = 0;
        if (confMilli) *confMilli = 0;
        if (observations) *observations = 0;
        NSData *data = [NSData dataWithBytes:imageBytes length:imageLen];
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!source) return 1;
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        CFRelease(source);
        if (!image) return 1;

        bsocr_log([NSString stringWithFormat:
            @"ocr input bytes=%zu image=%zux%zu languages=%@",
            imageLen, CGImageGetWidth(image), CGImageGetHeight(image),
            [bsocr_languages() componentsJoinedByString:@","]]);
        double scales[5] = {1.0, 1.4, 2.0, 2.8, 0.7};
        int scaleCount = CGImageGetHeight(image) <= 20 ? 4 : 3;
        if (getenv("BSOCR_EXTRA_SCALES")) scaleCount = 5;

        NSMutableArray<NSString *> *votes = [NSMutableArray arrayWithCapacity:scaleCount];
        NSMutableArray<NSNumber *> *confs = [NSMutableArray arrayWithCapacity:scaleCount];
        for (int i = 0; i < scaleCount; i++) {
            [votes addObject:(NSString *)[NSNull null]];
            [confs addObject:@0];
        }
        dispatch_group_t group = dispatch_group_create();
        dispatch_queue_t queue = getenv("BSOCR_SEQUENTIAL")
            ? dispatch_queue_create("bsocr.seq", DISPATCH_QUEUE_SERIAL)
            : dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        NSLock *lock = [[NSLock alloc] init];
        for (int i = 0; i < scaleCount; i++) {
            double scale = scales[i];
            dispatch_group_async(group, queue, ^{
                @autoreleasepool {
                    CGImageRef target = image;
                    CGImageRef scaled = NULL;
                    if (scale != 1.0) {
                        scaled = bsocr_resized(image, scale);
                        if (scaled) target = scaled;
                    }
                    double conf = 0;
                    NSString *text = bsocr_recognize_single(target, &conf);
                    if (getenv("BSOCR_DEBUG")) {
                        fprintf(stderr, "scale %.1f conf %.3f -> %s\n", scale, conf,
                                text ? text.UTF8String : "(nil)");
                    }
                    if (scaled) CGImageRelease(scaled);
                    if (text && [text stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0) {
                        [lock lock];
                        votes[i] = text;
                        confs[i] = @(conf);
                        [lock unlock];
                    }
                }
            });
        }
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

        NSMutableArray<NSString *> *kept = [NSMutableArray array];
        NSMutableArray<NSNumber *> *keptConfs = [NSMutableArray array];
        double confTotal = 0;
        for (int i = 0; i < scaleCount; i++) {
            if (votes[i] != (id)[NSNull null]) {
                [kept addObject:votes[i]];
                [keptConfs addObject:confs[i]];
                confTotal += confs[i].doubleValue;
            }
        }
        NSString *merged = nil;
        if (kept.count == 0) {
            double conf = 0;
            /* 主参数全倍率失败：降级参数链重试（默认 revision/
               自动语言 -> 快速模式），成功即用并记日志 */
            for (int variant = 1; variant <= 2 && !merged; variant++) {
                merged = bsocr_recognize_variant(image, &conf, variant);
                if (merged)
                    bsocr_log([NSString stringWithFormat:
                        @"ocr fallback variant=%d succeeded", variant]);
            }
            CGImageRelease(image);
            if (!merged) return 2;
            confTotal = conf;
            if (confMilli) *confMilli = llround(conf * 1000);
            if (observations)
                *observations = merged.length
                    ? (int64_t)[merged componentsSeparatedByString:@"\n"].count : 0;
            NSString *norm = bsocr_normalize(merged);
            bsocr_record_diag(data, merged, norm);
            return bsocr_write_out(norm, out, outCap, outLen);
        }
        CGImageRelease(image);

        if (kept.count == 1) {
            merged = kept[0];
        } else {
            NSArray<NSString *> *refLines =
                [kept[0] componentsSeparatedByString:@"\n"];
            NSMutableArray<NSArray *> *aligned = [NSMutableArray array];
            for (NSString *vote in kept)
                [aligned addObject:bsocr_align_lines(refLines,
                    [vote componentsSeparatedByString:@"\n"])];
            NSMutableArray<NSString *> *mergedLines = [NSMutableArray array];
            for (NSUInteger li = 0; li < refLines.count; li++) {
                NSMutableDictionary<NSString *, NSNumber *> *tally = [NSMutableDictionary dictionary];
                NSMutableDictionary<NSString *, NSNumber *> *firstSeen = [NSMutableDictionary dictionary];
                NSMutableDictionary<NSString *, NSNumber *> *confSum = [NSMutableDictionary dictionary];
                for (NSUInteger vi = 0; vi < aligned.count; vi++) {
                    id lineObj = aligned[vi][li];
                    if (lineObj == [NSNull null]) continue;
                    NSString *line = lineObj;
                    tally[line] = @(tally[line].integerValue + 1);
                    confSum[line] = @(confSum[line].doubleValue + keptConfs[vi].doubleValue);
                    if (!firstSeen[line]) firstSeen[line] = @(vi);
                }
                BOOL tieConf = getenv("BSOCR_TIE_EARLIEST") == NULL;
                NSString *winner = refLines[li];
                for (NSString *line in tally) {
                    if (!tally[winner] ||
                        tally[line].integerValue > tally[winner].integerValue ||
                        (tally[line].integerValue == tally[winner].integerValue &&
                         ((tieConf && confSum[line].doubleValue > confSum[winner].doubleValue + 1e-9) ||
                          ((!tieConf || fabs(confSum[line].doubleValue - confSum[winner].doubleValue) <= 1e-9) &&
                           firstSeen[line].integerValue < firstSeen[winner].integerValue)))) {
                        winner = line;
                    }
                }
                [mergedLines addObject:winner];
            }
            merged = [mergedLines componentsJoinedByString:@"\n"];
        }
        if (confMilli) *confMilli = llround(confTotal / kept.count * 1000);
        if (observations)
            *observations = merged.length
                ? (int64_t)[merged componentsSeparatedByString:@"\n"].count : 0;
        NSString *norm = bsocr_normalize(merged);
        bsocr_record_diag(data, merged, norm);
        return bsocr_write_out(norm, out, outCap, outLen);
    }
}

/* ===== 自动脱敏扫描（借鉴批B, 2026-12-31）=====
 * 对底图跑 Vision 取行观测, 每行文本过 ann_sens_scan(邮箱/卡号/
 * IP/API key/手机号/身份证, 带校验位防误伤), 命中子串用
 * boundingBoxForRange 取精确框(取不到退整行框, 宁多打不漏打)。
 * 1.0x + 2.0x 两遍合并去重(IoU>0.4)提小字召回。
 * 语言校正关: 校正会改写 key/邮箱字面形态, 脱敏要原文。
 * 输出 TSV: kind \t x \t y \t w \t h(底图像素, 左上原点), 每行一命中。
 * 隐私: 日志只记分类计数与框, 绝不记命中文本; 不落诊断文件。 */
static int bsocr_redact_pass(CGImageRef image, double origW, double origH,
                             const uint8_t *px, NSMutableArray *boxes) {
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.recognitionLanguages = bsocr_languages();
    request.usesLanguageCorrection = NO;
    request.automaticallyDetectsLanguage = NO;
    request.revision = 2;
    VNImageRequestHandler *handler =
        [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    NSError *error = nil;
    if (![handler performRequests:@[request] error:&error] || error) {
        g_bsocr_last_error = [NSString stringWithFormat:
            @"%@ %ld %@", error.domain ?: @"Vision",
            (long)error.code, error.localizedDescription ?: @""];
        bsocr_log([NSString stringWithFormat:
            @"redact vision error domain=%@ code=%ld",
            error.domain ?: @"(null)", (long)error.code]);
        return 2;
    }
    /* 收集行观测(像素坐标, 左上原点) */
    NSMutableArray *segs = [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in request.results) {
        VNRecognizedText *cand = [obs topCandidates:1].firstObject;
        if (!cand || cand.string.length == 0) continue;
        CGRect bb = obs.boundingBox;
        [segs addObject:@{
            @"obs": obs, @"cand": cand, @"line": cand.string,
            @"x": @(bb.origin.x * origW),
            @"y": @((1.0 - bb.origin.y - bb.size.height) * origH),
            @"w": @(bb.size.width * origW),
            @"h": @(bb.size.height * origH),
        }];
    }
    /* 同行合并: Vision 会把长 token 拆成两个观测
       (key 尾段单独成行, 2026-12-31 证据图漏尾字根因),
       垂直重叠 >50% 的观测按 x 序拼成一行再扫描,
       命中框跨段取并集。 */
    [segs sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                   NSDictionary *b) {
        double dy = [a[@"y"] doubleValue] - [b[@"y"] doubleValue];
        if (fabs(dy) > 4) return dy < 0 ? NSOrderedAscending
                                        : NSOrderedDescending;
        double dx = [a[@"x"] doubleValue] - [b[@"x"] doubleValue];
        return dx < 0 ? NSOrderedAscending
                      : (dx > 0 ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableArray *groups = [NSMutableArray array];
    for (NSDictionary *seg in segs) {
        double y = [seg[@"y"] doubleValue], h = [seg[@"h"] doubleValue];
        NSMutableArray *found = nil;
        for (NSMutableArray *g in groups) {
            NSDictionary *rep = g.firstObject;
            double ry = [rep[@"y"] doubleValue];
            double rh = [rep[@"h"] doubleValue];
            double overlap = MIN(y + h, ry + rh) - MAX(y, ry);
            if (overlap > 0.5 * MIN(h, rh)) { found = g; break; }
        }
        if (found) [found addObject:seg];
        else [groups addObject:[NSMutableArray arrayWithObject:seg]];
    }
    if (getenv("BSOCR_REDACT_DEBUG")) {
        for (NSDictionary *seg in segs)
            bsocr_log([NSString stringWithFormat:
                @"redact debug seg len=%lu x=%.0f y=%.0f w=%.0f h=%.0f",
                (unsigned long)[seg[@"line"] length],
                [seg[@"x"] doubleValue], [seg[@"y"] doubleValue],
                [seg[@"w"] doubleValue], [seg[@"h"] doubleValue]]);
    }
    for (NSMutableArray *group in groups) {
        [group sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                        NSDictionary *b) {
            double dx = [a[@"x"] doubleValue] - [b[@"x"] doubleValue];
            return dx < 0 ? NSOrderedAscending
                          : (dx > 0 ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableString *joined = [NSMutableString string];
        NSMutableArray *segRanges = [NSMutableArray array];
        for (NSDictionary *seg in group) {
            if (joined.length) [joined appendString:@" "];
            NSUInteger start = joined.length;
            [joined appendString:seg[@"line"]];
            [segRanges addObject:@[@(start),
                @([seg[@"line"] length]), seg]];
        }
        const char *utf8 = joined.UTF8String;
        if (!utf8) continue;
        AnnSensHit hits[64];
        int nh = ann_sens_scan(utf8, hits, 64);
        if (nh > 64) nh = 64;
        for (int i = 0; i < nh; i++) {
            NSString *pre = [[NSString alloc]
                initWithBytes:utf8 length:hits[i].start
                     encoding:NSUTF8StringEncoding];
            NSString *mid = [[NSString alloc]
                initWithBytes:utf8 + hits[i].start
                       length:hits[i].end - hits[i].start
                     encoding:NSUTF8StringEncoding];
            if (!pre || !mid) continue;
            NSRange hit = NSMakeRange(pre.length, mid.length);
            double ux = 1e18, uy = 1e18, ur = -1e18, ub = -1e18;
            for (NSArray *sr in segRanges) {
                NSUInteger ss = [sr[0] unsignedIntegerValue];
                NSUInteger sl = [sr[1] unsignedIntegerValue];
                NSDictionary *seg = sr[2];
                NSUInteger os = MAX(hit.location, ss);
                NSUInteger oe = MIN(hit.location + hit.length, ss + sl);
                if (oe <= os) continue;
                NSRange local = NSMakeRange(os - ss, oe - os);
                VNRecognizedText *cand = seg[@"cand"];
                VNRectangleObservation *rect =
                    [cand boundingBoxForRange:local error:nil];
                double sx = [seg[@"x"] doubleValue];
                double sy = [seg[@"y"] doubleValue];
                double sw = [seg[@"w"] doubleValue];
                double sh = [seg[@"h"] doubleValue];
                double bx, by, bw, bh;
                if (rect) {
                    CGRect bb = rect.boundingBox;
                    bx = bb.origin.x * origW;
                    bw = bb.size.width * origW;
                    bh = bb.size.height * origH;
                    by = (1.0 - bb.origin.y - bb.size.height) * origH;
                    /* 子串框可偏窄: 与字符占比估算取并集, 钳段框内 */
                    if (sl > 0) {
                        double estX = sx + sw * local.location / sl;
                        double estR = sx + sw *
                            (local.location + local.length) / sl;
                        double right = MAX(bx + bw, MIN(estR, sx + sw));
                        bx = MAX(MIN(bx, estX), sx);
                        bw = right - bx;
                    }
                    if (sh > bh) { by = MIN(by, sy); bh = MAX(bh, sh); }
                } else {
                    bx = sx; by = sy; bw = sw; bh = sh;
                }
                ux = MIN(ux, bx); uy = MIN(uy, by);
                ur = MAX(ur, bx + bw); ub = MAX(ub, by + bh);
            }
            if (ur <= ux || ub <= uy) continue;
            double x = ux, y = uy, w = ur - ux, h = ub - uy;
            if (w < 2 || h < 2) continue;
            /* API key 墨迹延伸: Vision 长 token 候选可截尾
               (框外尾字漏打, 2026-12-31 证据图), 向右扫同带
               墨列补齐; 小间隙容忍, 上限 3.5 倍字高防吞后文。
               背景亮度取框上方一行中位, 深浅底通用。 */
            if (hits[i].kind == ANN_SENS_APIKEY && px) {
                int iw = (int)origW, ih = (int)origH;
                int y0 = MAX(0, (int)(y + h * 0.15));
                int y1 = MIN(ih - 1, (int)(y + h * 0.85));
                int bgRow = MAX(0, (int)y - 3);
                int samples[256], ns = 0;
                for (int sx = (int)x; sx < x + w && ns < 256; sx += 4) {
                    const uint8_t *q = px + ((size_t)bgRow * iw + sx) * 4;
                    samples[ns++] = (q[0] + q[1] + q[2]) / 3;
                }
                int bgLum = 255;
                if (ns) {
                    for (int a = 0; a < ns; a++)
                        for (int b = a + 1; b < ns; b++)
                            if (samples[b] < samples[a]) {
                                int t = samples[a];
                                samples[a] = samples[b]; samples[b] = t;
                            }
                    bgLum = samples[ns / 2];
                }
                int gapAllow = MAX(4, (int)(h * 0.4));
                int maxExt = (int)(h * 3.5);
                int right = (int)(x + w), lastInk = right, gap = 0;
                for (int cx = right + 1;
                     cx < iw && cx <= right + maxExt; cx++) {
                    BOOL ink = NO;
                    for (int cy = y0; cy <= y1 && !ink; cy++) {
                        const uint8_t *q =
                            px + ((size_t)cy * iw + cx) * 4;
                        int lum = (q[0] + q[1] + q[2]) / 3;
                        if (abs(lum - bgLum) > 60) ink = YES;
                    }
                    if (ink) { lastInk = cx; gap = 0; }
                    else if (++gap > gapAllow) break;
                }
                if (lastInk > right) w = lastInk + 1 - x;
            }
            /* 外扩留边: 框贴字形边缘时笔画可能露头 */
            double padX = MAX(3.0, h * 0.15), padY = MAX(2.0, h * 0.15);
            x -= padX; y -= padY; w += padX * 2; h += padY * 2;
            if (x < 0) { w += x; x = 0; }
            if (y < 0) { h += y; y = 0; }
            if (x + w > origW) w = origW - x;
            if (y + h > origH) h = origH - y;
            if (w < 2 || h < 2) continue;
            [boxes addObject:@[@(hits[i].kind), @(x), @(y), @(w), @(h)]];
        }
    }
    return 0;
}
static int bsocr_redact_inner(const uint8_t *imageBytes, size_t imageLen,
                              uint8_t *out, size_t outCap, size_t *outLen) {
    @autoreleasepool {
        if (outLen) *outLen = 0;
        NSData *data = [NSData dataWithBytes:imageBytes length:imageLen];
        CGImageSourceRef source =
            CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!source) return 1;
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        CFRelease(source);
        if (!image) return 1;
        double W = CGImageGetWidth(image), H = CGImageGetHeight(image);
        /* 原图像素(墨迹延伸用) */
        uint8_t *px = malloc((size_t)W * H * 4);
        if (px) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef cg = CGBitmapContextCreate(px, W, H, 8, W * 4,
                cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            CGColorSpaceRelease(cs);
            if (cg) {
                CGContextDrawImage(cg, CGRectMake(0, 0, W, H), image);
                CGContextRelease(cg);
            } else { free(px); px = NULL; }
        }
        NSMutableArray *boxes = [NSMutableArray array];
        int rc = bsocr_redact_pass(image, W, H, px, boxes);
        if (rc == 0 && W * H <= 16.0 * 1024 * 1024) {
            CGImageRef scaled = bsocr_resized(image, 2.0);
            if (scaled) {
                NSMutableArray *boxes2 = [NSMutableArray array];
                if (bsocr_redact_pass(scaled, W, H, px, boxes2) == 0)
                    [boxes addObjectsFromArray:boxes2];
                CGImageRelease(scaled);
            }
        }
        free(px);
        CGImageRelease(image);
        if (rc != 0) return rc;
        /* 去重合并: 与已保留框 IoU>0.4 视为同一命中(两遍重复),
           合并为并集框——窄框压掉宽框会漏尾字, 脱敏宁宽不漏 */
        NSMutableArray *kept = [NSMutableArray array];
        for (NSArray *b in boxes) {
            double x = [b[1] doubleValue], y = [b[2] doubleValue];
            double w = [b[3] doubleValue], h = [b[4] doubleValue];
            BOOL dup = NO;
            for (NSUInteger ki = 0; ki < kept.count; ki++) {
                NSArray *k = kept[ki];
                double kx = [k[1] doubleValue], ky = [k[2] doubleValue];
                double kw = [k[3] doubleValue], kh = [k[4] doubleValue];
                double ix = MAX(0, MIN(x + w, kx + kw) - MAX(x, kx));
                double iy = MAX(0, MIN(y + h, ky + kh) - MAX(y, ky));
                double inter = ix * iy;
                double uni = w * h + kw * kh - inter;
                if (uni > 0 && inter / uni > 0.4) {
                    double ux = MIN(x, kx), uy = MIN(y, ky);
                    double ur = MAX(x + w, kx + kw);
                    double ub = MAX(y + h, ky + kh);
                    kept[ki] = @[k[0], @(ux), @(uy),
                                 @(ur - ux), @(ub - uy)];
                    dup = YES; break;
                }
            }
            if (!dup) [kept addObject:b];
        }
        [kept sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
            double dy = [a[2] doubleValue] - [b[2] doubleValue];
            if (fabs(dy) > 4) return dy < 0 ? NSOrderedAscending
                                            : NSOrderedDescending;
            double dx = [a[1] doubleValue] - [b[1] doubleValue];
            return dx < 0 ? NSOrderedAscending
                          : (dx > 0 ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableString *tsv = [NSMutableString string];
        int counts[ANN_SENS_COUNT] = {0};
        for (NSArray *b in kept) {
            int kind = [b[0] intValue];
            if (kind >= 0 && kind < ANN_SENS_COUNT) counts[kind]++;
            [tsv appendFormat:@"%s\t%d\t%d\t%d\t%d\n",
                ann_sens_kind_name(kind),
                (int)lround([b[1] doubleValue]),
                (int)lround([b[2] doubleValue]),
                (int)lround([b[3] doubleValue]),
                (int)lround([b[4] doubleValue])];
        }
        bsocr_log([NSString stringWithFormat:
            @"redact scan image=%.0fx%.0f hits=%lu email=%d card=%d "
            @"ip=%d apikey=%d phone=%d idcard=%d",
            W, H, (unsigned long)kept.count, counts[ANN_SENS_EMAIL],
            counts[ANN_SENS_CARD], counts[ANN_SENS_IP],
            counts[ANN_SENS_APIKEY], counts[ANN_SENS_PHONE],
            counts[ANN_SENS_IDCARD]]);
        return bsocr_write_out(tsv, out, outCap, outLen);
    }
}

static CGImageRef bsocr_make_warmup_image(void) {
    NSString *text = @"OCRSnap 保温 0123456789 abcdef";
    NSString *fontName = [NSFont fontWithName:@"PingFang SC" size:26] ? @"PingFang SC" : @"Helvetica";
    CTFontRef font = CTFontCreateWithName((__bridge CFStringRef)fontName, 26, NULL);
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:text attributes:@{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorAttributeName:
            (__bridge id)CGColorCreateGenericRGB(0, 0, 0, 1),
    }];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);
    CGFloat ascent = 0, descent = 0, leading = 0;
    double textWidth = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    CGFloat padding = 18;
    size_t width = (size_t)ceil(textWidth + padding * 2);
    size_t height = (size_t)ceil(ascent + descent + leading + padding * 2);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(space);
    if (!ctx) { CFRelease(line); CFRelease(font); return NULL; }
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
    CGContextSetTextPosition(ctx, padding, padding + descent);
    CTLineDraw(line, ctx);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CFRelease(line);
    CFRelease(font);
    return image;
}

// Single-scale warm-up, same config as real requests (compiles/loads the network).
int bsocr_warm_up(void) {
    @autoreleasepool {
        NSDate *t0 = [NSDate date];
        g_bsocr_warming = YES;
        CGImageRef image = bsocr_make_warmup_image();
        if (!image) { g_bsocr_warming = NO; return 1; }
        NSString *text = bsocr_recognize_single(image, NULL);
        CGImageRelease(image);
        g_bsocr_warming = NO;
        g_bsocr_last_warm = [NSDate date];
        g_bsocr_last_warm_ms = -[t0 timeIntervalSinceNow] * 1000;
        if (text) g_bsocr_consecutive_failures = 0;
        else g_bsocr_consecutive_failures++;
        return text ? 0 : 2;
    }
}

/* 保温心跳（同步 OCRSnap 治「用着用着卡 30-60s」）：常驻每 120s
   空跑同配置 OCR 保编译产物常驻；成功但单次 >5s（冷编译）后心跳
   加密 30s 持续 10 分钟。config: ocr_keepwarm(默认开)/
   ocr_keepwarm_interval(秒，默认120，下限30)。
   CPU 优化（2026-12-30）：①不再 5s 轮询查到期，改一次性定时器
   精确调度 + tolerance 让系统合并唤醒；②失败（rc!=0）不再进
   30s 加密死循环——旧版 Vision 报错时每 30s 空跑 9-19s，
   空闲 CPU 冲到 ~3%；改指数退避 30→60→120→300s 封顶，
   成功清零；③首热启动后 3s 异步跑，不再主线程同步阻塞启动。 */
static NSTimer *g_bsocr_keepwarm_timer = nil;
static NSDate *g_bsocr_adaptive_until = nil;
static int g_bsocr_keepwarm_failures = 0;
extern void bs_mem_relief(const char *reason);
static void bsocr_keepwarm_schedule(double delay);
static void bsocr_keepwarm_tick(void) {
    if (!bsocr_config_bool(@"ocr_keepwarm", YES)) {
        /* 关着也留一个慢检查，config 改开后最迟一个周期恢复；
           设置页开关走 bsocr_keepwarm_reschedule 即时生效。 */
        bsocr_keepwarm_schedule(120);
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDate *t0 = [NSDate date];
        int rc = bsocr_warm_via_host();
        if (rc < 0) rc = 2;
        double ms = -[t0 timeIntervalSinceNow] * 1000;
        BOOL adaptive = g_bsocr_adaptive_until &&
            [g_bsocr_adaptive_until timeIntervalSinceNow] > 0;
        double next_delay;
        if (rc != 0) {
            g_bsocr_keepwarm_failures++;
            int shift = MIN(g_bsocr_keepwarm_failures - 1, 4);
            next_delay = MIN(30.0 * (1 << shift), 300.0);
            bsocr_log([NSString stringWithFormat:
                @"ocr keepwarm rc=%d elapsed_ms=%.0f failures=%d "
                @"backoff_s=%.0f error=%@", rc, ms,
                g_bsocr_keepwarm_failures, next_delay,
                g_bsocr_last_error ?: @""]);
            /* 子进程隔离：保温失败杀 host，下周期重生新进程，
               主进程不受 Vision 坏死污染，不再需要整 app 重启 */
            {
                NSLock *lk = g_bsocr_host_lock_fwd();
                [lk lock];
                bsocr_host_kill(@"keepwarm failed");
                [lk unlock];
            }
        } else {
            g_bsocr_keepwarm_failures = 0;
            if (ms > 5000 && !adaptive) {
                g_bsocr_adaptive_until =
                    [NSDate dateWithTimeIntervalSinceNow:600];
                adaptive = YES;
                bsocr_log(@"ocr keepwarm cold compile detected, "
                          @"adaptive 30s for 10min");
            }
            next_delay = adaptive ? 30
                : MAX(30, bsocr_config_double(
                      @"ocr_keepwarm_interval", 120));
            bsocr_log([NSString stringWithFormat:
                @"ocr keepwarm rc=%d elapsed_ms=%.0f adaptive=%d",
                rc, ms, adaptive]);
            /* 保温顺带回收空闲 malloc 页，footprint 不停在峰值 */
            bs_mem_relief("keepwarm");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            bsocr_keepwarm_schedule(next_delay);
        });
    });
}
static void bsocr_keepwarm_schedule(double delay) {
    if (g_bsocr_keepwarm_timer) {
        [g_bsocr_keepwarm_timer invalidate];
        g_bsocr_keepwarm_timer = nil;
    }
    g_bsocr_keepwarm_timer = [NSTimer
        scheduledTimerWithTimeInterval:delay repeats:NO
        block:^(NSTimer *timer) {
            (void)timer;
            g_bsocr_keepwarm_timer = nil;
            bsocr_keepwarm_tick();
        }];
    /* tolerance 让系统合并唤醒，空闲不频繁醒 CPU */
    g_bsocr_keepwarm_timer.tolerance = MIN(delay * 0.1, 10);
}
void bsocr_keepwarm_start(void) {
    if (g_bsocr_keepwarm_timer) return;
    bsocr_keepwarm_schedule(3); /* 首热异步，启动不等 Vision */
    bsocr_log(@"ocr keepwarm started (first warm in 3s, async)");
    /* 自重启恢复：有待识别图（10 分钟内）自动补识别复制 */
    NSString *pending = [bsocr_support_dir()
        stringByAppendingPathComponent:@"pending-ocr.png"];
    NSDictionary *attrs = [[NSFileManager defaultManager]
        attributesOfItemAtPath:pending error:nil];
    NSDate *mtime = attrs[NSFileModificationDate];
    if (mtime && -[mtime timeIntervalSinceNow] < 600) {
        bsocr_log(@"ocr pending image found, recovering in 4s");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(4 * NSEC_PER_SEC)),
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *png = [NSData dataWithContentsOfFile:pending];
            [[NSFileManager defaultManager] removeItemAtPath:pending
                                                       error:nil];
            if (!png.length) return;
            uint8_t *out = malloc(262144);
            size_t outLen = 0; int64_t conf = 0, obs = 0;
            int rc = bsocr_recognize_inner(png.bytes, png.length,
                out, 262144, &outLen, &conf, &obs);
            if (rc == 0 && outLen > 0) {
                extern int bsocr_copy_to_clipboard(const uint8_t *, size_t);
                bsocr_copy_to_clipboard(out, outLen);
                NSString *msg = BS_L(
                    @"OCR 引擎已恢复，识别结果已复制到剪贴板",
                    @"OCR engine recovered; result copied to clipboard");
                bs_app_toast((const uint8_t *)msg.UTF8String,
                             strlen(msg.UTF8String));
                bsocr_log([NSString stringWithFormat:
                    @"ocr pending recovery ok chars=%zu", outLen]);
            } else {
                bsocr_log([NSString stringWithFormat:
                    @"ocr pending recovery failed rc=%d error=%@",
                    rc, g_bsocr_last_error ?: @""]);
            }
            free(out);
        });
    } else if (mtime) {
        [[NSFileManager defaultManager] removeItemAtPath:pending
                                                   error:nil];
        bsocr_log(@"ocr pending image stale (>10min), discarded");
    }
}
void bsocr_keepwarm_reschedule(void) {
    g_bsocr_keepwarm_failures = 0;
    bsocr_keepwarm_schedule(2);
}
void bsocr_engine_state(char *buf, size_t cap) {
    NSString *s;
    if (g_bsocr_warming) {
        s = BS_L(@"引擎：预热中…", @"Engine: warming up…");
    } else if (g_bsocr_last_warm) {
        long ago = (long)-[g_bsocr_last_warm timeIntervalSinceNow];
        NSString *agoText = ago < 60
            ? [NSString stringWithFormat:BS_L(@"%ld 秒前", @"%lds ago"), ago]
            : [NSString stringWithFormat:BS_L(@"%ld 分钟前", @"%ldm ago"),
               ago / 60];
        s = [NSString stringWithFormat:
            BS_L(@"引擎：热 · %@预热（%.2fs）",
                 @"Engine: warm · warmed %@ (%.2fs)"),
            agoText, g_bsocr_last_warm_ms / 1000];
    } else {
        s = BS_L(@"引擎：未预热", @"Engine: not warmed");
    }
    if (g_bsocr_last_ms > 0)
        s = [s stringByAppendingFormat:
            BS_L(@" · 上次识别 %.2fs · %ld 字",
                 @" · last %.2fs · %ld chars"),
            g_bsocr_last_ms / 1000, g_bsocr_last_chars];
    snprintf(buf, cap, "%s", s.UTF8String);
}


/* ===== OCR 子进程隔离（2026-12-31，学 margbug01 思路不抄代码）=====
   长跑进程内 Vision 坏死（04:47 起恒 rc=2、重启才好）正解：
   识别/保温移独立子进程（同二进制 --ocr-host），坏死杀子进程
   重生即可，主进程不带 Vision 常驻内存。协议：stdin 每请求
   1 字节命令(W 保温/R 识别)+u32 长度+载荷；stdout 回 u32 长度
   +载荷(R: i32 rc+i64 conf+i64 obs+文本；W: i32 rc)。
   子进程空闲由保温心跳保活；传输失败/超时杀进程重试一次；
   子进程路全失败才回退进程内识别（最后兜底）。 */
static BOOL bsocr_read_full(int fd, void *buf, size_t len, double timeout_s) {
    size_t got = 0;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout_s];
    while (got < len) {
        double remain = [deadline timeIntervalSinceNow];
        if (remain <= 0) return NO;
        fd_set rf; FD_ZERO(&rf); FD_SET(fd, &rf);
        struct timeval tv = {(time_t)remain,
            (suseconds_t)((remain - (time_t)remain) * 1e6)};
        if (select(fd + 1, &rf, NULL, NULL, &tv) <= 0) return NO;
        ssize_t n = read(fd, (char *)buf + got, len - got);
        if (n <= 0) return NO;
        got += (size_t)n;
    }
    return YES;
}
static BOOL bsocr_write_full(int fd, const void *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, (const char *)buf + sent, len - sent);
        if (n <= 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}
int bsocr_host_main(void) {
    signal(SIGPIPE, SIG_IGN);
    bsocr_log([NSString stringWithFormat:
        @"ocr host started pid=%d", getpid()]);
    for (;;) {
        uint8_t cmd; uint32_t len = 0;
        if (!bsocr_read_full(0, &cmd, 1, 3600)) break;
        if (!bsocr_read_full(0, &len, 4, 30)) break;
        if (len > 64 * 1024 * 1024) break;
        NSMutableData *payload = [NSMutableData dataWithLength:len];
        if (len && !bsocr_read_full(0, payload.mutableBytes, len, 30))
            break;
        NSMutableData *resp = [NSMutableData data];
        if (cmd == 'W') {
            int32_t rc = bsocr_warm_up();
            [resp appendBytes:&rc length:4];
        } else if (cmd == 'R') {
            uint8_t *out = malloc(262144);
            size_t outLen = 0; int64_t conf = 0, obs = 0;
            int32_t rc = bsocr_recognize_inner(payload.bytes, len,
                out, 262144, &outLen, &conf, &obs);
            [resp appendBytes:&rc length:4];
            [resp appendBytes:&conf length:8];
            [resp appendBytes:&obs length:8];
            if (rc == 0 && outLen) [resp appendBytes:out length:outLen];
            if (rc != 0 && g_bsocr_last_error) {
                const char *e = g_bsocr_last_error.UTF8String;
                [resp appendBytes:e length:strlen(e)];
            }
            free(out);
        } else if (cmd == 'D') {
            uint8_t *out = malloc(262144);
            size_t outLen = 0;
            int32_t rc = bsocr_redact_inner(payload.bytes, len,
                out, 262144, &outLen);
            [resp appendBytes:&rc length:4];
            if (rc == 0 && outLen) [resp appendBytes:out length:outLen];
            if (rc != 0 && g_bsocr_last_error) {
                const char *e = g_bsocr_last_error.UTF8String;
                [resp appendBytes:e length:strlen(e)];
            }
            free(out);
        } else break;
        uint32_t rlen = (uint32_t)resp.length;
        if (!bsocr_write_full(1, &rlen, 4) ||
            !bsocr_write_full(1, resp.bytes, resp.length)) break;
    }
    bsocr_log([NSString stringWithFormat:
        @"ocr host exiting pid=%d", getpid()]);
    return 0;
}

static NSTask *g_bsocr_host = nil;
static NSFileHandle *g_bsocr_host_in = nil;
static NSFileHandle *g_bsocr_host_out = nil;
static NSLock *g_bsocr_host_lock = nil;
static NSLock *g_bsocr_host_lock_fwd(void) {
    if (!g_bsocr_host_lock) g_bsocr_host_lock = [[NSLock alloc] init];
    return g_bsocr_host_lock;
}
static void bsocr_host_kill(NSString *reason) {
    if (g_bsocr_host) {
        bsocr_log([NSString stringWithFormat:
            @"ocr host kill pid=%d reason=%@",
            g_bsocr_host.processIdentifier, reason]);
        [g_bsocr_host terminate];
        g_bsocr_host = nil; g_bsocr_host_in = nil; g_bsocr_host_out = nil;
    }
}
static BOOL bsocr_host_ensure(void) {
    if (g_bsocr_host && g_bsocr_host.isRunning) return YES;
    g_bsocr_host = nil;
    NSString *exe = [NSBundle mainBundle].executablePath;
    if (!exe) return NO;
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = exe;
    task.arguments = @[@"--ocr-host"];
    NSPipe *inPipe = [NSPipe pipe], *outPipe = [NSPipe pipe];
    task.standardInput = inPipe;
    task.standardOutput = outPipe;
    @try { [task launch]; } @catch (NSException *e) {
        bsocr_log([NSString stringWithFormat:
            @"ocr host spawn failed %@", e.reason]);
        return NO;
    }
    g_bsocr_host = task;
    g_bsocr_host_in = inPipe.fileHandleForWriting;
    g_bsocr_host_out = outPipe.fileHandleForReading;
    bsocr_log([NSString stringWithFormat:
        @"ocr host spawned pid=%d", task.processIdentifier]);
    return YES;
}
/* 发一请求收响应；失败返回 nil（调用方杀进程重试） */
static NSData *bsocr_host_roundtrip(uint8_t cmd, NSData *payload,
                                    double timeout_s) {
    if (!bsocr_host_ensure()) return nil;
    int wfd = g_bsocr_host_in.fileDescriptor;
    int rfd = g_bsocr_host_out.fileDescriptor;
    uint32_t len = (uint32_t)payload.length;
    if (!bsocr_write_full(wfd, &cmd, 1) ||
        !bsocr_write_full(wfd, &len, 4) ||
        (len && !bsocr_write_full(wfd, payload.bytes, len)))
        return nil;
    uint32_t rlen = 0;
    if (!bsocr_read_full(rfd, &rlen, 4, timeout_s)) return nil;
    if (rlen > 64 * 1024 * 1024) return nil;
    NSMutableData *resp = [NSMutableData dataWithLength:rlen];
    if (rlen && !bsocr_read_full(rfd, resp.mutableBytes, rlen, 30))
        return nil;
    return resp;
}
static int bsocr_recognize_via_host(const uint8_t *imageBytes,
                    size_t imageLen, uint8_t *out, size_t outCap,
                    size_t *outLen, int64_t *confMilli,
                    int64_t *observations) {
    if (!g_bsocr_host_lock) g_bsocr_host_lock = [[NSLock alloc] init];
    [g_bsocr_host_lock lock];
    NSData *payload = [NSData dataWithBytes:imageBytes length:imageLen];
    NSData *resp = nil;
    for (int attempt = 0; attempt < 2 && !resp; attempt++) {
        resp = bsocr_host_roundtrip('R', payload, 90);
        if (!resp) {
            bsocr_log([NSString stringWithFormat:
                @"ocr host roundtrip failed attempt=%d", attempt]);
            bsocr_host_kill(@"roundtrip failed");
        }
    }
    [g_bsocr_host_lock unlock];
    if (!resp || resp.length < 20) return -1;
    const uint8_t *b = resp.bytes;
    int32_t rc; int64_t conf, obs;
    memcpy(&rc, b, 4); memcpy(&conf, b + 4, 8); memcpy(&obs, b + 12, 8);
    if (confMilli) *confMilli = conf;
    if (observations) *observations = obs;
    size_t bodyLen = resp.length - 20;
    if (rc == 0) {
        if (bodyLen > outCap) return 3;
        if (bodyLen) memcpy(out, b + 20, bodyLen);
        if (outLen) *outLen = bodyLen;
    } else if (bodyLen) {
        g_bsocr_last_error = [[NSString alloc]
            initWithBytes:b + 20 length:bodyLen
                 encoding:NSUTF8StringEncoding];
    }
    return rc;
}
static int bsocr_warm_via_host(void) {
    if (!g_bsocr_host_lock) g_bsocr_host_lock = [[NSLock alloc] init];
    [g_bsocr_host_lock lock];
    NSData *resp = bsocr_host_roundtrip('W', [NSData data], 90);
    if (!resp) bsocr_host_kill(@"warm roundtrip failed");
    [g_bsocr_host_lock unlock];
    if (!resp || resp.length < 4) return -1;
    int32_t rc; memcpy(&rc, resp.bytes, 4);
    return rc;
}

/* 自动脱敏扫描入口: 子进程命令 D 优先(引擎坏死隔离同 OCR),
   子进程不可用回退进程内。rc: 0 ok(可 0 命中) 1 图无效
   2 Vision 错误 3 输出缓冲不足。 */
static int bsocr_redact_via_host(const uint8_t *imageBytes,
                    size_t imageLen, uint8_t *out, size_t outCap,
                    size_t *outLen) {
    if (!g_bsocr_host_lock) g_bsocr_host_lock = [[NSLock alloc] init];
    NSData *payload = [NSData dataWithBytes:imageBytes length:imageLen];
    for (int attempt = 0; attempt < 2; attempt++) {
        [g_bsocr_host_lock lock];
        NSData *resp = bsocr_host_roundtrip('D', payload, 90);
        if (!resp) bsocr_host_kill(@"redact roundtrip failed");
        [g_bsocr_host_lock unlock];
        if (!resp || resp.length < 4) {
            bsocr_log([NSString stringWithFormat:
                @"redact host roundtrip failed attempt=%d", attempt]);
            continue;
        }
        int32_t rc; memcpy(&rc, resp.bytes, 4);
        size_t bodyLen = resp.length - 4;
        if (rc == 2 && attempt == 0) {
            /* host 内 Vision 坏死: 杀掉重生再试一次 */
            bsocr_log(@"redact host vision error, respawn and retry");
            [g_bsocr_host_lock lock];
            bsocr_host_kill(@"redact vision error");
            [g_bsocr_host_lock unlock];
            continue;
        }
        if (rc == 0) {
            if (bodyLen > outCap) return 3;
            if (bodyLen) memcpy(out, (const uint8_t *)resp.bytes + 4, bodyLen);
            if (outLen) *outLen = bodyLen;
        } else if (bodyLen) {
            g_bsocr_last_error = [[NSString alloc]
                initWithBytes:(const uint8_t *)resp.bytes + 4
                       length:bodyLen encoding:NSUTF8StringEncoding];
        }
        return rc;
    }
    return -1;
}
int bsocr_redact_scan(const uint8_t *imageBytes, size_t imageLen,
                      uint8_t *out, size_t outCap, size_t *outLen) {
    NSDate *t0 = [NSDate date];
    int rc = bsocr_redact_via_host(imageBytes, imageLen, out, outCap, outLen);
    if (rc < 0) {
        bsocr_log(@"redact host unavailable, in-process fallback");
        rc = bsocr_redact_inner(imageBytes, imageLen, out, outCap, outLen);
    }
    bsocr_log([NSString stringWithFormat:
        @"redact done rc=%d ms=%.0f error=%@", rc,
        -[t0 timeIntervalSinceNow] * 1000,
        rc == 0 ? @"" : (g_bsocr_last_error ?: @"")]);
    bs_mem_relief("redact-done");
    return rc;
}

/* 识别入口包装：后台跑 + 主线程等，>4s 慢提示（同步 OCRSnap：
   只在真慢时提示，4s 阈值量出）、识别中菜单栏图标变沙漏、
   冷编译 >5s 后补偿预热两次、记上次耗时/字数。 */
int bsocr_recognize(const uint8_t *imageBytes, size_t imageLen,
                    uint8_t *out, size_t outCap, size_t *outLen,
                    int64_t *confMilli, int64_t *observations) {
    NSDate *t0 = [NSDate date];
    __block int rc = 2;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        rc = bsocr_recognize_via_host(imageBytes, imageLen, out, outCap,
                                      outLen, confMilli, observations);
        if (rc < 0) {
            bsocr_log(@"ocr host unavailable, in-process fallback");
            rc = bsocr_recognize_inner(imageBytes, imageLen, out, outCap,
                                       outLen, confMilli, observations);
        }
        dispatch_semaphore_signal(sem);
    });
    bs_app_set_ocr_busy(true);
    BOOL hinted = NO;
    while (dispatch_semaphore_wait(sem,
               dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) != 0) {
        if (!hinted && -[t0 timeIntervalSinceNow] > 4) {
            hinted = YES;
            NSString *msg = BS_L(
                @"系统回收了引擎编译缓存，正在重建，约需 20–40 秒…",
                @"Engine cache was purged by the system; rebuilding, ~20-40s…");
            bs_app_toast((const uint8_t *)msg.UTF8String,
                         strlen(msg.UTF8String));
            bsocr_log(@"ocr slow hint shown (>4s)");
        }
        /* 主线程泵事件让 toast/面板不冻结 */
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    bs_app_set_ocr_busy(false);
    double ms = -[t0 timeIntervalSinceNow] * 1000;
    g_bsocr_last_ms = ms;
    if (rc == 0 && outLen) {
        NSString *text = [[NSString alloc] initWithBytes:out
            length:*outLen encoding:NSUTF8StringEncoding];
        g_bsocr_last_chars = (long)text.length;
    }
    if (ms > 5000) {
        bsocr_log([NSString stringWithFormat:
            @"ocr cold compile %.0fms, compensation warmups scheduled", ms]);
        if (!g_bsocr_adaptive_until ||
            [g_bsocr_adaptive_until timeIntervalSinceNow] <= 0)
            g_bsocr_adaptive_until =
                [NSDate dateWithTimeIntervalSinceNow:600];
        for (int i = 0; i < 2; i++)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(1 + i * 5) * NSEC_PER_SEC),
                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                ^{ bsocr_warm_via_host(); });
    }
    bsocr_log([NSString stringWithFormat:
        @"ocr done rc=%d ms=%.0f chars=%ld error=%@",
        rc, ms, g_bsocr_last_chars,
        rc == 0 ? @"" : (g_bsocr_last_error ?: @"")]);
    if (rc == 2) {
        /* 引擎坏死：保存待识别图，自重启后自动补识别复制 */
        NSString *pending = [bsocr_support_dir()
            stringByAppendingPathComponent:@"pending-ocr.png"];
        NSData *png = [NSData dataWithBytes:imageBytes length:imageLen];
        if ([png writeToFile:pending atomically:YES])
            bsocr_log([NSString stringWithFormat:
                @"ocr pending image saved bytes=%zu for post-restart "
                @"recovery", imageLen]);
        bsocr_schedule_self_restart(@"real ocr status=2");
    } else if (rc == 0) {
        g_bsocr_consecutive_failures = 0;
        g_bsocr_last_error = nil;
    }
    bs_mem_relief("ocr-done"); /* 多倍率缩放图/模型临时页还系统 */
    return rc;
}

int bsocr_normalize_text(const uint8_t *in, size_t inLen,
                         uint8_t *out, size_t outCap, size_t *outLen) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:in length:inLen
                                                encoding:NSUTF8StringEncoding];
        if (!text) return 1;
        return bsocr_write_out(bsocr_normalize(text), out, outCap, outLen);
    }
}

// Reserved for the screenshot tool: put recognized text on the general pasteboard.
int bsocr_copy_to_clipboard(const uint8_t *in, size_t inLen) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:in length:inLen
                                                encoding:NSUTF8StringEncoding];
        if (!text) return 1;
        // Test hook: BSOCR_PASTEBOARD_NAME redirects to a named pasteboard so
        // verification never clobbers the user's general clipboard.
        const char *testName = getenv("BSOCR_PASTEBOARD_NAME");
        NSPasteboard *pasteboard = testName
            ? [NSPasteboard pasteboardWithName:@(testName)]
            : [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        return [pasteboard setString:text forType:NSPasteboardTypeString] ? 0 : 2;
    }
}
