import Foundation
import CoreGraphics
import CoreText
import ImageIO
import AppKit

// Deterministic synthetic OCR sets (original 36+48 images not in repo;
// this is an equivalent set, NOT the original — see report).
// Regular: 36 images, screenshot-like sizes/heights, zh/en/mixed/code/numbers.
// Low-clear: 48 images, 7-10pt gray text, height <= 20px (triggers 2.8x vote).

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "sets"
let fm = FileManager.default
try! fm.createDirectory(atPath: "\(outDir)/regular", withIntermediateDirectories: true)
try! fm.createDirectory(atPath: "\(outDir)/lowclear", withIntermediateDirectories: true)

func escape(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\t", with: "\\t")
}

func render(text: String, fontSize: CGFloat, padding: CGFloat,
            fg: CGColor, bg: CGColor, path: String) -> (Int, Int) {
    let fontName = NSFont(name: "PingFang SC", size: fontSize) != nil ? "PingFang SC" : "Helvetica"
    let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
    let lines = text.components(separatedBy: "\n")
    var maxWidth: CGFloat = 0
    var lineHeight: CGFloat = 0
    var ctLines: [CTLine] = []
    for lineText in lines {
        let attributed = NSAttributedString(string: lineText, attributes: [
            .font: font,
            .foregroundColor: fg,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        maxWidth = max(maxWidth, w)
        lineHeight = max(lineHeight, ascent + descent + leading)
        ctLines.append(line)
    }
    let width = Int(ceil(maxWidth + padding * 2))
    let height = Int(ceil(lineHeight * CGFloat(lines.count) + padding * 2))
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
    ctx.setFillColor(bg)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for (i, line) in ctLines.enumerated() {
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let y = CGFloat(height) - padding - ascent - CGFloat(i) * lineHeight
        ctx.textPosition = CGPoint(x: padding, y: y)
        CTLineDraw(line, ctx)
    }
    let image = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return (width, height)
}

let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
let darkBg = CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1)
let lightGrayBg = CGColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1)
let grayText = CGColor(red: 0.45, green: 0.45, blue: 0.45, alpha: 1)

// (text, fontSize, dark?)
let regular: [(String, CGFloat, Bool)] = [
    ("截图识别测试 Hello 12345", 32, false),
    ("邮箱地址 user@example.com", 36, false),
    ("邮箱地址 user@example.com", 40, false),
    ("**静默截图 OCR** 工具说明", 13, false),
    ("订单号 20261229001 已发货", 14, false),
    ("The quick brown fox jumps over 13 lazy dogs", 16, false),
    ("广州白云机场 T2 航站楼", 18, false),
    ("价格 ¥1,299.00 含税包邮", 16, false),
    ("会议时间：明天上午十点半", 15, false),
    ("func recognize(image) -> Result", 14, true),
    ("const total = price * count + shipping", 13, true),
    ("广东省广州市天河区体育西路 103 号", 14, false),
    ("电话 13800138000 微信同号", 16, false),
    ("繁體中文測試 臺北車站", 20, false),
    ("深圳湾口岸过关指南 2026", 24, false),
    ("Apple Vision 文字识别引擎", 18, false),
    ("第 3 季度营收增长 27.5%", 17, false),
    ("请勿在公共场所大声喧哗", 28, false),
    ("Wi-Fi 密码 Abc12345678", 15, false),
    ("https://example.com/path?id=42", 13, false),
    ("第一行标题\n第二行正文内容说明", 16, false),
    ("注意事项\n请提前十五分钟到达会场", 14, false),
    ("MOQ 500 pcs lead time 15 days", 14, false),
    ("起订量 500 件 交期 15 天", 15, false),
    ("海关编码 3304990010 化妆品", 14, false),
    ("生产许可证 粤妆 20160001", 14, false),
    ("净含量 50ml 保质期 3 年", 13, false),
    ("Ingredients: Aqua, Glycerin, Niacinamide", 12, false),
    ("成分：水、甘油、烟酰胺、泛醇", 13, false),
    ("限时优惠 全场五折起", 36, false),
    ("新品上市 限量发售", 40, true),
    ("地铁 3 号线 体育西路站 B 出口", 15, false),
    ("航班 CZ3101 广州至北京首都", 16, false),
    ("温度 26°C 湿度 68% 多云", 15, false),
    ("账号余额 8,642.37 元", 18, false),
    ("版本 v1.0.2 build 3 已更新", 13, false),
]
precondition(regular.count == 36)

let lowTexts = [
    "订单已发货预计三天送达",
    "点击查看物流详情信息",
    "优惠券即将过期请尽快使用",
    "会议纪要已同步到云文档",
    "库存不足仅剩最后三件",
    "免费试用七天随时取消",
    "客服工作时间九点到六点",
    "已阅读并同意用户协议",
    "收货地址广东省广州市",
    "发票抬头个人或公司均可",
    "退货退款七天无理由保障",
    "会员积分本月月底清零",
]
let lowSizes: [CGFloat] = [7, 8, 9, 10]
precondition(lowTexts.count * lowSizes.count == 48)

var truthLines: [String] = []
var regularList: [String] = []
for (i, item) in regular.enumerated() {
    let name = String(format: "r%02d.png", i + 1)
    let path = "\(outDir)/regular/\(name)"
    let (w, h) = render(text: item.0, fontSize: item.1, padding: 8,
                        fg: item.2 ? white : black, bg: item.2 ? darkBg : (i % 3 == 0 ? lightGrayBg : white),
                        path: path)
    truthLines.append("\(path)\t\(escape(item.0))\t\(w)x\(h)\t\(item.1)pt")
    regularList.append(path)
}
var lowList: [String] = []
var idx = 0
for size in lowSizes {
    for text in lowTexts {
        idx += 1
        let name = String(format: "l%02d.png", idx)
        let path = "\(outDir)/lowclear/\(name)"
        let (w, h) = render(text: text, fontSize: size, padding: 2,
                            fg: grayText, bg: white, path: path)
        truthLines.append("\(path)\t\(escape(text))\t\(w)x\(h)\t\(size)pt-gray")
        lowList.append(path)
    }
}
try! truthLines.joined(separator: "\n").write(toFile: "\(outDir)/truth.tsv", atomically: true, encoding: .utf8)
try! regularList.joined(separator: "\n").write(toFile: "\(outDir)/regular.txt", atomically: true, encoding: .utf8)
try! lowList.joined(separator: "\n").write(toFile: "\(outDir)/lowclear.txt", atomically: true, encoding: .utf8)
print("generated regular=\(regularList.count) lowclear=\(lowList.count) in \(outDir)")
