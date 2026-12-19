// DMG 창의 바탕 그림을 만든다: 앱 아이콘 자리에서 응용 프로그램 폴더 자리로 가는 화살표와 안내 한 줄.
// 쓰는 법: swift scripts/make-dmg-background.swift <나올 png>
// 창은 600x380 포인트다. 두 배 크기로 그리고 144dpi 로 적어 선명하게 보이게 한다.
import AppKit

let out = CommandLine.arguments[1]
let w = 600.0, h = 380.0, k = 2.0
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * k), pixelsHigh: Int(h * k), bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: w, height: h)
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
// 아이콘 이름은 밝은 모드에서 검정, 어두운 모드에서 흰색으로 나온다. 둘 다 읽히도록 중간 밝기의 입술 빛깔로 칠한다.
NSGradient(colors: [NSColor(red: 0.93, green: 0.42, blue: 0.70, alpha: 1), NSColor(red: 0.56, green: 0.42, blue: 0.93, alpha: 1)])!
    .draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: 0)
// 화살표: 왼쪽 아이콘(160)과 오른쪽 아이콘(440) 사이. 아이콘 가운데 높이는 위에서 200.
let y = h - 200
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 250, y: y)); arrow.line(to: NSPoint(x: 345, y: y))
arrow.move(to: NSPoint(x: 327, y: y + 16)); arrow.line(to: NSPoint(x: 347, y: y)); arrow.line(to: NSPoint(x: 327, y: y - 16))
arrow.lineWidth = 7; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
NSColor.white.withAlphaComponent(0.9).setStroke()
arrow.stroke()
let style = NSMutableParagraphStyle()
style.alignment = .center
let text = NSAttributedString(string: "Lipsync 를 응용 프로그램 폴더로 끌어다 놓으세요",
                              attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style])
// 경로 막대나 상태 막대를 켜 둔 맥에서는 창 아래쪽이 가려진다. 글은 위에 둔다.
text.draw(in: NSRect(x: 0, y: h - 72, width: w, height: 24))
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
