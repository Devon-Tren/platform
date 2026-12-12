// Cleans up and sharpens Design/AppIcon-original.png into Design/AppIcon-source.png:
//   swiftc -O scripts/sharpen-icon.swift -o /tmp/sharpen-icon && /tmp/sharpen-icon Design/AppIcon-original.png Design/AppIcon-source.png

import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
let a = CommandLine.arguments
let input = CIImage(contentsOf: URL(fileURLWithPath: a[1]))!
// Smooth compression grain first, then sharpen edges, then a fine luminance pass.
let denoise = CIFilter.noiseReduction(); denoise.inputImage = input; denoise.noiseLevel = 0.012; denoise.sharpness = 0.5
let unsharp = CIFilter.unsharpMask(); unsharp.inputImage = denoise.outputImage; unsharp.radius = 2.2; unsharp.intensity = 0.55
let fine = CIFilter.sharpenLuminance(); fine.inputImage = unsharp.outputImage; fine.sharpness = 0.35; fine.radius = 1.2
let out = fine.outputImage!.cropped(to: input.extent)
let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
let cg = ctx.createCGImage(out, from: input.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(d, cg, nil); CGImageDestinationFinalize(d)
print("ok")
