/* bs_shim.m — 截图外壳 ObjC shim:Carbon 全局快捷键 / 框选浮层 /
 * ScreenCaptureKit 抓图 / 剪贴板与保存 / 快捷键录制设置窗 / 配置落盘。
 * 编译:clang -fobjc-arc -mmacosx-version-min=15.0
 *       -framework AppKit -framework Carbon -framework ScreenCaptureKit
 * 纪律:本文件任何函数被调用前不弹 TCC;只有 bs_capture_* 首次调用触发
 * 系统「屏幕录制」授权(用户最后一步)。快捷键注册零授权。
 */
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include "bs_capture.h"
#include <string.h>
#include <unistd.h>

/* ================= 快捷键注册(Carbon) ================= */

static EventHotKeyRef g_hotkey_refs[BS_ACTION_COUNT];
static EventHandlerRef g_hotkey_handler = NULL;
static BSHotkeyCallback g_hotkey_cb = NULL;
static void *g_hotkey_ctx = NULL;

static uint32_t bs_mods_to_carbon(uint32_t mods) {
    uint32_t out = 0;
    if (mods & BS_MOD_CMD)   out |= cmdKey;
    if (mods & BS_MOD_SHIFT) out |= shiftKey;
    if (mods & BS_MOD_OPT)   out |= optionKey;
    if (mods & BS_MOD_CTRL)  out |= controlKey;
    return out;
}
static uint32_t ns_mods_to_bs(NSEventModifierFlags flags) {
    uint32_t out = 0;
    if (flags & NSEventModifierFlagCommand) out |= BS_MOD_CMD;
    if (flags & NSEventModifierFlagShift)   out |= BS_MOD_SHIFT;
    if (flags & NSEventModifierFlagOption)  out |= BS_MOD_OPT;
    if (flags & NSEventModifierFlagControl) out |= BS_MOD_CTRL;
    return out;
}

static OSStatus bs_hotkey_event_handler(EventHandlerCallRef next,
                                        EventRef event, void *user) {
    (void)next; (void)user;
    EventHotKeyID hot_id;
    OSStatus err = GetEventParameter(event, kEventParamDirectObject,
                                     typeEventHotKeyID, NULL,
                                     sizeof(hot_id), NULL, &hot_id);
    if (err == noErr && hot_id.signature == 'BSNP' &&
        hot_id.id >= 1 && hot_id.id <= BS_ACTION_COUNT && g_hotkey_cb) {
        g_hotkey_cb((int)hot_id.id - 1, g_hotkey_ctx);
    }
    return noErr;
}

int bs_hotkeys_register_all(const BSHotkeyTable *table,
                            BSHotkeyCallback cb, void *ctx,
                            int32_t *status_out) {
    bs_hotkeys_unregister_all();
    g_hotkey_cb = cb;
    g_hotkey_ctx = ctx;
    if (!g_hotkey_handler) {
        EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
        InstallEventHandler(GetApplicationEventTarget(),
                            bs_hotkey_event_handler, 1, &spec, NULL,
                            &g_hotkey_handler);
    }
    int ok = 0;
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        EventHotKeyID hot_id = { 'BSNP', (UInt32)(i + 1) };
        OSStatus err = RegisterEventHotKey(
            table->chords[i].keycode,
            bs_mods_to_carbon(table->chords[i].modifiers),
            hot_id, GetApplicationEventTarget(), 0, &g_hotkey_refs[i]);
        if (status_out) status_out[i] = (int32_t)err;
        if (err == noErr) ok++;
        else g_hotkey_refs[i] = NULL;
    }
    return ok;
}

void bs_hotkeys_unregister_all(void) {
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (g_hotkey_refs[i]) {
            UnregisterEventHotKey(g_hotkey_refs[i]);
            g_hotkey_refs[i] = NULL;
        }
    }
}

/* ================= 配置持久化 ================= */

int bs_default_config_path(char *buf, size_t buf_len) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodSnap/config.json"];
    const char *utf8 = path.UTF8String;
    size_t n = strlen(utf8);
    if (n + 1 > buf_len) return -1;
    memcpy(buf, utf8, n + 1);
    return (int)n;
}

int bs_hotkeys_load_config(const char *path, BSHotkeyTable *table) {
    bs_hotkeys_defaults(table);
    NSString *ns_path = [NSString stringWithUTF8String:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:ns_path]) return 1;
    NSError *err = nil;
    NSString *text = [NSString stringWithContentsOfFile:ns_path
                                               encoding:NSUTF8StringEncoding
                                                  error:&err];
    if (!text) return -1;
    return bs_hotkeys_parse(text.UTF8String, table);
}

int bs_hotkeys_save_config(const char *path, const BSHotkeyTable *table) {
    char json[512];
    if (bs_hotkeys_serialize(table, json, sizeof(json)) < 0) return -1;
    NSString *ns_path = [NSString stringWithUTF8String:path];
    NSString *dir = [ns_path stringByDeletingLastPathComponent];
    NSError *err = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil error:&err];
    if (err) return -1;
    BOOL ok = [[NSString stringWithUTF8String:json]
        writeToFile:ns_path atomically:YES
           encoding:NSUTF8StringEncoding error:&err];
    return ok ? 0 : -1;
}

/* ================= 剪贴板 / 保存 ================= */

bool bs_png_copy_to_clipboard(const uint8_t *png, size_t png_len) {
    if (!png || png_len == 0) return false;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    NSData *data = [NSData dataWithBytes:png length:png_len];
    return [pb setData:data forType:NSPasteboardTypePNG];
}

bool bs_png_save_to_file(const uint8_t *png, size_t png_len, const char *path,
                         char *out_path, size_t out_path_len) {
    if (!png || png_len == 0) return false;
    NSString *ns_path;
    if (path) {
        ns_path = [NSString stringWithUTF8String:path];
    } else {
        NSString *dir = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Pictures/BloodSnap"];
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyyMMdd-HHmmss";
        NSString *base = [NSString stringWithFormat:@"shot-%@",
                          [fmt stringFromDate:[NSDate date]]];
        ns_path = [dir stringByAppendingPathComponent:
                   [base stringByAppendingPathExtension:@"png"]];
        int suffix = 2;
        while ([[NSFileManager defaultManager] fileExistsAtPath:ns_path]) {
            ns_path = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%d.png", base, suffix++]];
        }
    }
    NSError *err = nil;
    [[NSFileManager defaultManager]
        createDirectoryAtPath:[ns_path stringByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) return false;
    NSData *data = [NSData dataWithBytes:png length:png_len];
    if (![data writeToFile:ns_path atomically:YES]) return false;
    if (out_path && out_path_len > 0) {
        const char *utf8 = ns_path.UTF8String;
        size_t n = strlen(utf8);
        if (n + 1 > out_path_len) return false;
        memcpy(out_path, utf8, n + 1);
    }
    return true;
}

/* ================= ScreenCaptureKit 抓图 ================= */

static void bs_capture_display_rect(uint32_t display_id, BSRect rect_points,
                                    double scale,
                                    BSCaptureCallback cb, void *ctx) {
    [SCShareableContent getShareableContentWithCompletionHandler:
        ^(SCShareableContent *content, NSError *error) {
        if (error || !content) {
            NSString *msg = error.localizedDescription ?: @"无可共享内容";
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(NULL, 0, msg.UTF8String, ctx);
            });
            return;
        }
        SCDisplay *display = nil;
        for (SCDisplay *d in content.displays)
            if (d.displayID == display_id) { display = d; break; }
        if (!display) display = content.displays.firstObject;
        if (!display) {
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(NULL, 0, "找不到显示器", ctx);
            });
            return;
        }
        /* 排除本程序全部窗口(浮层/贴图/设置窗都不进截图) */
        NSMutableArray<SCWindow *> *own = [NSMutableArray array];
        pid_t pid = getpid();
        for (SCWindow *w in content.windows)
            if (w.owningApplication.processID == pid) [own addObject:w];
        SCContentFilter *filter =
            [[SCContentFilter alloc] initWithDisplay:display
                                    excludingWindows:own];
        SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
        BSIntRect px = bs_rect_to_pixels(rect_points, scale);
        config.sourceRect = CGRectMake(rect_points.x, rect_points.y,
                                       rect_points.w, rect_points.h);
        config.width = (size_t)px.w;
        config.height = (size_t)px.h;
        config.showsCursor = NO;
        [SCScreenshotManager captureImageWithFilter:filter
                                      configuration:config
                                  completionHandler:
            ^(CGImageRef image, NSError *cap_error) {
            NSData *png = nil;
            NSString *msg = nil;
            if (image) {
                NSBitmapImageRep *rep =
                    [[NSBitmapImageRep alloc] initWithCGImage:image];
                png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                        properties:@{}];
                if (!png) msg = @"PNG 编码失败";
            } else {
                msg = cap_error.localizedDescription ?: @"抓图失败";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (png) cb(png.bytes, png.length, NULL, ctx);
                else cb(NULL, 0, msg.UTF8String, ctx);
            });
        }];
    }];
}

void bs_capture_rect_png(uint32_t display_id, BSRect rect_points, double scale,
                         BSCaptureCallback cb, void *ctx) {
    bs_capture_display_rect(display_id, rect_points, scale, cb, ctx);
}

static NSScreen *bs_screen_under_mouse(void) {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *screen in [NSScreen screens])
        if (NSPointInRect(mouse, screen.frame)) return screen;
    return [NSScreen mainScreen];
}
static uint32_t bs_display_id_of_screen(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

void bs_capture_fullscreen_png(BSCaptureCallback cb, void *ctx) {
    NSScreen *screen = bs_screen_under_mouse();
    BSRect rect = {0, 0, screen.frame.size.width, screen.frame.size.height};
    bs_capture_display_rect(bs_display_id_of_screen(screen), rect,
                            screen.backingScaleFactor, cb, ctx);
}

/* ================= 框选浮层 ================= */

@class BSOverlayView;
static NSPanel *g_overlay_panel = nil;
static BSOverlayView *g_overlay_view = nil;
static BSOverlayCallback g_overlay_cb = NULL;
static void *g_overlay_ctx = NULL;
static uint32_t g_overlay_display_id = 0;
static double g_overlay_scale = 1;

@interface BSOverlayView : NSView
@property (nonatomic) BSRect selection;      /* 显示器内点坐标,左上原点 */
@property (nonatomic) BOOL hasSelection;
@property (nonatomic) BSRect hoverWindow;    /* 悬停窗口高亮(无选区时) */
@property (nonatomic) BOOL hasHoverWindow;
@property (nonatomic, strong) NSMutableArray<NSButton *> *toolbar;
@end

@implementation BSOverlayView {
    NSPoint _dragStartView;   /* 视图坐标(左下原点) */
    BSRect _dragStartSel;
    int _dragHandle;          /* -2=新建选区,-1=无,>=0 手柄/移动 */
    BOOL _dragMoved;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isFlipped { return NO; }

/* 视图点 -> 显示器左上原点点 */
- (BSPoint)toDisplayPoint:(NSPoint)p {
    return (BSPoint){ p.x, self.bounds.size.height - p.y };
}
- (NSRect)viewRectFromDisplay:(BSRect)r {
    return NSMakeRect(r.x, self.bounds.size.height - r.y - r.h, r.w, r.h);
}
- (BSRect)displayBounds {
    return (BSRect){0, 0, self.bounds.size.width, self.bounds.size.height};
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _dragHandle = -1;
        self.toolbar = [NSMutableArray array];
        NSArray<NSString *> *titles =
            @[@"复制", @"保存", @"贴图", @"标注", @"OCR", @"长截图", @"取消"];
        int actions[] = {BS_OVERLAY_COPY, BS_OVERLAY_SAVE, BS_OVERLAY_PIN,
                         BS_OVERLAY_ANNOTATE, BS_OVERLAY_OCR, BS_OVERLAY_LONG,
                         BS_OVERLAY_CANCEL};
        for (NSUInteger i = 0; i < titles.count; i++) {
            NSButton *btn = [NSButton buttonWithTitle:titles[i]
                                               target:self
                                               action:@selector(toolbarClicked:)];
            btn.bezelStyle = NSBezelStyleRounded;
            btn.controlSize = NSControlSizeSmall;
            btn.tag = actions[i];
            btn.hidden = YES;
            [self addSubview:btn];
            [self.toolbar addObject:btn];
        }
    }
    return self;
}

- (void)layoutToolbar {
    BOOL show = self.hasSelection && bs_rect_is_valid(self.selection);
    CGFloat total_w = 0;
    for (NSButton *btn in self.toolbar) {
        [btn sizeToFit];
        total_w += btn.frame.size.width + 6;
    }
    total_w -= 6;
    NSRect sel = [self viewRectFromDisplay:self.selection];
    CGFloat x = sel.origin.x + sel.size.width - total_w;
    CGFloat y = sel.origin.y - 34;               /* 选区下方 */
    if (y < 8) y = sel.origin.y + sel.size.height + 8; /* 贴底改上方 */
    x = MAX(8, MIN(x, self.bounds.size.width - total_w - 8));
    for (NSButton *btn in self.toolbar) {
        btn.hidden = !show;
        if (show) {
            NSRect f = btn.frame;
            f.origin = NSMakePoint(x, y);
            btn.frame = f;
            x += f.size.width + 6;
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    /* 全屏压暗,选区挖空 */
    NSBezierPath *dim = [NSBezierPath bezierPathWithRect:self.bounds];
    if (self.hasSelection && bs_rect_is_valid(self.selection)) {
        [dim appendBezierPathWithRect:[self viewRectFromDisplay:self.selection]];
        dim.windingRule = NSWindingRuleEvenOdd;
    }
    [[NSColor colorWithWhite:0 alpha:0.35] setFill];
    [dim fill];

    if (!self.hasSelection && self.hasHoverWindow) {
        NSRect r = [self viewRectFromDisplay:self.hoverWindow];
        [[NSColor colorWithWhite:1 alpha:0.12] setFill];
        NSRectFill(r);
        [[NSColor systemBlueColor] setStroke];
        NSBezierPath *p = [NSBezierPath bezierPathWithRect:NSInsetRect(r, 1, 1)];
        p.lineWidth = 2;
        [p stroke];
    }
    if (self.hasSelection && bs_rect_is_valid(self.selection)) {
        NSRect r = [self viewRectFromDisplay:self.selection];
        [[NSColor systemBlueColor] setStroke];
        NSBezierPath *p = [NSBezierPath bezierPathWithRect:NSInsetRect(r, 0.5, 0.5)];
        p.lineWidth = 1.5;
        [p stroke];
        /* 八手柄 */
        CGFloat xs[3] = {r.origin.x, r.origin.x + r.size.width / 2,
                         r.origin.x + r.size.width};
        CGFloat ys[3] = {r.origin.y, r.origin.y + r.size.height / 2,
                         r.origin.y + r.size.height};
        [[NSColor whiteColor] setFill];
        [[NSColor systemBlueColor] setStroke];
        for (int row = 0; row < 3; row++)
            for (int col = 0; col < 3; col++) {
                if (row == 1 && col == 1) continue;
                NSRect h = NSMakeRect(xs[col] - 4, ys[row] - 4, 8, 8);
                NSBezierPath *hp = [NSBezierPath bezierPathWithRect:h];
                [hp fill];
                [hp stroke];
            }
        /* 尺寸提示:点 + 像素 */
        BSIntRect px = bs_rect_to_pixels(self.selection, g_overlay_scale);
        NSString *label = [NSString stringWithFormat:@"%d × %d px",
                           px.w, px.h];
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12
                                                                  weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor whiteColor],
            NSBackgroundColorAttributeName: [NSColor colorWithWhite:0 alpha:0.65],
        };
        NSSize size = [label sizeWithAttributes:attrs];
        CGFloat ly = r.origin.y + r.size.height + 6;
        if (ly + size.height > self.bounds.size.height - 4)
            ly = r.origin.y + r.size.height - size.height - 6;
        [label drawAtPoint:NSMakePoint(r.origin.x + 2, ly) withAttributes:attrs];
    }
}

/* 悬停窗口:CGWindowList 前到后,取含鼠标的第一个普通窗口( bounds 无需 TCC) */
- (void)updateHoverWindow:(NSPoint)viewPoint {
    self.hasHoverWindow = NO;
    if (self.hasSelection) return;
    BSPoint dp = [self toDisplayPoint:viewPoint];
    CGRect disp_bounds = CGDisplayBounds(g_overlay_display_id);
    CGPoint cg_point = CGPointMake(disp_bounds.origin.x + dp.x,
                                   disp_bounds.origin.y + dp.y);
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!list) return;
    pid_t pid = getpid();
    for (NSDictionary *info in (__bridge NSArray *)list) {
        if ([info[(id)kCGWindowLayer] intValue] != 0) continue;
        if ([info[(id)kCGWindowOwnerPID] intValue] == pid) continue;
        if ([info[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation(
                (__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &bounds))
            continue;
        if (bounds.size.width < 50 || bounds.size.height < 50) continue;
        /* 跳过近全屏窗口(桌面/Finder 背景) */
        if (bounds.size.width > disp_bounds.size.width * 0.99 &&
            bounds.size.height > disp_bounds.size.height * 0.99) continue;
        if (!CGRectContainsPoint(bounds, cg_point)) continue;
        self.hoverWindow = (BSRect){
            bounds.origin.x - disp_bounds.origin.x,
            bounds.origin.y - disp_bounds.origin.y,
            bounds.size.width, bounds.size.height};
        self.hoverWindow = bs_rect_clamp(self.hoverWindow,
                                         [self displayBounds], 1);
        self.hasHoverWindow = YES;
        break;
    }
    CFRelease(list);
}

- (void)mouseMoved:(NSEvent *)event {
    if (_dragHandle != -1) return;
    [self updateHoverWindow:[self convertPoint:event.locationInWindow
                                      fromView:nil]];
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    _dragStartView = p;
    _dragMoved = NO;
    if (self.hasSelection) {
        int hit = bs_hit_handle(self.selection, [self toDisplayPoint:p], 8);
        if (hit != BS_HANDLE_NONE) {
            _dragHandle = hit;
            _dragStartSel = self.selection;
            return;
        }
    }
    _dragHandle = -2; /* 新建 */
    _dragStartSel = (BSRect){0, 0, 0, 0};
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    double dx = p.x - _dragStartView.x;
    double dy_view = p.y - _dragStartView.y;
    if (fabs(dx) + fabs(dy_view) > 3) _dragMoved = YES;
    /* 视图 y 向上,显示器 y 向下 */
    if (_dragHandle == -2) {
        BSPoint a = [self toDisplayPoint:_dragStartView];
        BSPoint b = [self toDisplayPoint:p];
        self.selection = bs_rect_clamp(
            bs_rect_normalize(a.x, a.y, b.x, b.y), [self displayBounds], 1);
        self.hasSelection = bs_rect_is_valid(self.selection);
    } else if (_dragHandle >= 0) {
        self.selection = bs_rect_resize(_dragStartSel, _dragHandle,
                                        dx, -dy_view,
                                        [self displayBounds], 4);
    }
    [self layoutToolbar];
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (_dragHandle == -2 && !_dragMoved && self.hasHoverWindow) {
        self.selection = self.hoverWindow; /* 单击选整窗 */
        self.hasSelection = YES;
    } else if (self.hasSelection &&
               (self.selection.w < 4 || self.selection.h < 4)) {
        self.hasSelection = NO; /* 太小视为误点 */
    }
    _dragHandle = -1;
    [self layoutToolbar];
    [self setNeedsDisplay:YES];
}

- (void)finishWithAction:(int)action {
    BSRect rect = self.hasSelection ? self.selection : (BSRect){0, 0, 0, 0};
    BSOverlayCallback cb = g_overlay_cb;
    void *ctx = g_overlay_ctx;
    bs_overlay_close();
    if (cb) cb(action, rect, g_overlay_display_id, g_overlay_scale, ctx);
}

- (void)toolbarClicked:(NSButton *)sender {
    [self finishWithAction:(int)sender.tag];
}

- (void)keyDown:(NSEvent *)event {
    double step = (event.modifierFlags & NSEventModifierFlagShift) ? 10 : 1;
    switch (event.keyCode) {
        case 53: /* Esc */
            [self finishWithAction:BS_OVERLAY_CANCEL];
            return;
        case 36: /* Return = 复制 */
            if (self.hasSelection) [self finishWithAction:BS_OVERLAY_COPY];
            return;
        case 123: case 124: case 125: case 126: { /* 方向键微移 */
            if (!self.hasSelection) return;
            double dx = event.keyCode == 123 ? -step :
                        event.keyCode == 124 ? step : 0;
            double dy = event.keyCode == 126 ? -step :
                        event.keyCode == 125 ? step : 0;
            self.selection = bs_rect_nudge(self.selection, dx, dy,
                                           [self displayBounds]);
            [self layoutToolbar];
            [self setNeedsDisplay:YES];
            return;
        }
        case 51: /* Delete 清除选区重选 */
            self.hasSelection = NO;
            [self layoutToolbar];
            [self setNeedsDisplay:YES];
            return;
        default:
            [super keyDown:event];
    }
}
@end

bool bs_overlay_is_open(void) { return g_overlay_panel != nil; }

void bs_overlay_close(void) {
    [g_overlay_panel orderOut:nil];
    g_overlay_panel = nil;
    g_overlay_view = nil;
    g_overlay_cb = NULL;
    g_overlay_ctx = NULL;
}

bool bs_overlay_show(BSOverlayCallback cb, void *ctx) {
    if (g_overlay_panel) return false;
    NSScreen *screen = bs_screen_under_mouse();
    g_overlay_display_id = bs_display_id_of_screen(screen);
    g_overlay_scale = screen.backingScaleFactor;
    g_overlay_cb = cb;
    g_overlay_ctx = ctx;
    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:screen.frame
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.level = NSScreenSaverWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary;
    panel.backgroundColor = [NSColor clearColor];
    panel.opaque = NO;
    panel.hasShadow = NO;
    panel.acceptsMouseMovedEvents = YES;
    BSOverlayView *view =
        [[BSOverlayView alloc] initWithFrame:NSMakeRect(0, 0,
            screen.frame.size.width, screen.frame.size.height)];
    panel.contentView = view;
    g_overlay_panel = panel;
    g_overlay_view = view;
    [NSApp activateIgnoringOtherApps:YES];
    [panel makeKeyAndOrderFront:nil];
    [panel makeFirstResponder:view];
    return true;
}

/* ================= 快捷键录制设置窗 ================= */

@interface BSHotkeyRecorderButton : NSButton
@property (nonatomic) int actionId;
@property (nonatomic, copy) void (^onRecord)(int action, BSChord chord);
@property (nonatomic, copy) NSString *boundTitle;
@end

@implementation BSHotkeyRecorderButton {
    BOOL _recording;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    _recording = YES;
    self.title = @"请按下组合键…(Esc 取消)";
    [self.window makeFirstResponder:self];
}
- (void)cancelRecording {
    _recording = NO;
    self.title = self.boundTitle ?: @"";
}
- (void)keyDown:(NSEvent *)event {
    if (!_recording) { [super keyDown:event]; return; }
    if (event.keyCode == 53) { [self cancelRecording]; return; }
    /* 纯修饰键按下不算组合,等主键 */
    if (event.keyCode >= 54 && event.keyCode <= 63) return;
    BSChord chord = { event.keyCode,
                      ns_mods_to_bs(event.modifierFlags) };
    _recording = NO;
    if (self.onRecord) self.onRecord(self.actionId, chord);
}
@end

@interface BSHotkeySettingsController : NSObject
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSMutableArray<BSHotkeyRecorderButton *> *recorders;
@property (nonatomic, strong) NSMutableArray<NSTextField *> *statuses;
@property (nonatomic) BSHotkeyTable *table;
@property (nonatomic) BSHotkeyCallback hotkeyCb;
@property (nonatomic) void *hotkeyCtx;
@property (nonatomic) BSHotkeyChangeCallback onChange;
@property (nonatomic) void *changeCtx;
@end

@implementation BSHotkeySettingsController

- (void)refreshTitles {
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        char buf[64];
        bs_chord_format_display(self.table->chords[i], buf, sizeof(buf));
        NSString *title = [NSString stringWithUTF8String:buf];
        self.recorders[i].boundTitle = title;
        self.recorders[i].title = title;
    }
}

- (void)setStatus:(int)action text:(NSString *)text color:(NSColor *)color {
    self.statuses[action].stringValue = text;
    self.statuses[action].textColor = color;
}

/* 变更成功后统一:重注册 + 落盘 + 回调。注册被占则回滚旧键位。 */
- (BOOL)applyTableWithRollback:(BSHotkeyTable)old action:(int)action {
    int32_t statuses[BS_ACTION_COUNT];
    bs_hotkeys_register_all(self.table, self.hotkeyCb, self.hotkeyCtx,
                            statuses);
    if (statuses[action] != 0) {
        *self.table = old;
        bs_hotkeys_register_all(self.table, self.hotkeyCb, self.hotkeyCtx,
                                NULL);
        [self refreshTitles];
        [self setStatus:action
                   text:[NSString stringWithFormat:
                         @"该组合已被其他程序占用(错误 %d),已保留原键位",
                         statuses[action]]
                  color:[NSColor systemRedColor]];
        return NO;
    }
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) > 0)
        bs_hotkeys_save_config(path, self.table);
    [self refreshTitles];
    if (self.onChange) self.onChange(self.table, self.changeCtx);
    return YES;
}

- (void)recordAction:(int)action chord:(BSChord)chord {
    BSHotkeyTable old = *self.table;
    int rc = bs_hotkey_set(self.table, action, chord);
    if (rc != 0) {
        [self refreshTitles];
        NSString *reason;
        if (rc == 1) {
            int other = bs_hotkey_find_conflict(self.table, action, chord);
            reason = [NSString stringWithFormat:@"与「%s」冲突,未修改",
                      bs_action_name(other)];
        } else if (rc == 2) {
            reason = [NSString stringWithFormat:@"与%s冲突,未修改",
                      bs_chord_system_conflict(chord)];
        } else {
            reason = [NSString stringWithUTF8String:
                      bs_chord_validate(chord) ?: "不合法组合"];
        }
        [self setStatus:action text:reason color:[NSColor systemRedColor]];
        return;
    }
    if ([self applyTableWithRollback:old action:action])
        [self setStatus:action text:@"已保存"
                  color:[NSColor systemGreenColor]];
}

- (void)resetDefaults:(id)sender {
    (void)sender;
    BSHotkeyTable old = *self.table;
    bs_hotkeys_reset_defaults(self.table);
    int32_t statuses[BS_ACTION_COUNT];
    bs_hotkeys_register_all(self.table, self.hotkeyCb, self.hotkeyCtx,
                            statuses);
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) > 0)
        bs_hotkeys_save_config(path, self.table);
    [self refreshTitles];
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (statuses[i] != 0)
            [self setStatus:i
                       text:[NSString stringWithFormat:
                             @"默认键被其他程序占用(错误 %d)", statuses[i]]
                      color:[NSColor systemOrangeColor]];
        else
            [self setStatus:i text:@"已恢复默认"
                      color:[NSColor systemGreenColor]];
    }
    (void)old;
    if (self.onChange) self.onChange(self.table, self.changeCtx);
}
@end

static BSHotkeySettingsController *g_settings = nil;

void bs_show_hotkey_settings(BSHotkeyTable *table, BSHotkeyCallback hotkey_cb,
                             void *hotkey_ctx,
                             BSHotkeyChangeCallback on_change,
                             void *change_ctx) {
    if (!g_settings) g_settings = [[BSHotkeySettingsController alloc] init];
    BSHotkeySettingsController *c = g_settings;
    c.table = table;
    c.hotkeyCb = hotkey_cb;
    c.hotkeyCtx = hotkey_ctx;
    c.onChange = on_change;
    c.changeCtx = change_ctx;
    if (c.window) {
        [c refreshTitles];
        [NSApp activateIgnoringOtherApps:YES];
        [c.window makeKeyAndOrderFront:nil];
        return;
    }
    CGFloat width = 520, row_h = 36;
    CGFloat height = row_h * BS_ACTION_COUNT + 84;
    NSWindow *window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, width, height)
                  styleMask:NSWindowStyleMaskTitled |
                            NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = @"快捷键设置";
    window.releasedWhenClosed = NO;
    NSView *content = window.contentView;
    NSTextField *hint = [NSTextField labelWithString:
        @"点右侧按钮后按下新组合键即绑定;冲突会提示且不覆盖原键位。"];
    hint.frame = NSMakeRect(16, height - 36, width - 32, 20);
    hint.textColor = [NSColor secondaryLabelColor];
    [content addSubview:hint];

    c.recorders = [NSMutableArray array];
    c.statuses = [NSMutableArray array];
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        CGFloat y = height - 72 - i * row_h;
        NSTextField *label = [NSTextField
            labelWithString:[NSString stringWithUTF8String:
                             bs_action_name(i)]];
        label.frame = NSMakeRect(16, y, 130, 24);
        [content addSubview:label];

        BSHotkeyRecorderButton *btn =
            [[BSHotkeyRecorderButton alloc] initWithFrame:
                NSMakeRect(154, y - 2, 150, 28)];
        btn.bezelStyle = NSBezelStyleRounded;
        btn.actionId = i;
        __weak BSHotkeySettingsController *weak_c = c;
        btn.onRecord = ^(int action, BSChord chord) {
            [weak_c recordAction:action chord:chord];
        };
        [content addSubview:btn];
        [c.recorders addObject:btn];

        NSTextField *status = [NSTextField labelWithString:@""];
        status.frame = NSMakeRect(314, y, width - 330, 24);
        status.font = [NSFont systemFontOfSize:11];
        [content addSubview:status];
        [c.statuses addObject:status];
    }
    NSButton *reset = [NSButton buttonWithTitle:@"恢复默认"
                                         target:c
                                         action:@selector(resetDefaults:)];
    reset.bezelStyle = NSBezelStyleRounded;
    reset.frame = NSMakeRect(16, 14, 110, 28);
    [content addSubview:reset];

    c.window = window;
    [c refreshTitles];
    [window center];
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
}
