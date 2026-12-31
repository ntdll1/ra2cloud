import UIKit

/// Host fallback pointer for menus. iPadOS hides the system pointer while the
/// pointer is locked, so in mouse mode the host draws a small arrow (or wait
/// shape) itself whenever the runtime says the system cursor should be visible.
/// In touch mode, or when the game hides the cursor (it draws its own), nothing
/// is drawn, so there is no double cursor.
///
/// Implemented as a UIKit subview rather than a Metal quad: it needs no extra
/// pipeline or shader, is laid out in the same logical points the input path
/// uses, and never takes part in hit testing (isUserInteractionEnabled = false),
/// so it cannot steal touches or pointer events from RA2TouchInputView.
final class RA2HostCursorOverlayView: UIView {
    private let shape = CAShapeLayer()
    private var displayLink: CADisplayLink?
    private var lastIDC: UInt32 = 0
    private var lastVisible = false
    private var loggedChanges = 0

    /// Arrow size in points (the classic 12x19 arrow proportions).
    private let arrowSize = CGSize(width: 14, height: 22)

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isOpaque = false
        shape.fillColor = UIColor.white.cgColor
        shape.strokeColor = UIColor.black.cgColor
        shape.lineWidth = 1.0
        shape.lineJoin = .round
        shape.isHidden = true
        layer.addSublayer(shape)
        applyShape(idc: RA2_IDC_ARROW)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startDisplayLink()
        } else {
            stopDisplayLink()
        }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(refresh))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func refresh() {
        var o = ra2_host_cursor_overlay_t()
        ra2_input_get_host_cursor_overlay(&o)
        if o.idc != lastIDC {
            applyShape(idc: o.idc)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if o.visible {
            // Hotspot is the top-left corner of the arrow.
            shape.position = CGPoint(x: CGFloat(o.screen_x), y: CGFloat(o.screen_y))
        }
        shape.isHidden = !o.visible
        CATransaction.commit()
        if o.visible != lastVisible && loggedChanges < 40 {
            loggedChanges += 1
            RA2HostLog.log("[cursor] host overlay visible=\(o.visible) idc=\(o.idc) game=(\(o.game_x),\(o.game_y)) view=(\(Int(o.screen_x)),\(Int(o.screen_y))) dev=\(ra2_input_get_last_device().rawValue)")
        }
        lastVisible = o.visible
    }

    private func applyShape(idc: UInt32) {
        lastIDC = idc
        let path = UIBezierPath()
        let w = arrowSize.width
        let h = arrowSize.height
        if idc == RA2_IDC_WAIT {
            // Hourglass: two triangles meeting in the middle, hotspot top-left.
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: w, y: 0))
            path.addLine(to: CGPoint(x: 0, y: h))
            path.addLine(to: CGPoint(x: w, y: h))
            path.close()
        } else {
            // Arrow with hotspot at (0, 0).
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: 0, y: h * 0.84))
            path.addLine(to: CGPoint(x: w * 0.25, y: h * 0.64))
            path.addLine(to: CGPoint(x: w * 0.42, y: h))
            path.addLine(to: CGPoint(x: w * 0.58, y: h * 0.93))
            path.addLine(to: CGPoint(x: w * 0.42, y: h * 0.58))
            path.addLine(to: CGPoint(x: w * 0.75, y: h * 0.58))
            path.close()
        }
        shape.path = path.cgPath
        shape.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        shape.anchorPoint = CGPoint(x: 0, y: 0)
    }
}
