import AppKit

/// Draws an iOS-style folder icon: a tinted rounded square with a 3×3 grid of mini app icons.
enum FolderIcon {
    static func image(apps: [String], tint: FolderTint, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(apps: apps, tint: tint, in: rect)
            return true
        }
    }

    static func draw(apps: [String], tint: FolderTint, in rect: NSRect) {
        let side = rect.width
        // Same proportions as the macOS app icon grid (824pt body on a 1024pt canvas).
        let body = rect.insetBy(dx: side * 0.098, dy: side * 0.098)
        let radius = body.width * 0.225
        let shape = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = side * 0.02
        shadow.shadowOffset = NSSize(width: 0, height: -side * 0.01)
        shadow.set()
        tint.colors.bottom.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSGradient(starting: tint.colors.top, ending: tint.colors.bottom)?.draw(in: shape, angle: -90)

        let rim = NSBezierPath(roundedRect: body.insetBy(dx: side * 0.004, dy: side * 0.004),
                               xRadius: radius, yRadius: radius)
        rim.lineWidth = side * 0.006
        NSColor.white.withAlphaComponent(0.35).setStroke()
        rim.stroke()

        let padding = body.width * 0.11
        let gap = body.width * 0.05
        let cell = (body.width - 2 * padding - 2 * gap) / 3
        for (index, path) in apps.prefix(9).enumerated() {
            let column = CGFloat(index % 3)
            let row = CGFloat(index / 3)
            let x = body.minX + padding + column * (cell + gap)
            let y = body.maxY - padding - (row + 1) * cell - row * gap
            // App icons carry ~10% transparent margin, so draw them a little larger than the cell.
            let iconRect = NSRect(x: x, y: y, width: cell, height: cell).insetBy(dx: -cell * 0.1, dy: -cell * 0.1)
            AppInfo.icon(for: path).draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
        }
    }

    static func png(apps: [String], tint: FolderTint, pixels: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        draw(apps: apps, tint: tint, in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// Writes a full .icns (16–1024 px) via an .iconset and `iconutil`.
    static func writeICNS(apps: [String], tint: FolderTint, to destination: URL) throws {
        let fm = FileManager.default
        let iconset = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset", isDirectory: true)
        try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: iconset) }

        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 2 ? "@2x" : ""
                guard let data = png(apps: apps, tint: tint, pixels: base * scale) else { continue }
                try data.write(to: iconset.appendingPathComponent("icon_\(base)x\(base)\(suffix).png"))
            }
        }
        try? fm.removeItem(at: destination)
        try Shell.run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", destination.path])
    }

    /// Icon for the manager app itself, built from whatever stock apps exist on this Mac.
    static func writeAppIcon(to destination: URL) throws {
        let candidates = ["Safari", "Mail", "Messages", "Maps", "Photos", "Music", "Notes", "Calendar", "Reminders"]
        let apps = candidates.compactMap { name -> String? in
            ["/Applications/\(name).app", "/System/Applications/\(name).app", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/\(name).app"]
                .first(where: AppInfo.exists)
        }
        try writeICNS(apps: apps, tint: .blue, to: destination)
    }
}
