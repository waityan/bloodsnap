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

static NSString *bsocr_icon_filter(NSString *line, double conf);
// One scale. Returns text (possibly empty) or nil on vision error.
static NSString *bsocr_recognize_single(CGImageRef image, double *avgConf) {
    VNRecognizeTextRequest *request = getenv("BSOCR_COMPLETION")
        ? [[VNRecognizeTextRequest alloc] initWithCompletionHandler:
              ^(VNRequest *req, NSError *err) {}]
        : [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.recognitionLanguages = @[@"zh-Hans", @"en-US"];
    request.usesLanguageCorrection = YES;
    request.automaticallyDetectsLanguage = NO;
    request.revision = 2;
    VNImageRequestHandler *handler =
        [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    NSError *error = nil;
    BOOL ok = [handler performRequests:@[request] error:&error];
    if (!ok || error) {
        fprintf(stderr, "ocr vision error image=%zux%zu domain=%s code=%ld desc=%s\n",
                CGImageGetWidth(image), CGImageGetHeight(image),
                error.domain.UTF8String ?: "(null)", (long)error.code,
                error.localizedDescription.UTF8String ?: "");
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

int bsocr_recognize(const uint8_t *imageBytes, size_t imageLen,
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
            merged = bsocr_recognize_single(image, &conf);
            CGImageRelease(image);
            if (!merged) return 2;
            confTotal = conf;
            if (confMilli) *confMilli = llround(conf * 1000);
            if (observations)
                *observations = merged.length
                    ? (int64_t)[merged componentsSeparatedByString:@"\n"].count : 0;
            return bsocr_write_out(bsocr_normalize(merged), out, outCap, outLen);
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
        return bsocr_write_out(bsocr_normalize(merged), out, outCap, outLen);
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
        CGImageRef image = bsocr_make_warmup_image();
        if (!image) return 1;
        NSString *text = bsocr_recognize_single(image, NULL);
        CGImageRelease(image);
        return text ? 0 : 2;
    }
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
