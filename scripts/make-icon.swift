// Regenerates both app icons from Design/AppIcon-source.png (sharpened by scripts/sharpen-icon.swift and coloured by
// scripts/recolor-icon.swift):
//   swiftc -O scripts/make-icon.swift -o /tmp/make-icon && /tmp/make-icon Design/AppIcon-source.png <out-dir>
// then copy icon_*.png into Platform/Assets.xcassets/AppIcon.appiconset and ios-1024.png into
// PlatformRemote/Assets.xcassets/AppIcon.appiconset/icon-1024.png.

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(src, 0, nil)!
let outDir = URL(fileURLWithPath: args[2])
// The glass tile's silhouette in the 1254 px source (measured): x 24…1227, y 24…1227, corner ≈ 25 % of the side.
let crop = image.cropping(to: CGRect(x: 24, y: 24, width: 1203, height: 1203))!
let cornerRatio: CGFloat = 0.2535
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func context(_ size: Int, opaque: Bool = false) -> CGContext {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue)!
    c.interpolationQuality = .high
    return c
}
func save(_ img: CGImage, _ name: String) {
    let url = outDir.appendingPathComponent(name)
    let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
}

// macOS: Apple's grid — an 824 pt tile centred in 1024 with a soft drop shadow and transparent margins.
let master: CGImage = {
    let c = context(1024)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = CGPath(roundedRect: tile, cornerWidth: 824 * cornerRatio, cornerHeight: 824 * cornerRatio, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: CGColor(gray: 0, alpha: 0.45))
    c.addPath(path); c.setFillColor(CGColor(srgbRed: 0.08, green: 0.1, blue: 0.12, alpha: 1)); c.fillPath()
    c.restoreGState()
    c.saveGState(); c.addPath(path); c.clip(); c.draw(crop, in: tile); c.restoreGState()
    return c.makeImage()!
}()
save(master, "mac-1024.png")
for (pt, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for s in scales {
        let px = pt * s
        let c = context(px)
        c.draw(master, in: CGRect(x: 0, y: 0, width: px, height: px))
        save(c.makeImage()!, "icon_\(pt)x\(pt)\(s == 2 ? "@2x" : "").png")
    }
}

// iOS: full-bleed and opaque (iOS applies its own mask). Zoom in 12 % so the drawn glass rim falls outside that mask.
let ios: CGImage = {
    let c = context(1024, opaque: true)
    let z: CGFloat = 1.12
    let side = 1024 * z
    c.draw(crop, in: CGRect(x: (1024 - side) / 2, y: (1024 - side) / 2, width: side, height: side))
    return c.makeImage()!
}()
save(ios, "ios-1024.png")
print("ok")
