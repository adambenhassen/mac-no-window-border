// rimprofile <png> [edge]: the outline's two rims and the shadow, read across a window capture's left
// edge at mid-height (screencapture -l keeps the shadow). tests/outline.sh compares the numbers. Pass
// the baseline's edge for the restyled captures: a full-density black rim is opaque, and the
// first-opaque-column search would take the rim for the window's edge.
import AppKit
let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("unreadable"); exit(1) }
let w = img.width, h = img.height
var px = [UInt8](repeating: 0, count: w * h * 4)
let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
let mid = h / 2
func p(_ x: Int, _ c: Int) -> Int { Int(px[(mid * w + x) * 4 + c]) }
var edge = 0
if CommandLine.arguments.count > 2, let fixed = Int(CommandLine.arguments[2]) {
    edge = fixed
} else {
    while edge < w && p(edge, 3) < 250 { edge += 1 }
}
guard edge >= 10 else { print("no shadow"); exit(1) }
print("edge=\(edge) outer=\(p(edge - 1, 3)) inner=\(p(edge, 0)) content=\(p(edge + 4, 0)) shadow=\(p(edge - 10, 3))")
