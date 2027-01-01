import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Pure geometry and compact HUD layout solver for the 4:3 Red Alert 2 / Yuri's Revenge
/// Metal canvas, touch overlay, and tactical HUD across Universal iPhone & iPad screens.
///
/// Invariant for zero touch offset:
///   `RA2MetalView`, `RA2TouchInputView`, and `RA2HostCursorOverlayView` all share the
///   exact `canvasFrameInView` frame (`safeLeft .. containerWidth - safeRight` horizontally,
///   `safeTop .. containerHeight` vertically). `RA2MetalView.syncViewportBounds()` publishes
///   `canvasFrameInView.size` to `ra2_video_set_viewport`, while `RA2TouchInputView` forwards
///   `touch.location(in: touchView)` in `0 .. canvasFrameInView.width` / `0 .. height`.
enum RA2GameViewportLayout {
    /// Width of the classic RA2 / Yuri's Revenge right-side build sidebar in game pixels.
    static let buildSidebarWidthGamePixels: Double = 168.0

    struct Rect: Equatable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        var minX: Double { x }
        var minY: Double { y }
        var maxX: Double { x + width }
        var maxY: Double { y + height }
        var midX: Double { x + width * 0.5 }
        var midY: Double { y + height * 0.5 }

        func intersects(_ other: Rect) -> Bool {
            maxX > other.minX && minX < other.maxX && maxY > other.minY && minY < other.maxY
        }

        #if canImport(CoreGraphics)
        var cgRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
        #endif
    }

    struct SafeInsets: Equatable {
        var top: Double
        var left: Double
        var bottom: Double
        var right: Double

        static let zero = SafeInsets(top: 0, left: 0, bottom: 0, right: 0)

        init(top: Double, left: Double, bottom: Double, right: Double) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }

        #if canImport(UIKit)
        init(_ insets: UIEdgeInsets) {
            self.top = Double(insets.top)
            self.left = Double(insets.left)
            self.bottom = Double(insets.bottom)
            self.right = Double(insets.right)
        }
        #endif
    }

    struct HUDMetrics: Equatable {
        var isCompact: Bool
        var leadingMargin: Double
        var topMargin: Double
        var statusHeight: Double
        var statusFontSize: Double
        var perfTopSpacing: Double
        var perfHeight: Double
        var perfFontSize: Double
        var hudWidth: Double
        var hudSpacing: Double
        var hudButtonFontSize: Double
        var hudButtonVerticalInset: Double
        var hudButtonHorizontalInset: Double
        var maxTopLabelWidth: Double
    }

    struct ResolvedLayout: Equatable {
        var containerWidth: Double
        var containerHeight: Double
        var safeInsets: SafeInsets
        var gameWidth: Int
        var gameHeight: Int
        var canvasFrameInView: Rect
        var fittedGameRectInCanvas: Rect
        var fittedGameRectInView: Rect
        var rightBuildSidebarRectInView: Rect
        var hudMetrics: HUDMetrics
        var statusLabelMaxFrameInView: Rect
        var perfLabelMaxFrameInView: Rect
        var estimatedHUDStackFrameInView: Rect

        func viewToCanvasPoint(viewX: Double, viewY: Double) -> (x: Double, y: Double) {
            (viewX - canvasFrameInView.x, viewY - canvasFrameInView.y)
        }

        /// Mirrors `ra2_video_screen_to_game` in `aot/hal/ra2_hal_video.c`.
        func canvasPointToGamePixel(
            canvasX: Double,
            canvasY: Double,
            zoom: Double = 1.0,
            panX: Double = 0.0,
            panY: Double = 0.0
        ) -> (inside: Bool, gameX: Int, gameY: Int) {
            let gw = max(gameWidth, 1)
            let gh = max(gameHeight, 1)
            let fw = max(fittedGameRectInCanvas.width, 1e-6)
            let fh = max(fittedGameRectInCanvas.height, 1e-6)
            let nx = (canvasX - fittedGameRectInCanvas.x) / fw
            let ny = (canvasY - fittedGameRectInCanvas.y) / fh
            let inside = (nx >= 0.0 && nx <= 1.0 && ny >= 0.0 && ny <= 1.0)

            let clampedZoom = min(max(zoom, 1.0), 4.0)
            let maxPan = 0.5 * (1.0 - 1.0 / clampedZoom)
            let clampedPanX = min(max(panX, -maxPan), maxPan)
            let clampedPanY = min(max(panY, -maxPan), maxPan)

            let u = (nx - 0.5) / clampedZoom + 0.5 + clampedPanX
            let v = (ny - 0.5) / clampedZoom + 0.5 + clampedPanY

            var gx = Int(floor(u * Double(gw)))
            var gy = Int(floor(v * Double(gh)))
            if gx < 0 { gx = 0 }
            if gy < 0 { gy = 0 }
            if gx >= gw { gx = gw - 1 }
            if gy >= gh { gy = gh - 1 }
            return (inside, gx, gy)
        }

        func viewPointToGamePixel(
            viewX: Double,
            viewY: Double,
            zoom: Double = 1.0,
            panX: Double = 0.0,
            panY: Double = 0.0
        ) -> (inside: Bool, gameX: Int, gameY: Int) {
            let local = viewToCanvasPoint(viewX: viewX, viewY: viewY)
            return canvasPointToGamePixel(
                canvasX: local.x,
                canvasY: local.y,
                zoom: zoom,
                panX: panX,
                panY: panY
            )
        }

        /// Mirrors `ra2_video_game_to_screen` in `aot/hal/ra2_hal_video.c` and maps back to root `view` space.
        func gamePixelToViewPoint(
            gameX: Int,
            gameY: Int,
            zoom: Double = 1.0,
            panX: Double = 0.0,
            panY: Double = 0.0
        ) -> (viewX: Double, viewY: Double) {
            let gw = Double(max(gameWidth, 1))
            let gh = Double(max(gameHeight, 1))
            let clampedZoom = min(max(zoom, 1.0), 4.0)
            let maxPan = 0.5 * (1.0 - 1.0 / clampedZoom)
            let clampedPanX = min(max(panX, -maxPan), maxPan)
            let clampedPanY = min(max(panY, -maxPan), maxPan)

            let u = (Double(gameX) + 0.5) / gw
            let v = (Double(gameY) + 0.5) / gh
            let nx = (u - 0.5 - clampedPanX) * clampedZoom + 0.5
            let ny = (v - 0.5 - clampedPanY) * clampedZoom + 0.5

            let localX = fittedGameRectInCanvas.x + nx * fittedGameRectInCanvas.width
            let localY = fittedGameRectInCanvas.y + ny * fittedGameRectInCanvas.height
            return (canvasFrameInView.x + localX, canvasFrameInView.y + localY)
        }
    }

    static func resolve(
        containerWidth: Double,
        containerHeight: Double,
        safeInsets: SafeInsets,
        gameWidth: Int = 800,
        gameHeight: Int = 600,
        isPhoneIdiom: Bool = false
    ) -> ResolvedLayout {
        let cw = max(containerWidth, 1.0)
        let ch = max(containerHeight, 1.0)
        let safeLeft = min(max(safeInsets.left, 0.0), cw)
        let safeRight = min(max(safeInsets.right, 0.0), max(0.0, cw - safeLeft))
        let safeTop = min(max(safeInsets.top, 0.0), ch)
        let safeBottom = min(max(safeInsets.bottom, 0.0), max(0.0, ch - safeTop))

        let canvasW = max(1.0, cw - safeLeft - safeRight)
        let canvasH = max(1.0, ch - safeTop)
        let canvasFrame = Rect(x: safeLeft, y: safeTop, width: canvasW, height: canvasH)

        let gwInt = max(gameWidth, 1)
        let ghInt = max(gameHeight, 1)
        let gw = Double(gwInt)
        let gh = Double(ghInt)

        let scale = min(canvasW / gw, canvasH / gh)
        let fitW = gw * scale
        let fitH = gh * scale
        let fitLocalX = (canvasW - fitW) * 0.5
        let fitLocalY = (canvasH - fitH) * 0.5

        let fittedInCanvas = Rect(x: fitLocalX, y: fitLocalY, width: fitW, height: fitH)
        let fittedInView = Rect(
            x: canvasFrame.x + fitLocalX,
            y: canvasFrame.y + fitLocalY,
            width: fitW,
            height: fitH
        )

        let sidebarW = min(buildSidebarWidthGamePixels, gw) * scale
        let sidebarRect = Rect(
            x: fittedInView.maxX - sidebarW,
            y: fittedInView.minY,
            width: sidebarW,
            height: fittedInView.height
        )

        let isCompact = isPhoneIdiom || ch < 500.0
        let leadingMargin = isCompact ? 8.0 : 12.0
        let topMargin = isCompact ? 6.0 : 8.0
        let statusHeight = isCompact ? 20.0 : 24.0
        let statusFontSize = isCompact ? 10.5 : 12.0
        let perfTopSpacing = isCompact ? 3.0 : 4.0
        let perfHeight = isCompact ? 18.0 : 22.0
        let perfFontSize = isCompact ? 10.0 : 11.0
        let hudWidth = isCompact ? 64.0 : 72.0
        let hudSpacing = isCompact ? 6.0 : 8.0
        let hudButtonFontSize = isCompact ? 12.0 : 13.0
        let hudButtonVInset = isCompact ? 7.0 : 8.0
        let hudButtonHInset = isCompact ? 8.0 : 10.0

        let hudOriginX = safeLeft + leadingMargin
        let availableBeforeSidebar = floor(sidebarRect.minX - 12.0 - hudOriginX)
        let capLimit = isCompact ? 320.0 : 460.0
        let maxTopLabelWidth = max(96.0, min(capLimit, availableBeforeSidebar))

        let metrics = HUDMetrics(
            isCompact: isCompact,
            leadingMargin: leadingMargin,
            topMargin: topMargin,
            statusHeight: statusHeight,
            statusFontSize: statusFontSize,
            perfTopSpacing: perfTopSpacing,
            perfHeight: perfHeight,
            perfFontSize: perfFontSize,
            hudWidth: hudWidth,
            hudSpacing: hudSpacing,
            hudButtonFontSize: hudButtonFontSize,
            hudButtonVerticalInset: hudButtonVInset,
            hudButtonHorizontalInset: hudButtonHInset,
            maxTopLabelWidth: maxTopLabelWidth
        )

        let statusY = safeTop + topMargin
        let statusFrame = Rect(
            x: hudOriginX,
            y: statusY,
            width: maxTopLabelWidth,
            height: statusHeight
        )
        let perfY = statusFrame.maxY + perfTopSpacing
        let perfFrame = Rect(
            x: hudOriginX,
            y: perfY,
            width: maxTopLabelWidth,
            height: perfHeight
        )

        let buttonHeight = ceil(hudButtonFontSize * 1.25) + hudButtonVInset * 2.0
        let stackHeight = buttonHeight * 3.0 + hudSpacing * 2.0
        let minStackTop = perfFrame.maxY + 8.0
        let maxStackBottom = max(minStackTop + stackHeight, ch - safeBottom - 8.0)
        var stackTop = (ch - stackHeight) * 0.5
        if stackTop < minStackTop {
            stackTop = minStackTop
        }
        if stackTop + stackHeight > maxStackBottom {
            stackTop = max(minStackTop, maxStackBottom - stackHeight)
        }
        let stackFrame = Rect(
            x: hudOriginX,
            y: stackTop,
            width: hudWidth,
            height: stackHeight
        )

        return ResolvedLayout(
            containerWidth: cw,
            containerHeight: ch,
            safeInsets: SafeInsets(top: safeTop, left: safeLeft, bottom: safeBottom, right: safeRight),
            gameWidth: gwInt,
            gameHeight: ghInt,
            canvasFrameInView: canvasFrame,
            fittedGameRectInCanvas: fittedInCanvas,
            fittedGameRectInView: fittedInView,
            rightBuildSidebarRectInView: sidebarRect,
            hudMetrics: metrics,
            statusLabelMaxFrameInView: statusFrame,
            perfLabelMaxFrameInView: perfFrame,
            estimatedHUDStackFrameInView: stackFrame
        )
    }
}
