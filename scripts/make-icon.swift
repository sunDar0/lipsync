// app/icon/lips.png 을 어두운 둥근 바탕에 얹어 앱 아이콘 원본(1024)을 만든다.
// 쓰는 법: swift scripts/make-icon.swift <입술 그림> <나올 png>
import AppKit
import CoreImage

let args = CommandLine.arguments
guard args.count == 3, let lips = NSImage(contentsOfFile: args[1]), let cg = lips.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write("입술 그림을 읽지 못했습니다.\n".data(using: .utf8)!)
    exit(1)
}
let size = 1024
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
// 바탕: 맥 아이콘 크기의 둥근 네모
let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.35))
ctx.addPath(shape); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(shape); ctx.clip()
let bg = CGGradient(colorsSpace: nil, colors: [CGColor(red: 0.13, green: 0.10, blue: 0.20, alpha: 1), CGColor(red: 0.04, green: 0.03, blue: 0.08, alpha: 1)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
// 입술 뒤의 은은한 빛
let side: CGFloat = 800
let box = CGRect(x: (1024 - side) / 2, y: (1024 - side) / 2, width: side, height: side)
let blurred = CIImage(cgImage: cg).applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 46])
if let glow = CIContext().createCGImage(blurred, from: CIImage(cgImage: cg).extent) {
    ctx.setAlpha(0.55)
    ctx.draw(glow, in: box)
    ctx.setAlpha(1)
}
ctx.interpolationQuality = .high
ctx.draw(cg, in: box)
ctx.restoreGState()
let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: args[2]))
