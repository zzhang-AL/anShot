import AnShotUI
import Foundation

// 通用 iOS 快捷指令模板生成命令行入口（单一真相源位于 `AnShotUI.IOSShortcutGenerator`）。
let args = CommandLine.arguments
let outDirPath: String
if let idx = args.firstIndex(of: "--out"), idx + 1 < args.count {
    outDirPath = args[idx + 1]
} else {
    outDirPath = "sync-server/web/shortcuts"
}

let outDir = URL(fileURLWithPath: outDirPath, isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

for kind in IOSShortcutKind.allCases {
    let signed = try IOSShortcutGenerator.generateSignedTemplateShortcut(kind: kind)
    let outURL = outDir.appendingPathComponent(kind.filename)
    try signed.write(to: outURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outURL.path)
    let magic = String(decoding: signed.prefix(4), as: UTF8.self)
    print("✅ 已生成官方签名快捷指令: \(outURL.path) (\(signed.count) bytes, magic=\(magic))")
}
