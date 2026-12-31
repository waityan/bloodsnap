/* bs_opaque_button.m — 见 bs_opaque_button.h。所有颜色 alpha=1。 */
#import "bs_opaque_button.h"

static NSColor *BSRGB(int r, int g, int b) {
    return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0
                                blue:b / 255.0 alpha:1.0];
}

@implementation BSOpaqueButton {
    BOOL _hovering;
}

+ (instancetype)buttonWithFrame:(NSRect)frame
                          title:(NSString *)title
                         target:(id)target
                         action:(SEL)action {
    BSOpaqueButton *b = [[self alloc] initWithFrame:frame];
    b.title = title ?: @"";
    b.target = target;
    b.action = action;
    return b;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.bordered = NO;               /* 不走原生半透明 bezel */
        self.focusRingType = NSFocusRingTypeNone; /* 自绘焦点环 */
        self.wantsLayer = NO;
    }
    return self;
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        self.bordered = NO;
        self.focusRingType = NSFocusRingTypeNone;
    }
    return self;
}
- (BOOL)isOpaque { return YES; }
- (NSSize)intrinsicContentSize {
    NSAttributedString *t = self.attributedTitle.length > 0
        ? self.attributedTitle
        : [[NSAttributedString alloc] initWithString:self.title ?: @""
            attributes:@{NSFontAttributeName:
                self.font ?: [NSFont systemFontOfSize:13]}];
    NSSize sz = t.size;
    return NSMakeSize(ceil(sz.width) + 28, MAX(ceil(sz.height) + 14, 26));
}
- (void)sizeToFit {
    NSSize sz = [self intrinsicContentSize];
    NSRect f = self.frame;
    f.size.width = sz.width;
    f.size.height = MAX(f.size.height, sz.height);
    self.frame = f;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in [self.trackingAreas copy])
        [self removeTrackingArea:ta];
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited |
                     NSTrackingActiveInKeyWindow |
                     NSTrackingInVisibleRect
               owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)event {
    (void)event; _hovering = YES; [self setNeedsDisplay:YES];
}
- (void)mouseExited:(NSEvent *)event {
    (void)event; _hovering = NO; [self setNeedsDisplay:YES];
}
- (void)setState:(NSControlStateValue)state {
    [super setState:state]; [self setNeedsDisplay:YES];
}
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled]; [self setNeedsDisplay:YES];
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted]; [self setNeedsDisplay:YES];
}
- (void)setBsPrimary:(BOOL)v { _bsPrimary = v; [self setNeedsDisplay:YES]; }
- (void)setBsEmphasized:(BOOL)v {
    _bsEmphasized = v; [self setNeedsDisplay:YES];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:YES];
}
- (BOOL)becomeFirstResponder {
    BOOL ok = [super becomeFirstResponder];
    [self setNeedsDisplay:YES];
    return ok;
}
- (BOOL)resignFirstResponder {
    BOOL ok = [super resignFirstResponder];
    [self setNeedsDisplay:YES];
    return ok;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL dark = [[self.effectiveAppearance
        bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua,
                                            NSAppearanceNameDarkAqua]]
        isEqualToString:NSAppearanceNameDarkAqua];
    BOOL selected = self.state == NSControlStateValueOn;
    BOOL pressed = self.highlighted;

    NSColor *bg, *border, *text, *muted;
    if (!self.enabled) {                    /* 禁用：灰但不透明 */
        bg     = dark ? BSRGB(44, 44, 46)   : BSRGB(232, 232, 234);
        border = dark ? BSRGB(84, 84, 88)   : BSRGB(196, 196, 200);
        text   = dark ? BSRGB(154, 154, 160): BSRGB(107, 107, 112);
        muted  = text;
    } else if (self.bsPrimary || selected) { /* 主按钮/选中：强调实底 */
        bg     = pressed ? BSRGB(0, 82, 163)
               : _hovering ? BSRGB(0, 119, 230) : BSRGB(0, 102, 204);
        border = BSRGB(0, 72, 143);
        text   = BSRGB(255, 255, 255);
        muted  = BSRGB(219, 236, 255);
    } else if (dark) {
        bg     = pressed ? BSRGB(85, 85, 88)
               : _hovering ? BSRGB(72, 72, 74) : BSRGB(58, 58, 60);
        border = BSRGB(110, 110, 115);
        text   = BSRGB(255, 255, 255);
        muted  = BSRGB(199, 199, 204);
    } else {
        bg     = pressed ? BSRGB(220, 233, 250)
               : _hovering ? BSRGB(240, 246, 255) : BSRGB(255, 255, 255);
        border = BSRGB(160, 160, 166);
        text   = BSRGB(26, 26, 28);
        muted  = BSRGB(90, 90, 94);
    }
    if (self.bsEmphasized && self.enabled && !selected && !self.bsPrimary) {
        bg = dark ? BSRGB(38, 58, 88) : BSRGB(219, 236, 255);
        border = BSRGB(0, 102, 204);
    }

    CGFloat radius = MIN(10.0, MAX(6.0, self.bounds.size.height * 0.22));
    NSRect r = NSInsetRect(self.bounds, 0.75, 0.75);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r
                                                         xRadius:radius
                                                         yRadius:radius];
    [bg setFill];
    [path fill];
    [border setStroke];
    path.lineWidth = self.bsEmphasized ? 2.0 : 1.0;
    [path stroke];

    /* 键盘焦点环（实色） */
    if (self.window && self.window.firstResponder == self && self.enabled) {
        NSRect fr = NSInsetRect(self.bounds, 2.5, 2.5);
        NSBezierPath *fp = [NSBezierPath bezierPathWithRoundedRect:fr
            xRadius:MAX(radius - 2, 3) yRadius:MAX(radius - 2, 3)];
        [BSRGB(0, 102, 204) setStroke];
        fp.lineWidth = 2.0;
        [fp stroke];
    }

    /* 标题：attributedTitle 优先；无色段用 text，已有色段（如面板热键
       小字）用 muted，全部换成实色，避免 secondaryLabelColor 的 alpha。 */
    NSMutableAttributedString *t;
    if (self.attributedTitle.length > 0) {
        t = [self.attributedTitle mutableCopy];
    } else {
        t = [[NSMutableAttributedString alloc]
            initWithString:self.title ?: @""];
        [t addAttribute:NSFontAttributeName
                  value:self.font ?: [NSFont systemFontOfSize:13]
                  range:NSMakeRange(0, t.length)];
    }
    /* 图标（面板网格/齿轮/退出）：模板图按文字色染色实色绘制。
       高按钮图标在上、文字在下；矮按钮图标居中（无文字）或居左。 */
    CGFloat iconSide = 0;
    BOOL iconTop = NO;
    CGFloat iconTopPad = 9; /* 图标距顶（面板大按钮）；标注工具条 h42 用 4 */
    if (self.image) {
        /* h>=40 图标在上文字在下（标注工具条 h42/面板 h72）；
           矮按钮图标居左+文字（撤销/自动脱敏等 h26）。 */
        iconTop = self.bounds.size.height >= 40 && t.length > 0;
        iconSide = iconTop
            ? (self.bounds.size.height >= 56 ? 24 : 17)
            : MIN(20, self.bounds.size.height - 12);
        if (iconTop && self.bounds.size.height < 56) iconTopPad = 4;
        NSImage *img = [self.image copy];
        img.template = YES;
        /* NSButton 坐标 flipped（y 向下）：图标在上 = y 小 */
        NSRect ir = iconTop
            ? NSMakeRect((self.bounds.size.width - iconSide) / 2,
                         self.isFlipped ? iconTopPad
                             : self.bounds.size.height - iconSide - iconTopPad,
                         iconSide, iconSide)
            : (t.length > 0
                ? NSMakeRect(10, (self.bounds.size.height - iconSide) / 2,
                             iconSide, iconSide)
                : NSMakeRect((self.bounds.size.width - iconSide) / 2,
                             (self.bounds.size.height - iconSide) / 2,
                             iconSide, iconSide));
        NSImage *tinted = [[NSImage alloc] initWithSize:ir.size];
        [tinted lockFocus];
        [img drawInRect:NSMakeRect(0, 0, ir.size.width, ir.size.height)];
        [text set];
        NSRectFillUsingOperation(
            NSMakeRect(0, 0, ir.size.width, ir.size.height),
            NSCompositingOperationSourceAtop);
        [tinted unlockFocus];
        [tinted drawInRect:ir];
    }
    if (t.length == 0) return;
    [t enumerateAttribute:NSForegroundColorAttributeName
                  inRange:NSMakeRange(0, t.length)
                  options:0
               usingBlock:^(id value, NSRange range, BOOL *stop) {
        (void)stop;
        /* 显式实色（如授权状态点绿/红）保留；secondaryLabelColor
           等系统语义色换 muted，避免 alpha。 */
        NSColor *c = text;
        if (value) {
            NSColor *rgb = [(NSColor *)value
                colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
            CGFloat r = 0, g = 0, b = 0, a = 0;
            if (rgb) [rgb getRed:&r green:&g blue:&b alpha:&a];
            CGFloat spread = MAX(r, MAX(g, b)) - MIN(r, MIN(g, b));
            /* 饱和实色（状态点）保留；secondary 换 muted；
               黑/白标题色按态换（选中蓝底不能黑字） */
            if ([value isEqual:[NSColor secondaryLabelColor]])
                c = muted;
            else if (rgb && spread > 0.3)
                c = (NSColor *)value;
            else
                c = (selected || self.bsPrimary || !self.enabled)
                    ? muted : text;
        }
        [t addAttribute:NSForegroundColorAttributeName
                  value:c range:range];
    }];
    if (![t attribute:NSParagraphStyleAttributeName atIndex:0
        effectiveRange:NULL]) {
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        ps.lineBreakMode = NSLineBreakByTruncatingTail;
        [t addAttribute:NSParagraphStyleAttributeName value:ps
                  range:NSMakeRange(0, t.length)];
    }
    NSRect textRect = NSInsetRect(self.bounds, 8, 0);
    if (self.image && !iconTop && iconSide > 0) {
        textRect.origin.x += iconSide + 4;
        textRect.size.width -= iconSide + 4;
    }
    NSSize sz = [t boundingRectWithSize:NSMakeSize(textRect.size.width, 1e4)
                                options:NSStringDrawingUsesLineFragmentOrigin]
                    .size;
    CGFloat iconTextGap = iconTopPad + 5;
    CGFloat availH = iconTop
        ? self.bounds.size.height - iconSide - iconTextGap
        : self.bounds.size.height;
    textRect.origin.y = (iconTop && self.isFlipped
                             ? iconSide + iconTextGap : 0)
                        + (availH - sz.height) / 2.0;
    textRect.size.height = sz.height;
    [t drawInRect:textRect];
}
@end
