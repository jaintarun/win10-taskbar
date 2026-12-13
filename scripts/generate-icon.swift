#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a crisp native macOS squircle AppIcon.icns for Win10Taskbar.
let outputICNSPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Resources/AppIcon.icns"

let fm = FileManager.default
let tempIconsetURL = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("Win10Taskbar-\(UUID().uuidString).iconset", isDirectory: true)

try fm.createDirectory(at: tempIconsetURL, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tempIconsetURL) }

func renderIcon(pixelSize: Int) -> CGImage {
    let s = CGFloat(pixelSize)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS icon safe inset (~10% padding around rounded squircle)
    let pad = s * 0.098
    let iconRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cornerRadius = iconRect.width * 0.225

    // Subtle drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.036,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
    )
    let bgPath = CGPath(roundedRect: iconRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.addPath(bgPath)
    ctx.setFillColor(CGColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for interior artwork
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    // Rich deep slate-blue desktop gradient
    let bgGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.10, green: 0.16, blue: 0.27, alpha: 1.0),
            CGColor(red: 0.07, green: 0.10, blue: 0.17, alpha: 1.0),
            CGColor(red: 0.05, green: 0.07, blue: 0.11, alpha: 1.0)
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: iconRect.minX, y: iconRect.maxY),
        end: CGPoint(x: iconRect.maxX, y: iconRect.minY),
        options: []
    )

    // Soft ambient cyan glow behind desktop windows
    let glowGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.24, green: 0.72, blue: 1.0, alpha: 0.26),
            CGColor(red: 0.24, green: 0.72, blue: 1.0, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: iconRect.midX, y: iconRect.minY + iconRect.height * 0.42),
        startRadius: 0,
        endCenter: CGPoint(x: iconRect.midX, y: iconRect.minY + iconRect.height * 0.42),
        endRadius: iconRect.width * 0.52,
        options: []
    )

    // Stylized floating desktop windows above the taskbar
    let backWin = CGRect(
        x: iconRect.minX + iconRect.width * 0.14,
        y: iconRect.minY + iconRect.height * 0.40,
        width: iconRect.width * 0.50,
        height: iconRect.height * 0.40
    )
    let backWinPath = CGPath(roundedRect: backWin, cornerWidth: s * 0.025, cornerHeight: s * 0.025, transform: nil)
    ctx.addPath(backWinPath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.11))
    ctx.fillPath()
    ctx.addPath(backWinPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.setLineWidth(max(1, s * 0.004))
    ctx.strokePath()

    // Foreground active window
    let frontWin = CGRect(
        x: iconRect.minX + iconRect.width * 0.34,
        y: iconRect.minY + iconRect.height * 0.34,
        width: iconRect.width * 0.52,
        height: iconRect.height * 0.42
    )
    let frontWinPath = CGPath(roundedRect: frontWin, cornerWidth: s * 0.026, cornerHeight: s * 0.026, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.addPath(frontWinPath)
    ctx.setFillColor(CGColor(red: 0.16, green: 0.22, blue: 0.32, alpha: 0.94))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle titlebar inside foreground window
    ctx.saveGState()
    ctx.addPath(frontWinPath)
    ctx.clip()
    let titleBarRect = CGRect(x: frontWin.minX, y: frontWin.maxY - frontWin.height * 0.19, width: frontWin.width, height: frontWin.height * 0.19)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.08))
    ctx.fill(titleBarRect)
    ctx.restoreGState()

    ctx.addPath(frontWinPath)
    ctx.setStrokeColor(CGColor(red: 0.36, green: 0.78, blue: 1.0, alpha: 0.55))
    ctx.setLineWidth(max(1, s * 0.005))
    ctx.strokePath()

    // Signature Windows 10 bottom taskbar strip
    let barHeight = iconRect.height * 0.24
    let barRect = CGRect(x: iconRect.minX, y: iconRect.minY, width: iconRect.width, height: barHeight)
    ctx.setFillColor(CGColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 0.96))
    ctx.fill(barRect)

    // Crisp top hairline of taskbar
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.20))
    ctx.fill(CGRect(x: barRect.minX, y: barRect.maxY - max(1, s * 0.005), width: barRect.width, height: max(1, s * 0.005)))

    // Start 2x2 grid icon on left of taskbar
    let gridSize = barHeight * 0.42
    let cellGap = gridSize * 0.16
    let cellSize = (gridSize - cellGap) / 2
    let gridX = barRect.minX + iconRect.width * 0.115
    let gridY = barRect.midY - gridSize / 2
    ctx.setFillColor(CGColor(red: 0.30, green: 0.76, blue: 1.0, alpha: 1.0))
    for row in 0..<2 {
        for col in 0..<2 {
            let cx = gridX + CGFloat(col) * (cellSize + cellGap)
            let cy = gridY + CGFloat(row) * (cellSize + cellGap)
            ctx.fill(CGRect(x: cx, y: cy, width: cellSize, height: cellSize))
        }
    }

    // Active Windows 10 taskbar tile (highlighted + full cyan bottom underline)
    let tile1X = gridX + gridSize + iconRect.width * 0.055
    let tile1W = iconRect.width * 0.27
    let tileH = barHeight - max(1, s * 0.005)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.fill(CGRect(x: tile1X, y: barRect.minY, width: tile1W, height: tileH))
    // Active tile cyan bottom accent
    let accentH = max(2, barHeight * 0.13)
    ctx.setFillColor(CGColor(red: 0.30, green: 0.76, blue: 1.0, alpha: 1.0))
    ctx.fill(CGRect(x: tile1X, y: barRect.minY, width: tile1W, height: accentH))
    // Mini icon + title line inside active tile
    let miniDot = barHeight * 0.30
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.90))
    ctx.fill(CGRect(x: tile1X + tile1W * 0.12, y: barRect.midY - miniDot / 2, width: miniDot, height: miniDot))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.75))
    ctx.fill(CGRect(x: tile1X + tile1W * 0.12 + miniDot + s * 0.014, y: barRect.midY - s * 0.012, width: tile1W * 0.45, height: max(2, s * 0.024)))

    // Second (inactive) taskbar tile
    let tile2X = tile1X + tile1W + iconRect.width * 0.022
    let tile2W = iconRect.width * 0.24
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.07))
    ctx.fill(CGRect(x: tile2X, y: barRect.minY, width: tile2W, height: tileH))
    ctx.setFillColor(CGColor(red: 0.30, green: 0.76, blue: 1.0, alpha: 0.55))
    ctx.fill(CGRect(x: tile2X + tile2W * 0.12, y: barRect.minY, width: tile2W * 0.76, height: accentH * 0.85))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.55))
    ctx.fill(CGRect(x: tile2X + tile2W * 0.14, y: barRect.midY - miniDot / 2, width: miniDot, height: miniDot))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.40))
    ctx.fill(CGRect(x: tile2X + tile2W * 0.14 + miniDot + s * 0.014, y: barRect.midY - s * 0.012, width: tile2W * 0.38, height: max(2, s * 0.024)))

    // Outer squircle crisp rim highlight
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1, s * 0.006))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in sizes {
    let cgImg = renderIcon(pixelSize: px)
    let rep = NSBitmapImageRep(cgImage: cgImg)
    rep.size = NSSize(width: px, height: px)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG for \(filename)")
    }
    try pngData.write(to: tempIconsetURL.appendingPathComponent(filename))
}

let outURL = URL(fileURLWithPath: outputICNSPath)
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tempIconsetURL.path, "-o", outURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fatalError("iconutil failed with status \(proc.terminationStatus)")
}
print("Generated \(outURL.path)")
