import UIKit

/// Transparent overlay view that routes iPad multi-touch, trackpad/mouse hover,
/// and UIKey presses directly into ra2_hal_input.
///
/// Keyboard and pointer input come from UIKit only (pressesBegan/pressesEnded,
/// indirect-pointer touches, hover and scroll gestures). GCKeyboard / GCMouse
/// are deliberately not used: they report the same hardware events a second
/// time.
final class RA2TouchInputView: UIView, UIPointerInteractionDelegate {
    private var hoverPoint: CGPoint = .zero
    /// Pointer diagnostics for ra2_host.log: first 40 events of each kind, then every 200th.
    private var diagCounts: [String: Int] = [:]
    /// Buttons currently held on the indirect pointer: bit 0 = left, bit 1 = right.
    /// UIKit clears event.buttonMask when a button is released, so the release
    /// must use the button remembered at press time.
    private var pointerButtonsDown: Int = 0

    override var canBecomeFirstResponder: Bool { true }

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
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.cancelsTouchesInView = false
        addGestureRecognizer(hover)

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleIndirectScroll(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.minimumNumberOfTouches = 0
        scroll.maximumNumberOfTouches = 0
        scroll.cancelsTouchesInView = false
        addGestureRecognizer(scroll)

        // Hide the iPadOS pointer over the game; the game draws its own cursor.
        addInteraction(UIPointerInteraction(delegate: self))
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        UIPointerStyle.hidden()
    }

    private func diag(_ kind: String, _ text: @autoclosure () -> String) {
        let n = (diagCounts[kind] ?? 0) + 1
        diagCounts[kind] = n
        if n <= 40 || n % 200 == 0 {
            RA2HostLog.log("[ptr] \(kind) #\(n) \(text()) bounds=\(Int(bounds.width))x\(Int(bounds.height))")
        }
    }

    private static func touchTypeName(_ t: UITouch.TouchType) -> String {
        switch t {
        case .direct: return "direct"
        case .indirect: return "indirect"
        case .pencil: return "pencil"
        case .indirectPointer: return "indirectPointer"
        @unknown default: return "type\(t.rawValue)"
        }
    }

    private func diagTouches(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
        guard let t = touches.first else { return }
        let pt = t.location(in: self)
        let mask = event?.buttonMask.rawValue ?? -1
        diag("touch." + Self.touchTypeName(t.type) + "." + phase,
             "n=\(touches.count) pt=(\(Int(pt.x)),\(Int(pt.y))) buttonMask=\(mask)")
    }

    // MARK: - Direct Multi-Touch -> ra2_input_touch_event

    private func dispatchTouches(_ touches: Set<UITouch>, phase: ra2_touch_phase_t) {
        let nowMs = ra2_hal_time_ms()
        for touch in touches {
            let pt = touch.location(in: self)
            var ev = ra2_touch_event_t(
                touch_id: UInt64(bitPattern: Int64(ObjectIdentifier(touch).hashValue)),
                phase: phase,
                screen_x: Float(pt.x),
                screen_y: Float(pt.y),
                timestamp_ms: nowMs
            )
            ra2_input_touch_event(&ev)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        becomeFirstResponder()
        diagTouches("began", touches, event)
        // If indirect pointer (external mouse/trackpad click), route directly as mouse button
        if let first = touches.first, first.type == .indirectPointer {
            let pt = first.location(in: self)
            hoverPoint = pt
            var mask = Self.pointerMask(event)
            if mask == 0 { mask = 1 } // no mask reported: treat as left button
            let pressed = mask & ~pointerButtonsDown
            pointerButtonsDown |= mask
            if pressed & 1 != 0 { ra2_input_mouse_button(0, true, Float(pt.x), Float(pt.y)) }
            if pressed & 2 != 0 { ra2_input_mouse_button(1, true, Float(pt.x), Float(pt.y)) }
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_BEGAN)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        diagTouches("moved", touches, event)
        if let first = touches.first, first.type == .indirectPointer {
            let pt = first.location(in: self)
            ra2_input_mouse_move(Float(pt.x), Float(pt.y))
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_MOVED)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        diagTouches("ended", touches, event)
        if let first = touches.first, first.type == .indirectPointer {
            let pt = first.location(in: self)
            hoverPoint = pt
            releasePointerButtons(stillDown: Self.pointerMask(event), at: pt)
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_ENDED)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        diagTouches("cancelled", touches, event)
        if let first = touches.first, first.type == .indirectPointer {
            releasePointerButtons(stillDown: 0, at: first.location(in: self))
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_CANCELLED)
    }

    // MARK: - Indirect pointer buttons

    private static func pointerMask(_ event: UIEvent?) -> Int {
        guard let mask = event?.buttonMask else { return 0 }
        var bits = 0
        if mask.contains(.primary) { bits |= 1 }
        if mask.contains(.secondary) { bits |= 2 }
        return bits
    }

    /// Releases pointer buttons that are no longer held. If UIKit reports no
    /// buttons (the usual case on release), every remembered button is released.
    /// Releases any held indirect pointer buttons (e.g. when resigning active).
    func releaseAllInputs() {
        releasePointerButtons(stillDown: 0, at: hoverPoint)
    }

    private func releasePointerButtons(stillDown: Int, at pt: CGPoint) {
        let released = pointerButtonsDown & ~stillDown
        pointerButtonsDown &= stillDown
        if released & 1 != 0 { ra2_input_mouse_button(0, false, Float(pt.x), Float(pt.y)) }
        if released & 2 != 0 { ra2_input_mouse_button(1, false, Float(pt.x), Float(pt.y)) }
    }

    // MARK: - Pointer Hover & Wheel

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        let pt = recognizer.location(in: self)
        diag("hover.state\(recognizer.state.rawValue)", "pt=(\(Int(pt.x)),\(Int(pt.y)))")
        hoverPoint = pt
        ra2_input_mouse_move(Float(pt.x), Float(pt.y))
    }

    @objc private func handleIndirectScroll(_ recognizer: UIPanGestureRecognizer) {
        let dy = recognizer.translation(in: self).y
        diag("scroll.state\(recognizer.state.rawValue)", "dy=\(Int(dy))")
        if abs(dy) >= 4.0 {
            let delta: Int32 = dy > 0 ? 120 : -120
            ra2_input_mouse_wheel(delta, Float(hoverPoint.x), Float(hoverPoint.y))
            recognizer.setTranslation(.zero, in: self)
        }
    }

    // MARK: - UIKey Hardware Keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let vk = Self.win32VK(for: key.keyCode) {
                let ch: UInt32 = key.characters.unicodeScalars.first?.value ?? 0
                ra2_input_key_event(vk, true, ch)
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let vk = Self.win32VK(for: key.keyCode) {
                ra2_input_key_event(vk, false, 0)
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let vk = Self.win32VK(for: key.keyCode) {
                ra2_input_key_event(vk, false, 0)
                handled = true
            }
        }
        if !handled {
            super.pressesCancelled(presses, with: event)
        }
    }

    private static func win32VK(for usage: UIKeyboardHIDUsage) -> UInt8? {
        let raw = usage.rawValue
        let aRaw = UIKeyboardHIDUsage.keyboardA.rawValue
        let zRaw = UIKeyboardHIDUsage.keyboardZ.rawValue
        if raw >= aRaw && raw <= zRaw {
            return UInt8(0x41 + (raw - aRaw))
        }
        let oneRaw = UIKeyboardHIDUsage.keyboard1.rawValue
        let nineRaw = UIKeyboardHIDUsage.keyboard9.rawValue
        if raw >= oneRaw && raw <= nineRaw {
            return UInt8(0x31 + (raw - oneRaw))
        }
        let f1Raw = UIKeyboardHIDUsage.keyboardF1.rawValue
        let f12Raw = UIKeyboardHIDUsage.keyboardF12.rawValue
        if raw >= f1Raw && raw <= f12Raw {
            return UInt8(Int(RA2_VK_F1) + (raw - f1Raw))
        }
        switch usage {
        case .keyboard0:
            return 0x30
        case .keyboardReturnOrEnter: return UInt8(RA2_VK_RETURN)
        case .keyboardEscape:        return UInt8(RA2_VK_ESCAPE)
        case .keyboardDeleteOrBackspace: return UInt8(RA2_VK_BACK)
        case .keyboardTab:           return UInt8(RA2_VK_TAB)
        case .keyboardSpacebar:      return UInt8(RA2_VK_SPACE)
        case .keyboardDeleteForward: return UInt8(RA2_VK_DELETE)
        case .keyboardLeftArrow:     return UInt8(RA2_VK_LEFT)
        case .keyboardUpArrow:       return UInt8(RA2_VK_UP)
        case .keyboardRightArrow:    return UInt8(RA2_VK_RIGHT)
        case .keyboardDownArrow:     return UInt8(RA2_VK_DOWN)
        case .keyboardLeftShift, .keyboardRightShift:     return UInt8(RA2_VK_SHIFT)
        case .keyboardLeftControl, .keyboardRightControl: return UInt8(RA2_VK_CONTROL)
        case .keyboardLeftAlt, .keyboardRightAlt:         return UInt8(RA2_VK_MENU)
        default:
            return nil
        }
    }
}
