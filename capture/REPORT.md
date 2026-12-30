# 截图外壳模块自验报告(岗A,2026-12-29)

结论:**模块交付完成,纯逻辑与注册通道实测过;真抓屏/真人交互留集成后
用户一步(TCC + 快捷键实测),未验项逐条列明,不冒充已验。**

## 环境

- Mac:macOS 27.0 arm64,Apple clang 21.0.0,SDK MacOSX.sdk
- 隔离目录:`~/bloodsnap-pilot-capture/`(自有,未动 OCRSnap/PixPin,
  未抢前台,未触发 TCC;通道 mac-cf,mac-wg 当晚抖动)
- 磁盘:开工 8.6Gi 可用,产物 <0.3MB

## 实测结果(带分母)

| 项 | 结果 | 证据 |
|---|---|---|
| 纯逻辑测试(VM) | **68/68 过** | `cc tests/test_capture.c`,含 2000 随机 clamp/resize 不变量 |
| 纯逻辑测试(Mac) | **68/68 过** | `make mac-check` 输出 `68 passed, 0 failed` |
| shim+harness 编译 | 零警告零错误 | clang -fobjc-arc -mmacosx-version-min=15.0,AppKit/Carbon/SCK |
| 默认五键位注册 | **5/5 OSStatus=0** | harness register:⌃⌥A/S/V/T/L 全成功后注销 |
| 配置往返 | save→load 五件一致,rc=0;缺文件 rc=1 给默认 | harness config |
| 键码表核对 | **18/18 与 Carbon kVK 常量一致** | 独立 keycheck 程序 |
| 体积 | libbs_capture.a 97,856 B;harness 106,728 B,strip 90,640 B | ls -l |
| 冲突逻辑 | 内部/系统/不合法三类拒绝且不覆盖,测试覆盖 | test_capture 快捷键段 |
| 配置互换键位 | 两动作互换不误报冲突 | 测试「配置互换键位成功」 |
| 坏配置条目 | 拒绝计数、保留原值、好条目照常生效 | 测试 rej=2 例 |

## 关键决策

1. **热键走 Carbon RegisterEventHotKey,不用 stark-blood**:
   stark-blood v0.5.0(github.com/starkwm/stark-blood,需 Blood 0.0.22)
   热键是 CGEventTap,需辅助功能授权,且绑定期间全系统按键等程序
   `next`。Carbon 零授权、只投递已注册组合。用户最后一步只需屏幕
   录制 TCC 一项,不再加辅助功能一项。
2. **默认键位 ⌃⌥ 家族**:框选 A/全屏 S/贴图 V/OCR T/长截图 L。
   避开 ⌘⇧3/4/5 系统截图、⌃⌘Q 锁屏、⌘Space 聚焦;已实测未被占用。
3. **自定义全套**:五动作录制控件、冲突红字提示不覆盖、注册被占回滚、
   恢复默认、落盘 `~/Library/Application Support/BloodSnap/config.json`
   重启不丢。纯逻辑抽测,设置窗 UI 编译过未真机点。
4. **抓图 ScreenCaptureKit** `SCScreenshotManager.captureImage`,
   `sourceRect` 点坐标 + 输出像素尺寸,排除本程序全部窗口。
5. **悬停窗口高亮/单击选整窗**已实现(CGWindowList bounds 无需 TCC),
   可选件做满;未真机验。
6. 保存默认 `~/Pictures/BloodSnap/shot-YYYYMMDD-HHMMSS.png`,重名加后缀;
   剪贴板 `NSPasteboardTypePNG`。

## 未验项(不冒充)

1. 真抓屏 PNG 内容:首次调用触发 TCC,按纪律未调用。
2. 浮层交互(拖拽/微调/工具条/窗口高亮)与设置窗录制:未真机操作。
3. 热键按键触发回调:harness 只注册/注销未跑 runloop;集成 app 内验。
4. Blood 绑定 `blood/capture.blood`:Mac 上 blood 未入 PATH
   (OCR 岗安装未落点),语法按官方 FFI 指南写,未编译。
5. 多屏跨屏选区:只做鼠标所在屏(同系统截图),跨屏未做。
6. 剪贴板/保存真写:代码路径编译过,harness 未实际写剪贴板
   (避免污染用户剪贴板)。

## 下一件

集成岗:按 README 主流程接五模块;Blood 落点后先 `blood guide ffi`
校正绑定再编译;最后用户一步:系统设置→隐私与安全性→屏幕录制勾选
本 app + 五热键逐个实测。
