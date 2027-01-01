import UIKit

/// Renders decoded 24-bit RGB888 Red Alert 2 / Yuri's Revenge map previews into crisp
/// native light-mode images for the Room top-right preview cell and Map Picker rows.
/// Uses pure CoreGraphics drawing without any custom CALayer corner or border styling.
enum RA2MapPreviewImageRenderer {
    static let pickerThumbnailSize = CGSize(width: 88, height: 48)
    static let roomPreviewCanvasSize = CGSize(width: 336, height: 152)

    private final class CGImageBox {
        let image: CGImage
        init(_ image: CGImage) {
            self.image = image
        }
    }

    private static let cgImageCache: NSCache<NSString, CGImageBox> = {
        let cache = NSCache<NSString, CGImageBox>()
        cache.countLimit = 360
        return cache
    }()

    private static let pickerThumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        return cache
    }()

    private static let renderQueue = DispatchQueue(
        label: "com.ra2ipad.lobby.preview-image-render",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static var cachedLoadingThumb: UIImage?
    private static var cachedUnavailableThumb: UIImage?
    private static let placeholderLock = NSLock()

    static func cachedPickerThumbnail(forMapKey key: String) -> UIImage? {
        pickerThumbnailCache.object(forKey: key as NSString)
    }

    static func loadingPickerThumbnail() -> UIImage {
        placeholderLock.lock()
        defer { placeholderLock.unlock() }
        if let existing = cachedLoadingThumb {
            return existing
        }
        let img = drawPlaceholderBox(size: pickerThumbnailSize, text: "MAP", fontSize: 10)
        cachedLoadingThumb = img
        return img
    }

    static func unavailablePickerThumbnail() -> UIImage {
        placeholderLock.lock()
        defer { placeholderLock.unlock() }
        if let existing = cachedUnavailableThumb {
            return existing
        }
        let img = drawPlaceholderBox(size: pickerThumbnailSize, text: "N/A", fontSize: 10)
        cachedUnavailableThumb = img
        return img
    }

    /// Asynchronously renders and caches an `88 x 48 pt` Map Picker row thumbnail off the main thread.
    static func renderPickerThumbnailAsync(
        forMapKey key: String,
        preview: RA2DecodedMapPreview,
        completion: @escaping (UIImage) -> Void
    ) {
        if let hit = cachedPickerThumbnail(forMapKey: key) {
            DispatchQueue.main.async { completion(hit) }
            return
        }
        renderQueue.async {
            let rendered = renderPickerThumbnailSync(forMapKey: key, preview: preview)
            DispatchQueue.main.async {
                completion(rendered)
            }
        }
    }

    static func renderPickerThumbnailSync(
        forMapKey key: String,
        preview: RA2DecodedMapPreview
    ) -> UIImage {
        if let hit = pickerThumbnailCache.object(forKey: key as NSString) {
            return hit
        }
        guard let cgImg = makeOrCachedCGImage(forMapKey: key, preview: preview) else {
            return unavailablePickerThumbnail()
        }

        let size = pickerThumbnailSize
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let image = renderer.image { ctx in
            let fullRect = CGRect(origin: .zero, size: size)
            UIColor.secondarySystemGroupedBackground.setFill()
            ctx.fill(fullRect)

            let insetBounds = fullRect.insetBy(dx: 1.0, dy: 1.0)
            let mapRect = aspectFitRect(
                imageWidth: CGFloat(preview.width),
                imageHeight: CGFloat(preview.height),
                in: insetBounds
            )
            ctx.cgContext.interpolationQuality = .medium
            UIImage(cgImage: cgImg).draw(in: mapRect)

            // Subtle starting position dots so 2P/4P/6P/8P layouts are visible at a glance
            let dotFill = UIColor(red: 0.98, green: 0.80, blue: 0.16, alpha: 0.95)
            let dotStroke = UIColor(white: 0.08, alpha: 0.90)
            for sp in preview.spawnPoints {
                let cx = mapRect.minX + CGFloat(sp.normalizedX) * mapRect.width
                let cy = mapRect.minY + CGFloat(sp.normalizedY) * mapRect.height
                let r: CGFloat = 2.1
                let dotRect = CGRect(x: cx - r, y: cy - r, width: r * 2.0, height: r * 2.0)
                let path = UIBezierPath(ovalIn: dotRect)
                dotFill.setFill()
                path.fill()
                dotStroke.setStroke()
                path.lineWidth = 0.7
                path.stroke()
            }

            UIColor.separator.setStroke()
            let framePath = UIBezierPath(rect: fullRect.insetBy(dx: 0.25, dy: 0.25))
            framePath.lineWidth = 0.5
            framePath.stroke()
        }

        pickerThumbnailCache.setObject(image, forKey: key as NSString)
        return image
    }

    /// Renders the Room top-right preview canvas with numbered `1..8` starting position badges
    /// (tinting assigned positions with the corresponding player/AI slot color).
    static func renderRoomPreview(
        forMapKey key: String,
        preview: RA2DecodedMapPreview?,
        slots: [RA2RoomSlot],
        isDirectBridgeMode: Bool,
        isLoading: Bool,
        canvasSize: CGSize = roomPreviewCanvasSize
    ) -> UIImage {
        if isDirectBridgeMode {
            return drawPlaceholderBox(
                size: canvasSize,
                text: "Map Assigned by Remote Bridge",
                fontSize: 13
            )
        }
        guard let preview = preview,
              let cgImg = makeOrCachedCGImage(forMapKey: key, preview: preview)
        else {
            let label = isLoading ? "Loading Map Preview..." : "No Embedded Map Preview"
            return drawPlaceholderBox(size: canvasSize, text: label, fontSize: 13)
        }

        var slotColorHexByPosNumber: [Int: UInt32] = [:]
        for slot in slots where slot.kind == .human || slot.kind == .ai {
            let trimmedPos = slot.pos.trimmingCharacters(in: .whitespacesAndNewlines)
            if let zeroIdx = Int(trimmedPos), zeroIdx >= 0 && zeroIdx <= 7 {
                let posNo = zeroIdx + 1
                if slotColorHexByPosNumber[posNo] == nil {
                    slotColorHexByPosNumber[posNo] = RA2LobbyCatalog.colorItem(for: slot.color).rgbHex
                }
            }
        }

        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)

        return renderer.image { ctx in
            let fullRect = CGRect(origin: .zero, size: canvasSize)
            UIColor.secondarySystemGroupedBackground.setFill()
            ctx.fill(fullRect)

            let mapRect = aspectFitRect(
                imageWidth: CGFloat(preview.width),
                imageHeight: CGFloat(preview.height),
                in: fullRect.insetBy(dx: 2.0, dy: 2.0)
            )
            ctx.cgContext.interpolationQuality = .medium
            UIImage(cgImage: cgImg).draw(in: mapRect)

            UIColor.separator.setStroke()
            let innerFrame = UIBezierPath(rect: mapRect.insetBy(dx: 0.25, dy: 0.25))
            innerFrame.lineWidth = 0.5
            innerFrame.stroke()

            let badgeDiameter: CGFloat = 15.0
            let badgeRadius = badgeDiameter * 0.5
            let badgeFont = UIFont.systemFont(ofSize: 9.5, weight: .bold)
            let darkOutline = UIColor(white: 0.08, alpha: 0.92)
            let defaultGoldHex: UInt32 = 0xF5C518

            for sp in preview.spawnPoints {
                let rawX = mapRect.minX + CGFloat(sp.normalizedX) * mapRect.width
                let rawY = mapRect.minY + CGFloat(sp.normalizedY) * mapRect.height
                let cx = min(max(rawX, mapRect.minX + badgeRadius + 1.0), mapRect.maxX - badgeRadius - 1.0)
                let cy = min(max(rawY, mapRect.minY + badgeRadius + 1.0), mapRect.maxY - badgeRadius - 1.0)

                let badgeRect = CGRect(
                    x: cx - badgeRadius,
                    y: cy - badgeRadius,
                    width: badgeDiameter,
                    height: badgeDiameter
                )
                let hex = slotColorHexByPosNumber[sp.index] ?? defaultGoldHex
                let fillColor = uiColor(fromHex: hex, alpha: 0.96)
                let textColor = prefersDarkLabel(onHex: hex)
                    ? UIColor(white: 0.08, alpha: 1.0)
                    : UIColor.white

                let circle = UIBezierPath(ovalIn: badgeRect)
                fillColor.setFill()
                circle.fill()
                darkOutline.setStroke()
                circle.lineWidth = 1.15
                circle.stroke()

                let numText = "\(sp.index)" as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: badgeFont,
                    .foregroundColor: textColor
                ]
                let textSize = numText.size(withAttributes: attrs)
                let textOrigin = CGPoint(
                    x: cx - textSize.width * 0.5,
                    y: cy - textSize.height * 0.5
                )
                numText.draw(at: textOrigin, withAttributes: attrs)
            }

            UIColor.separator.setStroke()
            let outerFrame = UIBezierPath(rect: fullRect.insetBy(dx: 0.25, dy: 0.25))
            outerFrame.lineWidth = 0.5
            outerFrame.stroke()
        }
    }

    // MARK: - Private CoreGraphics Helpers

    private static func makeOrCachedCGImage(
        forMapKey key: String,
        preview: RA2DecodedMapPreview
    ) -> CGImage? {
        let cacheKey = "\(key)|\(preview.width)x\(preview.height)" as NSString
        if let hit = cgImageCache.object(forKey: cacheKey) {
            return hit.image
        }

        let pixelCount = preview.width * preview.height
        guard preview.width >= 4,
              preview.height >= 4,
              preview.rgbBytes.count >= pixelCount * 3
        else {
            return nil
        }

        var rgba = [UInt8](repeating: 255, count: pixelCount * 4)
        preview.rgbBytes.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for idx in 0..<pixelCount {
                let s = idx * 3
                let d = idx * 4
                rgba[d] = src[s]
                rgba[d + 1] = src[s + 1]
                rgba[d + 2] = src[s + 2]
            }
        }

        let rgbaData = Data(rgba)
        guard let provider = CGDataProvider(data: rgbaData as CFData) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let cgImage = CGImage(
            width: preview.width,
            height: preview.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: preview.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        cgImageCache.setObject(CGImageBox(cgImage), forKey: cacheKey)
        return cgImage
    }

    private static func drawPlaceholderBox(
        size: CGSize,
        text: String,
        fontSize: CGFloat
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            UIColor.secondarySystemGroupedBackground.setFill()
            ctx.fill(rect)

            let nsText = text as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: UIColor.secondaryLabel
            ]
            let textSize = nsText.size(withAttributes: attrs)
            let origin = CGPoint(
                x: max(4.0, (size.width - textSize.width) * 0.5),
                y: max(2.0, (size.height - textSize.height) * 0.5)
            )
            nsText.draw(at: origin, withAttributes: attrs)

            UIColor.separator.setStroke()
            let frame = UIBezierPath(rect: rect.insetBy(dx: 0.25, dy: 0.25))
            frame.lineWidth = 0.5
            frame.stroke()
        }
    }

    private static func aspectFitRect(
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        guard imageWidth > 0, imageHeight > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageWidth, bounds.height / imageHeight)
        let fittedW = imageWidth * scale
        let fittedH = imageHeight * scale
        let originX = bounds.minX + (bounds.width - fittedW) * 0.5
        let originY = bounds.minY + (bounds.height - fittedH) * 0.5
        return CGRect(x: originX, y: originY, width: fittedW, height: fittedH)
    }

    private static func uiColor(fromHex hex: UInt32, alpha: CGFloat) -> UIColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: alpha)
    }

    private static func prefersDarkLabel(onHex hex: UInt32) -> Bool {
        let r = Double((hex >> 16) & 0xFF)
        let g = Double((hex >> 8) & 0xFF)
        let b = Double(hex & 0xFF)
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance >= 145.0
    }
}
