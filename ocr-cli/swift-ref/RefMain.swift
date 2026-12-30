import Foundation
import CoreGraphics
import ImageIO

// Reference harness: OCRSnap v1.0.2 engine sources (OCREngine.swift +
// OCRTextNormalizer.swift copied read-only from the repo) + this CLI shell.
// Same TSV output as the Blood CLI for same-question comparison.

func escape(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\t", with: "\\t")
        .replacingOccurrences(of: "\r", with: "\\r")
}

func loadImage(_ path: String) -> CGImage? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

func recognize(path: String) async -> (status: Int, confMilli: Int, obs: Int, ms: Int, text: String) {
    let start = CFAbsoluteTimeGetCurrent()
    guard let image = loadImage(path) else {
        return (1, 0, 0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000), "")
    }
    do {
        let result = try await OCREngine.recognize(image)
        let text = OCRTextNormalizer.normalize(result.text)
        return (0, Int((result.averageConfidence * 1000).rounded()), result.observationCount,
                Int((CFAbsoluteTimeGetCurrent() - start) * 1000), text)
    } catch {
        return (2, 0, 0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000), "")
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let first = args.first else {
    FileHandle.standardError.write(Data("usage: swift-ref <image> | --warmup | --batch <list>\n".utf8))
    exit(2)
}

if first == "--warmup" {
    let start = CFAbsoluteTimeGetCurrent()
    do {
        try await OCREngine.warmUp()
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        print("warmup status=0 elapsed_ms=\(ms)")
        exit(0)
    } catch {
        print("warmup status=2 elapsed_ms=\(Int((CFAbsoluteTimeGetCurrent() - start) * 1000))")
        exit(1)
    }
}

if first == "--batch" {
    guard args.count > 1,
          let list = try? String(contentsOfFile: args[1], encoding: .utf8) else { exit(2) }
    var failures = 0
    for path in list.split(separator: "\n").map(String.init) where !path.isEmpty {
        let r = await recognize(path: path)
        if r.status != 0 { failures += 1 }
        print("\(path)\t\(r.status)\t\(r.confMilli)\t\(r.obs)\t\(r.ms)\t\(escape(r.text))")
    }
    exit(failures == 0 ? 0 : 1)
}

let r = await recognize(path: first)
FileHandle.standardError.write(Data(
    "status=\(r.status) conf_milli=\(r.confMilli) observations=\(r.obs) elapsed_ms=\(r.ms)\n".utf8))
if r.status != 0 { exit(1) }
print(r.text)
