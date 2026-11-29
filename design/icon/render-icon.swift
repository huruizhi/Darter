// Renders the Darter app icon into a macOS AppIcon.appiconset.
//
// Usage: swift design/icon/render-icon.swift <output-appiconset-dir>
//
// Design (Streamline Emerald / 碧溪飞梭): a deep emerald-teal rounded-square
// canvas carrying a streamlined white darting fountain-pen nib symmetric across
// the 45° writing axis (x + y = 1024), accented by a subtle cyan stream ripple
// arc and a warm kingfisher-amber breather hole. Pure CoreGraphics vector art.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let canvas: CGFloat = 1024

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
  CGColor(
    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
    green: CGFloat((hex >> 8) & 0xFF) / 255,
    blue: CGFloat(hex & 0xFF) / 255,
    alpha: alpha)
}

/// Reflects a point in the 1024x1024 y-down canvas across the 45° writing axis `x + y = 1024`.
func reflect(_ p: CGPoint) -> CGPoint {
  CGPoint(x: canvas - p.y, y: canvas - p.x)
}

// MARK: - Geometry (design space, y grows downward)

let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyRadius: CGFloat = 185

let nibTip = CGPoint(x: 272, y: 752)
let nibTail = CGPoint(x: 736, y: 288)
let upperShoulder = CGPoint(x: 336, y: 456)
let upperWingC1 = CGPoint(x: 572, y: 282)
let upperWingC2 = CGPoint(x: 408, y: 340)
let upperTineControl = CGPoint(x: 312, y: 516)
let breatherCenter = CGPoint(x: 502, y: 522)

/// Full streamlined dart-nib silhouette, symmetric across `x + y = 1024`.
func dartNibPath() -> CGPath {
  let lowerShoulder = reflect(upperShoulder)
  let lowerWingC1 = reflect(upperWingC1)
  let lowerWingC2 = reflect(upperWingC2)
  let lowerTineControl = reflect(upperTineControl)

  let p = CGMutablePath()
  p.move(to: nibTail)
  p.addCurve(to: upperShoulder, control1: upperWingC1, control2: upperWingC2)
  p.addQuadCurve(to: nibTip, control: upperTineControl)
  p.addQuadCurve(to: lowerShoulder, control: lowerTineControl)
  p.addCurve(to: nibTail, control1: lowerWingC2, control2: lowerWingC1)
  p.closeSubpath()
  return p
}

/// Lower-right facet half of the dart-nib for crisp 3D central ridge shading.
func lowerFacetPath() -> CGPath {
  let lowerShoulder = reflect(upperShoulder)
  let lowerWingC1 = reflect(upperWingC1)
  let lowerWingC2 = reflect(upperWingC2)
  let lowerTineControl = reflect(upperTineControl)

  let p = CGMutablePath()
  p.move(to: nibTail)
  p.addLine(to: nibTip)
  p.addQuadCurve(to: lowerShoulder, control: lowerTineControl)
  p.addCurve(to: nibTail, control1: lowerWingC2, control2: lowerWingC1)
  p.closeSubpath()
  return p
}

// MARK: - Rendering

func render(pixels: Int) -> CGImage {
  let space = CGColorSpace(name: CGColorSpace.sRGB)!
  let ctx = CGContext(
    data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  let scale = CGFloat(pixels) / canvas
  ctx.interpolationQuality = .high
  ctx.setShouldAntialias(true)
  // Flip into the y-down design space.
  ctx.translateBy(x: 0, y: CGFloat(pixels))
  ctx.scaleBy(x: scale, y: -scale)

  let bodyPath = CGPath(
    roundedRect: body, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)

  // Drop shadow (shadow offset/blur are in device space, y up).
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -10 * scale), blur: 28 * scale,
    color: color(0x000000, alpha: 0.28))
  ctx.addPath(bodyPath)
  ctx.setFillColor(color(0x0A414F))
  ctx.fillPath()
  ctx.restoreGState()

  // Clipped icon interior.
  ctx.saveGState()
  ctx.addPath(bodyPath)
  ctx.clip()

  // Deep emerald-teal diagonal base gradient.
  let baseGradient = CGGradient(
    colorsSpace: space,
    colors: [color(0x0F6375), color(0x0A4250), color(0x062630)] as CFArray,
    locations: [0.0, 0.55, 1.0])!
  ctx.drawLinearGradient(
    baseGradient,
    start: CGPoint(x: body.minX + 60, y: body.minY),
    end: CGPoint(x: body.maxX - 40, y: body.maxY),
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

  // Subtle top-right emerald highlight bloom.
  let glowGradient = CGGradient(
    colorsSpace: space,
    colors: [color(0x22A6B8, alpha: 0.24), color(0x22A6B8, alpha: 0.0)] as CFArray,
    locations: [0.0, 1.0])!
  ctx.drawRadialGradient(
    glowGradient,
    startCenter: CGPoint(x: 700, y: 260), startRadius: 0,
    endCenter: CGPoint(x: 700, y: 260), endRadius: 460,
    options: [])

  // Gentle cyan stream ripple arc framing the bottom-left writing point with clean breathing room.
  if pixels >= 32 {
    ctx.saveGState()
    let ripple = CGMutablePath()
    ripple.addArc(
      center: CGPoint(x: 344, y: 680),
      radius: 140,
      startAngle: 0.56 * .pi,
      endAngle: 0.94 * .pi,
      clockwise: false)
    ctx.addPath(ripple)
    ctx.setStrokeColor(color(0x7DD3FC, alpha: 0.34))
    ctx.setLineWidth(18)
    ctx.setLineCap(.round)
    ctx.strokePath()
    ctx.restoreGState()
  }

  // Dart-nib shadow for crisp lift from the emerald background.
  let nib = dartNibPath()
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -8 * scale), blur: 18 * scale,
    color: color(0x02131A, alpha: 0.38))
  ctx.addPath(nib)
  ctx.setFillColor(color(0xFFFFFF))
  ctx.fillPath()
  ctx.restoreGState()

  // Main white-to-ice dart-nib fill, 3D facet shading, and clipped precision nib slit.
  ctx.saveGState()
  ctx.addPath(nib)
  ctx.clip()
  let nibGradient = CGGradient(
    colorsSpace: space,
    colors: [color(0xFFFFFF), color(0xE2F3FA)] as CFArray,
    locations: [0.0, 1.0])!
  ctx.drawLinearGradient(
    nibGradient,
    start: CGPoint(x: 320, y: 290),
    end: CGPoint(x: 680, y: 720),
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

  // Lower-right facet subtle ice-blue shading for 3D ridge along x + y = 1024.
  ctx.addPath(lowerFacetPath())
  ctx.setFillColor(color(0xBAE6FD, alpha: 0.45))
  ctx.fillPath()

  // Precision nib slit clipped cleanly to the sharp nib point.
  ctx.move(to: nibTip)
  ctx.addLine(to: breatherCenter)
  ctx.setStrokeColor(color(0x07313C))
  ctx.setLineWidth(pixels <= 32 ? 36 : 28)
  ctx.setLineCap(.round)
  ctx.strokePath()
  ctx.restoreGState()

  // Kingfisher warm coral-amber breather hole.
  let holeRadius: CGFloat = pixels <= 32 ? 50 : 44
  let holeRect = CGRect(
    x: breatherCenter.x - holeRadius,
    y: breatherCenter.y - holeRadius,
    width: holeRadius * 2,
    height: holeRadius * 2)
  ctx.saveGState()
  ctx.addEllipse(in: holeRect)
  ctx.clip()
  let amberGradient = CGGradient(
    colorsSpace: space,
    colors: [color(0xFB923C), color(0xEA580C)] as CFArray,
    locations: [0.0, 1.0])!
  ctx.drawLinearGradient(
    amberGradient,
    start: CGPoint(x: holeRect.minX, y: holeRect.minY),
    end: CGPoint(x: holeRect.maxX, y: holeRect.maxY),
    options: [])
  ctx.restoreGState()

  ctx.restoreGState()

  // Subtle luminous inner rim so the dark emerald squircle pops on dark wallpapers too.
  let insetRim = body.insetBy(dx: 3, dy: 3)
  let rimPath = CGPath(
    roundedRect: insetRim, cornerWidth: bodyRadius - 3, cornerHeight: bodyRadius - 3,
    transform: nil)
  ctx.addPath(rimPath)
  ctx.setStrokeColor(color(0xFFFFFF, alpha: 0.16))
  ctx.setLineWidth(max(4, 1 / scale))
  ctx.strokePath()

  return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
  let dest = CGImageDestinationCreateWithURL(
    url as CFURL, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, image, nil)
  guard CGImageDestinationFinalize(dest) else { fatalError("Failed to write \(url.path)") }
}

// MARK: - appiconset

guard CommandLine.arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: render-icon.swift <AppIcon.appiconset>\n".utf8))
  exit(64)
}
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

var entries: [[String: String]] = []
for point in [16, 32, 128, 256, 512] {
  for factor in [1, 2] {
    let pixels = point * factor
    let name = factor == 1 ? "icon_\(point)x\(point).png" : "icon_\(point)x\(point)@2x.png"
    writePNG(render(pixels: pixels), to: out.appendingPathComponent(name))
    entries.append([
      "filename": name, "idiom": "mac", "scale": "\(factor)x", "size": "\(point)x\(point)",
    ])
  }
}
let contents: [String: Any] = ["images": entries, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(
  withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: out.appendingPathComponent("Contents.json"))
print("Wrote \(entries.count) images to \(out.path)")
