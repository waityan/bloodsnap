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
    if (!ok || error) return nil;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    double confSum = 0;
    for (VNRecognizedTextObservation *obs in request.results) {
        VNRecognizedText *candidate = [obs topCandidates:1].firstObject;
        if (!candidate) continue;
        [lines addObject:candidate.string];
        confSum += candidate.confidence;
    }
    if (avgConf) *avgConf = request.results.count ? confSum / request.results.count : 0;
    return [lines componentsJoinedByString:@"\n"];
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
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSRegularExpression *trailing =
        [NSRegularExpression regularExpressionWithPattern:@"\\s+$" options:0 error:nil];
    for (NSString *line in [mapped componentsSeparatedByString:@"\n"]) {
        [lines addObject:[trailing stringByReplacingMatchesInString:line options:0
            range:NSMakeRange(0, line.length) withTemplate:@""]];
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
            NSMutableArray<NSArray<NSString *> *> *lineGroups = [NSMutableArray array];
            NSUInteger maxLines = 0;
            for (NSString *vote in kept) {
                NSArray<NSString *> *lines = [vote componentsSeparatedByString:@"\n"];
                [lineGroups addObject:lines];
                maxLines = MAX(maxLines, lines.count);
            }
            NSMutableArray<NSString *> *mergedLines = [NSMutableArray array];
            for (NSUInteger li = 0; li < maxLines; li++) {
                NSMutableDictionary<NSString *, NSNumber *> *tally = [NSMutableDictionary dictionary];
                NSMutableDictionary<NSString *, NSNumber *> *firstSeen = [NSMutableDictionary dictionary];
                NSMutableDictionary<NSString *, NSNumber *> *confSum = [NSMutableDictionary dictionary];
                for (NSUInteger vi = 0; vi < lineGroups.count; vi++) {
                    if (li >= lineGroups[vi].count) continue;
                    NSString *line = lineGroups[vi][li];
                    tally[line] = @(tally[line].integerValue + 1);
                    confSum[line] = @(confSum[line].doubleValue + keptConfs[vi].doubleValue);
                    if (!firstSeen[line]) firstSeen[line] = @(vi);
                }
                // Tie-break by summed vote confidence, then earliest scale.
                // Deviation from OCRSnap v1.0.2 (earliest only): a flipped/
                // garbled scale vote carries low confidence (observed 0.5 vs
                // 1.0 for correct scales) and must not win a 1-1-1 tie.
                BOOL tieConf = getenv("BSOCR_TIE_EARLIEST") == NULL;
                NSString *winner = nil;
                for (NSString *line in tally) {
                    if (!winner ||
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
