import UIKit
import GameController

/// Transparent overlay view that routes iPad multi-touch, trackpad/mouse hover,
/// and UIKey presses directly into ra2_hal_input.
///
/// Keyboard input comes from UIKit (pressesBegan/pressesEnded). Pointer input
/// comes from UIKit (indirect-pointer touches, hover and scroll gestures) while
/// the pointer is unlocked, and from GCMouse while it is locked. The two are
/// never used at the same time: they report the same hardware events.
final class RA2TouchInputView: UIView, UIPointerInteractionDelegate {
    private var hoverPoint: CGPoint = .zero
    /// Pointer diagnostics for ra2_host.log: first 40 events of each kind, then every 200th.
    private var diagCounts: [String: Int] = [:]
    /// Pointer lock (root VC prefersPointerLocked): while locked, movement, buttons
    /// and wheel come only from GCMouse. Relative deltas are accumulated by the HAL
    /// (ra2_input_mouse_move_relative), whose cursor is the single pointer state, so
    /// SetCursorPos and finger touches stay consistent with it. UIKit may still
    /// deliver hover / indirect-pointer events while locked; those absolute
    /// positions are dropped here, and the HAL ignores them as well.
    /// GCMouse is ignored while unlocked, so the same event is never delivered twice.
    private var pointerLocked = false
    /// Buttons currently held through GCMouse while locked: bit 0 left, 1 right, 2 middle.
    private var gcButtonsDown: Int = 0
    private var mouseObservers: [NSObjectProtocol] = []
    /// Buttons currently held on the indirect pointer: bit 0 = left, bit 1 = right.
    /// UIKit clears event.buttonMask when a button is released, so the release
    /// must use the button remembered at press time.
    private var pointerButtonsDown: Int = 0
    /// Called with the HUD rect index when a locked left-button press lands on a
    /// HUD button (the press and its release are swallowed by the HAL).
    var onHUDButtonActivated: ((Int) -> Void)?
    /// Called before forwarding finger touches, to follow game resolution changes.
    var onBeforeTouch: (() -> Void)?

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

        for mouse in GCMouse.mice() { attachMouse(mouse) }
        mouseObservers.append(NotificationCenter.default.addObserver(
            forName: .GCMouseDidConnect, object: nil, queue: .main
        ) { [weak self] note in
            if let mouse = note.object as? GCMouse { self?.attachMouse(mouse) }
        })
        mouseObservers.append(NotificationCenter.default.addObserver(
            forName: .GCMouseDidDisconnect, object: nil, queue: .main
        ) { [weak self] note in
            let mouse = note.object as? GCMouse
            RA2HostLog.log("[ptr] GCMouse disconnected: \(mouse?.vendorName ?? "?") mice=\(GCMouse.mice().count)")
            // A button held on the removed mouse will never report its release.
            self?.releaseGCButtons(reason: "disconnect")
        })
    }

    /// Runs GCMouse callbacks on the main thread, where UIKit delivers the other
    /// pointer events and where pointerLocked is written.
    private func onMain(_ body: @escaping (RA2TouchInputView) -> Void) {
        if Thread.isMainThread {
            body(self)
        } else {
            DispatchQueue.main.async { [weak self] in
                if let self { body(self) }
            }
        }
    }

    private func cursorText() -> String {
        var cx: Int32 = 0
        var cy: Int32 = 0
        ra2_input_get_cursor_pos(&cx, &cy)
        return "cur=(\(cx),\(cy)) locked=\(pointerLocked)"
    }

    // MARK: - Pointer lock + GCMouse

    func pointerLockChanged(locked: Bool) {
        guard locked != pointerLocked else {
            // Keep the HAL in sync in case it was re-initialised.
            ra2_input_set_pointer_locked(locked)
            diag("lock.same", "locked=\(locked) \(cursorText())")
            return
        }
        if locked {
            // UIKit buttons held before the lock would never see their release.
            releasePointerButtons(stillDown: 0, at: hoverPoint, source: "lock")
        } else {
            // GCMouse releases are ignored once unlocked.
            releaseGCButtons(reason: "unlock")
        }
        pointerLocked = locked
        ra2_input_set_pointer_locked(locked)
        RA2HostLog.log("[ptr] input source -> \(locked ? "gcmouse" : "uikit") locked=\(locked) \(cursorText()) bounds=\(Int(bounds.width))x\(Int(bounds.height))")
    }

    private func attachMouse(_ mouse: GCMouse) {
        RA2HostLog.log("[ptr] GCMouse connected: \(mouse.vendorName ?? "?")")
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = { [weak self] _, dx, dy in
            self?.onMain { view in
                guard view.pointerLocked else { return }
                // GCMouse deltaY is positive upwards; view coordinates grow downwards.
                ra2_input_mouse_move_relative(Float(dx), Float(-dy))
                view.diag("gcmouse.move", "src=gcmouse d=(\(dx),\(dy)) \(view.cursorText())")
            }
        }
        input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in
            self?.onMain { $0.lockedButton(0, pressed) }
        }
        input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
            self?.onMain { $0.lockedButton(1, pressed) }
        }
        input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
            self?.onMain { $0.lockedButton(2, pressed) }
        }
        input.scroll.yAxis.valueChangedHandler = { [weak self] _, value in
            self?.onMain { view in
                guard view.pointerLocked, abs(value) >= 1 else { return }
                let delta: Int32 = value > 0 ? 120 : -120
                view.diag("gcmouse.scroll", "src=gcmouse delta=\(delta) \(view.cursorText())")
                // While locked the HAL places the wheel event at its own cursor.
                ra2_input_mouse_wheel(delta, 0, 0)
            }
        }
    }

    private func lockedButton(_ button: UInt8, _ pressed: Bool) {
        guard pointerLocked else { return }
        let bit = 1 << Int(button)
        if pressed { gcButtonsDown |= bit } else { gcButtonsDown &= ~bit }
        diag("gcmouse.button\(button)", "src=gcmouse pressed=\(pressed) \(cursorText())")
        if button == 0 {
            // Locked: the host cursor is the only pointer. A left press on a HUD
            // button triggers it instead of reaching the game.
            let hit = ra2_input_hud_mouse_button(button, pressed)
            if pressed && hit >= 0 {
                diag("gcmouse.hud", "hit=\(hit) \(cursorText())")
                onHUDButtonActivated?(Int(hit))
            }
            return
        }
        ra2_input_mouse_button_at_cursor(button, pressed)
    }

    private func releaseGCButtons(reason: String) {
        guard gcButtonsDown != 0 else { return }
        for button in 0..<3 where gcButtonsDown & (1 << button) != 0 {
            if button == 0 {
                // Goes through the HUD router so a swallowed press gets its paired release swallowed too.
                _ = ra2_input_hud_mouse_button(0, false)
            } else {
                ra2_input_mouse_button_at_cursor(UInt8(button), false)
            }
        }
        RA2HostLog.log("[ptr] gcmouse release held=\(gcButtonsDown) reason=\(reason) \(cursorText())")
        gcButtonsDown = 0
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
             "n=\(touches.count) pt=(\(Int(pt.x)),\(Int(pt.y))) buttonMask=\(mask) locked=\(pointerLocked)")
    }

    // MARK: - Direct Multi-Touch -> ra2_input_touch_event

    private func dispatchTouches(_ touches: Set<UITouch>, phase: ra2_touch_phase_t) {
        onBeforeTouch?()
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

    /// Splits a mixed batch by touch type: indirectPointer is a trackpad/mouse
    /// click, everything else (direct, pencil, indirect) is treated as a finger.
    private static func split(_ touches: Set<UITouch>) -> (pointer: Set<UITouch>, finger: Set<UITouch>) {
        var pointer: Set<UITouch> = []
        var finger: Set<UITouch> = []
        for t in touches {
            if t.type == .indirectPointer { pointer.insert(t) } else { finger.insert(t) }
        }
        return (pointer, finger)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        becomeFirstResponder()
        diagTouches("began", touches, event)
        let (pointer, finger) = Self.split(touches)
        // Indirect pointer (external mouse/trackpad click): route as mouse button
        if let first = pointer.first {
            if pointerLocked {
                diag("indirectPointer.began.ignored", "src=indirectPointer locked=true \(cursorText())")
            } else {
                let pt = first.location(in: self)
                hoverPoint = pt
                var mask = Self.pointerMask(event)
                if mask == 0 { mask = 1 } // no mask reported: treat as left button
                let pressed = mask & ~pointerButtonsDown
                pointerButtonsDown |= mask
                if pressed & 1 != 0 { ra2_input_mouse_button(0, true, Float(pt.x), Float(pt.y)) }
                if pressed & 2 != 0 { ra2_input_mouse_button(1, true, Float(pt.x), Float(pt.y)) }
            }
        }
        if !finger.isEmpty {
            dispatchTouches(finger, phase: RA2_TOUCH_BEGAN)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        diagTouches("moved", touches, event)
        let (pointer, finger) = Self.split(touches)
        if let first = pointer.first {
            let pt = first.location(in: self)
            if pointerLocked {
                diag("indirectPointer.moved.ignored", "src=indirectPointer pt=(\(Int(pt.x)),\(Int(pt.y))) locked=true \(cursorText())")
            } else {
                diag("indirectPointer.moved", "src=indirectPointer pt=(\(Int(pt.x)),\(Int(pt.y))) locked=false")
                ra2_input_mouse_move(Float(pt.x), Float(pt.y))
            }
        }
        if !finger.isEmpty {
            dispatchTouches(finger, phase: RA2_TOUCH_MOVED)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        diagTouches("ended", touches, event)
        let (pointer, finger) = Self.split(touches)
        if let first = pointer.first {
            let pt = first.location(in: self)
            if pointerLocked {
                // Do not adopt the UIKit pointer position or release GCMouse buttons.
                diag("indirectPointer.ended.ignored", "src=indirectPointer pt=(\(Int(pt.x)),\(Int(pt.y))) locked=true \(cursorText())")
            } else {
                hoverPoint = pt
                releasePointerButtons(stillDown: Self.pointerMask(event), at: pt, source: "indirectPointer.ended")
            }
        }
        if !finger.isEmpty {
            dispatchTouches(finger, phase: RA2_TOUCH_ENDED)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        diagTouches("cancelled", touches, event)
        let (pointer, finger) = Self.split(touches)
        if let first = pointer.first {
            if pointerLocked {
                let pt = first.location(in: self)
                diag("indirectPointer.cancelled.ignored", "src=indirectPointer pt=(\(Int(pt.x)),\(Int(pt.y))) locked=true \(cursorText())")
            } else {
                releasePointerButtons(stillDown: 0, at: first.location(in: self), source: "indirectPointer.cancelled")
            }
        }
        if !finger.isEmpty {
            dispatchTouches(finger, phase: RA2_TOUCH_CANCELLED)
        }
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
        if pointerLocked {
            releaseGCButtons(reason: "releaseAll")
        } else {
            releasePointerButtons(stillDown: 0, at: hoverPoint, source: "releaseAll")
        }
    }

    private func releasePointerButtons(stillDown: Int, at pt: CGPoint, source: String) {
        let released = pointerButtonsDown & ~stillDown
        pointerButtonsDown &= stillDown
        if released != 0 {
            diag("uikit.release", "src=\(source) released=\(released) pt=(\(Int(pt.x)),\(Int(pt.y))) locked=\(pointerLocked)")
        }
        if released & 1 != 0 { ra2_input_mouse_button(0, false, Float(pt.x), Float(pt.y)) }
        if released & 2 != 0 { ra2_input_mouse_button(1, false, Float(pt.x), Float(pt.y)) }
    }

    // MARK: - Pointer Hover & Wheel

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        let pt = recognizer.location(in: self)
        diag("hover.state\(recognizer.state.rawValue)", "src=hover pt=(\(Int(pt.x)),\(Int(pt.y))) locked=\(pointerLocked)")
        if pointerLocked { return }
        // Late hover ended/cancelled (e.g. after a finger press) is not mouse
        // activity and must not switch the last input device back to mouse.
        if recognizer.state == .ended || recognizer.state == .cancelled { return }
        hoverPoint = pt
        ra2_input_mouse_move(Float(pt.x), Float(pt.y))
    }

    @objc private func handleIndirectScroll(_ recognizer: UIPanGestureRecognizer) {
        let dy = recognizer.translation(in: self).y
        diag("scroll.state\(recognizer.state.rawValue)", "src=scroll dy=\(Int(dy)) locked=\(pointerLocked)")
        // While locked the wheel comes from GCMouse only.
        if pointerLocked { return }
        if abs(dy) >= 4.0 {
            let delta: Int32 = dy > 0 ? 120 : -120
            // Use the HAL cursor, not hoverPoint: after hover ended/cancelled or a
            // finger touch, hoverPoint can be stale, while the HAL cursor is where
            // the game sees the pointer (hover moves, touches and SetCursorPos).
            var sx: Float = 0
            var sy: Float = 0
            ra2_input_get_cursor_screen_pos(&sx, &sy)
            ra2_input_mouse_wheel(delta, sx, sy)
            recognizer.setTranslation(.zero, in: self)
        }
    }

    // MARK: - UIKey Hardware Keyboard

    @discardableResult
    func handleKeyPresses(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var handled = false
        for press in presses {
            if let key = press.key, let vk = Self.win32VK(for: key.keyCode) {
                let ch: UInt32 = down ? Self.win32Char(for: key, vk: vk) : 0
                ra2_input_key_event(vk, down, ch)
                handled = true
            }
        }
        return handled
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleKeyPresses(presses, down: true) {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleKeyPresses(presses, down: false) {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleKeyPresses(presses, down: false) {
            super.pressesCancelled(presses, with: event)
        }
    }

    private static func win32Char(for key: UIKey, vk: UInt8) -> UInt32 {
        if vk == UInt8(RA2_VK_RETURN) { return 0x0D }
        if vk == UInt8(RA2_VK_BACK)   { return 0x08 }
        if vk == UInt8(RA2_VK_TAB)    { return 0x09 }
        if vk == UInt8(RA2_VK_ESCAPE) { return 0x1B }
        if key.modifierFlags.contains(.control) || key.modifierFlags.contains(.command) {
            return 0
        }
        guard let scalar = key.characters.unicodeScalars.first else { return 0 }
        let v = scalar.value
        // Printable ASCII only; ignore Apple function-key PUA (0xF700...0xF8FF) and DEL (0x7F).
        return (v >= 0x20 && v <= 0x7E) ? v : 0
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
        let kp1Raw = UIKeyboardHIDUsage.keypad1.rawValue
        let kp9Raw = UIKeyboardHIDUsage.keypad9.rawValue
        if raw >= kp1Raw && raw <= kp9Raw {
            return UInt8(0x61 + (raw - kp1Raw))
        }
        switch usage {
        case .keyboard0:                 return 0x30
        case .keyboardReturnOrEnter,
             .keypadEnter:               return UInt8(RA2_VK_RETURN)
        case .keyboardEscape:            return UInt8(RA2_VK_ESCAPE)
        case .keyboardDeleteOrBackspace: return UInt8(RA2_VK_BACK)
        case .keyboardTab:               return UInt8(RA2_VK_TAB)
        case .keyboardSpacebar:          return UInt8(RA2_VK_SPACE)
        case .keyboardCapsLock:          return UInt8(RA2_VK_CAPITAL)
        case .keyboardPause:             return UInt8(RA2_VK_PAUSE)
        case .keyboardInsert:            return UInt8(RA2_VK_INSERT)
        case .keyboardHome:              return UInt8(RA2_VK_HOME)
        case .keyboardPageUp:            return UInt8(RA2_VK_PRIOR)
        case .keyboardDeleteForward:     return UInt8(RA2_VK_DELETE)
        case .keyboardEnd:               return UInt8(RA2_VK_END)
        case .keyboardPageDown:          return UInt8(RA2_VK_NEXT)
        case .keyboardLeftArrow:         return UInt8(RA2_VK_LEFT)
        case .keyboardUpArrow:           return UInt8(RA2_VK_UP)
        case .keyboardRightArrow:        return UInt8(RA2_VK_RIGHT)
        case .keyboardDownArrow:         return UInt8(RA2_VK_DOWN)
        case .keypad0:                   return 0x60
        case .keypadAsterisk:            return 0x6A
        case .keypadPlus:                return 0x6B
        case .keypadHyphen:              return 0x6D
        case .keypadPeriod:              return 0x6E
        case .keypadSlash:               return 0x6F
        case .keyboardHyphen:            return 0xBD
        case .keyboardEqualSign:         return 0xBB
        case .keyboardOpenBracket:       return 0xDB
        case .keyboardCloseBracket:      return 0xDD
        case .keyboardBackslash:         return 0xDC
        case .keyboardSemicolon:         return 0xBA
        case .keyboardQuote:             return 0xDE
        case .keyboardGraveAccentAndTilde: return 0xC0
        case .keyboardComma:             return 0xBC
        case .keyboardPeriod:            return 0xBE
        case .keyboardSlash:             return 0xBF
        case .keyboardLeftShift, .keyboardRightShift:     return UInt8(RA2_VK_SHIFT)
        case .keyboardLeftControl, .keyboardRightControl: return UInt8(RA2_VK_CONTROL)
        case .keyboardLeftAlt, .keyboardRightAlt:         return UInt8(RA2_VK_MENU)
        default:
            return nil
        }
    }
}
