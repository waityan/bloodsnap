/* bs_opaque_button.h — BloodSnap 全部界面按钮的统一实色按钮。
 * 用户令（2026-12-30）：按钮不要半透明。原生 NSBezelStyleRounded 在
 * 新版 macOS 是半透明材质，故全部按钮改自绘：底色/边框/文字均为
 * alpha=1 的显式 RGB（深浅色两套），hover/按下/选中/禁用/主按钮/
 * 强调（快捷键录制中）各态实色且可区分。
 * 长截图跟拍工具条（后续设计）同规：新按钮一律用本类，不回原生 bezel。
 */
#import <AppKit/AppKit.h>

@interface BSOpaqueButton : NSButton
/* 主按钮（完成复制/框选复制等默认出口）：强调色实底白字。 */
@property (nonatomic) BOOL bsPrimary;
/* 强调态（快捷键录制中）：强调色粗边框 + 实色浅底。 */
@property (nonatomic) BOOL bsEmphasized;
+ (instancetype)buttonWithFrame:(NSRect)frame
                          title:(NSString *)title
                         target:(id)target
                         action:(SEL)action;
@end
