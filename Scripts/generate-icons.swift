#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Renders the original Caron macOS icon vector artwork directly into a valid Apple .icns file
// (PNG chunks inside an ICNS container — zero external dependencies).
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icons.swift <output-icns-path>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])

func renderPNG(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil,
              width: size,
              height: size,
              bitsPerComponent: 8,
              bytesPerRow: 0,
              space: colorSpace,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { return nil }

    // Top-left origin matching 512x512 vector coordinates.
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: s / 512.0, y: -s / 512.0)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Squircle background
    let bgRect = CGRect(x: 36, y: 36, width: 440, height: 440)
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: 100, cornerHeight: 100, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let bgColors = [
        CGColor(red: 0.102, green: 0.133, blue: 0.204, alpha: 1),
        CGColor(red: 0.075, green: 0.098, blue: 0.149, alpha: 1),
        CGColor(red: 0.051, green: 0.071, blue: 0.114, alpha: 1),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 36, y: 36), end: CGPoint(x: 476, y: 476), options: [])
    }
    ctx.restoreGState()

    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 0.2, green: 0.255, blue: 0.333, alpha: 0.55))
    ctx.setLineWidth(3)
    ctx.strokePath()

    // Diacritic Caron (ˇ) with teal-to-sky gradient stroke
    let caronPath = CGMutablePath()
    caronPath.move(to: CGPoint(x: 164, y: 118))
    caronPath.addLine(to: CGPoint(x: 256, y: 196))
    caronPath.addLine(to: CGPoint(x: 348, y: 118))
    let strokedCaron = caronPath.copy(strokingWithWidth: 34, lineCap: .round, lineJoin: .round, miterLimit: 10)
    ctx.saveGState()
    ctx.addPath(strokedCaron)
    ctx.clip()
    let caronColors = [
        CGColor(red: 0.369, green: 0.918, blue: 0.831, alpha: 1),
        CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: caronColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 150, y: 110), end: CGPoint(x: 360, y: 205), options: [])
    }
    ctx.restoreGState()

    // Floating suggestion card below the caron
    let cardRect = CGRect(x: 116, y: 232, width: 280, height: 176)
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 28, cornerHeight: 28, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10 * (s / 512.0)),
        blur: 16 * (s / 512.0),
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
    )
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(red: 0.133, green: 0.173, blue: 0.255, alpha: 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(red: 0.278, green: 0.333, blue: 0.412, alpha: 0.6))
    ctx.setLineWidth(2.5)
    ctx.strokePath()

    // Highlighted active suggestion row
    let rowRect = CGRect(x: 134, y: 250, width: 244, height: 46)
    let rowPath = CGPath(roundedRect: rowRect, cornerWidth: 14, cornerHeight: 14, transform: nil)
    ctx.addPath(rowPath)
    ctx.setFillColor(CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.24))
    ctx.fillPath()
    ctx.addPath(rowPath)
    ctx.setStrokeColor(CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.45))
    ctx.setLineWidth(1.5)
    ctx.strokePath()

    // Row 1
    ctx.setFillColor(CGColor(red: 0.369, green: 0.918, blue: 0.831, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 151, y: 264, width: 18, height: 18))
    ctx.setFillColor(CGColor(red: 0.973, green: 0.980, blue: 0.988, alpha: 1))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 182, y: 266, width: 114, height: 14), cornerWidth: 7, cornerHeight: 7, transform: nil))
    ctx.fillPath()
    ctx.setFillColor(CGColor(red: 0.580, green: 0.639, blue: 0.722, alpha: 0.75))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 308, y: 266, width: 52, height: 14), cornerWidth: 7, cornerHeight: 7, transform: nil))
    ctx.fillPath()

    // Row 2
    ctx.setFillColor(CGColor(red: 0.506, green: 0.549, blue: 0.973, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 152, y: 314, width: 16, height: 16))
    ctx.setFillColor(CGColor(red: 0.796, green: 0.835, blue: 0.882, alpha: 0.75))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 182, y: 315, width: 144, height: 14), cornerWidth: 7, cornerHeight: 7, transform: nil))
    ctx.fillPath()

    // Row 3
    ctx.setFillColor(CGColor(red: 0.957, green: 0.447, blue: 0.714, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 152, y: 360, width: 16, height: 16))
    ctx.setFillColor(CGColor(red: 0.580, green: 0.639, blue: 0.722, alpha: 0.58))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 182, y: 361, width: 96, height: 14), cornerWidth: 7, cornerHeight: 7, transform: nil))
    ctx.fillPath()

    guard let cgImage = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

func appendBigEndianUInt32(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

// Standard Apple ICNS PNG icon entries (16px through 1024px Retina).
let chunksSpec: [(String, Int)] = [
    ("icp4", 16),
    ("ic11", 32),
    ("icp5", 32),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024),
]

var pngCache: [Int: Data] = [:]
var body = Data()

for (fourCC, px) in chunksSpec {
    let png: Data
    if let cached = pngCache[px] {
        png = cached
    } else if let rendered = renderPNG(size: px) {
        pngCache[px] = rendered
        png = rendered
    } else {
        fputs("Failed to render \(px)px icon\n", stderr)
        exit(1)
    }
    body.append(contentsOf: fourCC.utf8)
    appendBigEndianUInt32(UInt32(8 + png.count), to: &body)
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendBigEndianUInt32(UInt32(8 + body.count), to: &icns)
icns.append(body)

try FileManager.default.createDirectory(
    at: outputICNS.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
try icns.write(to: outputICNS, options: .atomic)
