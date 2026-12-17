// Turns the app icon's colours, keeping its glass, highlights and shadows: in OKLab, the colourful pixels (the glass)
// turn to the accent's hue and the near-grey ones (the tile) to the base's, lightness unchanged.
//   swiftc -O scripts/recolor-icon.swift -o /tmp/recolor-icon && /tmp/recolor-icon <in.png> <out.png> <accent #RRGGBB> <base #RRGGBB> [chroma scale]
// The icon's own hue is measured (the colourful pixels' average), so the input can be any colour. Platform's icon:
// Design/AppIcon-original.png → scripts/sharpen-icon.swift → this, to the theme's sea grass (#62CBC4) →
// Design/AppIcon-source.png → scripts/make-icon.swift. Platform repaints its Dock icon the same way (AppIconPainter)
// when you pick other colours in Settings › Appearance.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 5 else { print("usage: recolor-icon <in.png> <out.png> <accent #RRGGBB> <base #RRGGBB> [chroma scale]"); exit(2) }
func parse(_ s: String) -> UInt32 { UInt32(s.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16)! }
let hex = parse(args[3])
let baseHex = parse(args[4])
let chromaScale = args.count > 5 ? Double(args[5])! : 1

func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func gamma(_ x: Double) -> Double { x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055 }
func lab(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
    let r = linear(r), g = linear(g), b = linear(b)
    let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
    let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
    let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
    return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
}
func rgb(_ L: Double, _ A: Double, _ B: Double) -> (Double, Double, Double) {
    let l = L + 0.3963377774 * A + 0.2158037573 * B
    let m = L - 0.1055613458 * A - 0.0638541728 * B
    let s = L - 0.0894841775 * A - 1.2914855480 * B
    let (l3, m3, s3) = (l * l * l, m * m * m, s * s * s)
    return (gamma(4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3),
            gamma(-1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3),
            gamma(-0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3))
}

let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let w = image.width, h = image.height
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
let pixels = context.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)

// The icon's hue: the colourful pixels' a/b, weighted by how colourful they are.
var sumA = 0.0, sumB = 0.0
for i in stride(from: 0, to: w * h * 4, by: 4 * 7) {
    let alpha = Double(pixels[i + 3]) / 255
    guard alpha > 0.5 else { continue }
    let (_, a, b) = lab(Double(pixels[i]) / 255 / alpha, Double(pixels[i + 1]) / 255 / alpha, Double(pixels[i + 2]) / 255 / alpha)
    let c = (a * a + b * b).squareRoot()
    if c > 0.04 { sumA += a * c; sumB += b * c }
}
let from = atan2(sumB, sumA)
let (_, ta, tb) = lab(Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
let to = atan2(tb, ta)
let (_, ba, bb) = lab(Double((baseHex >> 16) & 0xFF) / 255, Double((baseHex >> 8) & 0xFF) / 255, Double(baseHex & 0xFF) / 255)
func wrap(_ x: Double) -> Double { atan2(sin(x), cos(x)) }
let turn = wrap(to - from)
let baseTurn = wrap(atan2(bb, ba) - from)
// The tile's tint: as colourful as the base, never more than it was.
let baseChroma = (ba * ba + bb * bb).squareRoot()
print(String(format: "icon hue %.0f° → %.0f° (tile %.0f°)", from * 180 / .pi, to * 180 / .pi, atan2(bb, ba) * 180 / .pi))

for i in stride(from: 0, to: w * h * 4, by: 4) {
    let alpha = Double(pixels[i + 3]) / 255
    guard alpha > 0 else { continue }
    let (L, a, b) = lab(Double(pixels[i]) / 255 / alpha, Double(pixels[i + 1]) / 255 / alpha, Double(pixels[i + 2]) / 255 / alpha)
    let c = (a * a + b * b).squareRoot()
    // 0 for the grey tile, 1 for the glass, smoothly between.
    let x = max(0, min(1, (c - 0.02) / 0.05))
    let glass = x * x * (3 - 2 * x)
    let angle = baseTurn + wrap(turn - baseTurn) * glass
    let scale = glass * chromaScale + (1 - glass) * min(1, baseChroma / max(c, 0.001))
    var na = (a * cos(angle) - b * sin(angle)) * scale
    var nb = (a * sin(angle) + b * cos(angle)) * scale
    var out = rgb(L, na, nb)
    // Out of sRGB: less colour at the same lightness until it fits.
    var tries = 0
    while tries < 12, [out.0, out.1, out.2].contains(where: { $0 < -0.002 || $0 > 1.002 }) {
        na *= 0.88; nb *= 0.88; out = rgb(L, na, nb); tries += 1
    }
    func byte(_ v: Double) -> UInt8 { UInt8(max(0, min(255, (max(0, min(1, v)) * alpha * 255).rounded()))) }
    pixels[i] = byte(out.0); pixels[i + 1] = byte(out.1); pixels[i + 2] = byte(out.2)
}

let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
CGImageDestinationFinalize(destination)
print("ok")
