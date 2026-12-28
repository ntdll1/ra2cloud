import GameController
import UIKit

/// Transparent overlay view that routes iPad multi-touch, trackpad/mouse hover,
/// UIKey presses, and GCKeyboard / GCMouse events directly into ra2_hal_input.
final class RA2TouchInputView: UIView {
    private var hoverPoint: CGPoint = .zero
    private var mouseObserversInstalled = false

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
        addGestureRecognizer(hover)

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleIndirectScroll(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.minimumNumberOfTouches = 0
        scroll.maximumNumberOfTouches = 0
        addGestureRecognizer(scroll)

        installGameControllerObservers()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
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
        // If indirect pointer (external mouse/trackpad click), route directly as mouse button
        if let first = touches.first, first.type == .indirectPointer {
            let pt = first.location(in: self)
            let isRight = (event?.buttonMask.contains(.secondary) ?? false)
            ra2_input_mouse_button(isRight ? 1 : 0, true, Float(pt.x), Float(pt.y))
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_BEGAN)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let first = touches.first, first.type == .indirectPointer {
            let pt = first.location(in: self)
            ra2_input_mouse_move(Float(pt.x), Float(pt.y))
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_MOVED)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let first = touches.first, first.type == .indirectPointer {
            let pt = first.location(in: self)
            let isRight = (event?.buttonMask.contains(.secondary) ?? false)
            ra2_input_mouse_button(isRight ? 1 : 0, false, Float(pt.x), Float(pt.y))
            return
        }
        dispatchTouches(touches, phase: RA2_TOUCH_ENDED)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        dispatchTouches(touches, phase: RA2_TOUCH_CANCELLED)
    }

    // MARK: - Pointer Hover & Wheel

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        let pt = recognizer.location(in: self)
        hoverPoint = pt
        ra2_input_mouse_move(Float(pt.x), Float(pt.y))
    }

    @objc private func handleIndirectScroll(_ recognizer: UIPanGestureRecognizer) {
        let dy = recognizer.translation(in: self).y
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

    // MARK: - GCKeyboard & GCMouse Pass-Through

    private func installGameControllerObservers() {
        guard !mouseObserversInstalled else { return }
        mouseObserversInstalled = true

        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardDidConnect(_:)),
            name: .GCKeyboardDidConnect, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(mouseDidConnect(_:)),
            name: .GCMouseDidConnect, object: nil
        )
        if let kb = GCKeyboard.coalesced {
            attachKeyboard(kb)
        }
        if let mouse = GCMouse.current {
            attachMouse(mouse)
        }
    }

    @objc private func keyboardDidConnect(_ note: Notification) {
        if let kb = note.object as? GCKeyboard {
            attachKeyboard(kb)
        }
    }

    @objc private func mouseDidConnect(_ note: Notification) {
        if let mouse = note.object as? GCMouse {
            attachMouse(mouse)
        }
    }

    private func attachKeyboard(_ kb: GCKeyboard) {
        kb.keyboardInput?.keyChangedHandler = { _, _, keyCode, pressed in
            if let vk = Self.win32VK(for: UIKeyboardHIDUsage(rawValue: keyCode.rawValue) ?? .keyboardErrorUndefined) {
                ra2_input_key_event(vk, pressed, 0)
            }
        }
    }

    private func attachMouse(_ mouse: GCMouse) {
        mouse.mouseInput?.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self = self else { return }
            ra2_input_mouse_button(1, pressed, Float(self.hoverPoint.x), Float(self.hoverPoint.y))
        }
        mouse.mouseInput?.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self = self else { return }
            ra2_input_mouse_button(2, pressed, Float(self.hoverPoint.x), Float(self.hoverPoint.y))
        }
    }

    private static func win32VK(for usage: UIKeyboardHIDUsage) -> UInt8? {
        switch usage {
        case .keyboardA ... .keyboardZ:
            return UInt8(0x41 + (usage.rawValue - UIKeyboardHIDUsage.keyboardA.rawValue))
        case .keyboard1 ... .keyboard9:
            return UInt8(0x31 + (usage.rawValue - UIKeyboardHIDUsage.keyboard1.rawValue))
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
        case .keyboardF1 ... .keyboardF12:
            return UInt8(Int(RA2_VK_F1) + (usage.rawValue - UIKeyboardHIDUsage.keyboardF1.rawValue))
        default:
            return nil
        }
    }
}
