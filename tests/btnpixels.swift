// btnpixels <png>: count the standard window buttons' pixels (lighter than the titlebar) in a window
// capture's button area (screencapture -o -l: no shadow, origin = the window's corner). tests/buttons.sh
// compares the counts: 0 = hidden. Active (colored) and inactive (gray) buttons both count.
import AppKit
guard CommandLine.arguments.count > 1,
      let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("unreadable"); exit(1) }
let w = img.width, h = img.height
var px = [UInt8](repeating: 0, count: w * h * 4)
let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
var lit = 0
for y in 10..<min(50, h) { for x in 10..<min(130, w) {
    let i = (y * w + x) * 4
    if Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) > 3 * 70 { lit += 1 }
} }
print("buttons=\(lit)")
