import Foundation
import AppKit
import CoreGraphics
import KagaminaCore

final class InputInjector: @unchecked Sendable {
    private var targetDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var isLeftDragging = false
    private var isRightDragging = false
    private var residualDx: Double = 0
    private var residualDy: Double = 0
    private var residualScrollX: Double = 0
    private var residualScrollY: Double = 0
    private var lastInjectedPoint: CGPoint?
    private var lastInjectedPointNs: UInt64 = 0
    private let lock = NSLock()
    private let eventSource = CGEventSource(stateID: .hidSystemState)

    func setTargetDisplay(_ displayID: CGDirectDisplayID) {
        lock.lock()
        targetDisplayID = displayID
        lock.unlock()
    }

    private func displayBounds() -> CGRect {
        lock.lock()
        let id = targetDisplayID
        lock.unlock()
        let bounds = CGDisplayBounds(id)
        if bounds.width > 0 && bounds.height > 0 {
            return bounds
        }
        return CGDisplayBounds(CGMainDisplayID())
    }

    private func currentCursorLocation() -> CGPoint {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let recentPoint = (now &- lastInjectedPointNs < 120_000_000) ? lastInjectedPoint : nil
        lock.unlock()
        if let recentPoint {
            return recentPoint
        }
        return CGEvent(source: nil)?.location ?? .zero
    }

    func handleBinary(_ packet: BinaryInputPacket) {
        switch packet.opcode {
        case .mouseMoveRelative:
            moveRelative(dx: Double(packet.val1), dy: Double(packet.val2))
        case .mouseMoveAbsolute:
            moveAbsolute(nx: Double(packet.val1), ny: Double(packet.val2))
        case .mouseButton:
            let btn = MouseButtonType.fromBinaryCode(packet.arg1)
            postMouseButton(btn, isDown: packet.arg2 != 0, clickCount: 1)
        case .mouseClick:
            let btn = MouseButtonType.fromBinaryCode(packet.arg1)
            let count = max(1, min(Int(packet.arg2), 3))
            postMouseButton(btn, isDown: true, clickCount: count)
            postMouseButton(btn, isDown: false, clickCount: count)
        case .scroll:
            let phase = BinaryInputPacket.ScrollPhase(rawValue: packet.arg1) ?? .changed
            let momentum = BinaryInputPacket.MomentumPhase(rawValue: packet.arg2) ?? .none
            postSmoothScroll(dx: Double(packet.val1), dy: Double(packet.val2), phase: phase, momentum: momentum)
        }
    }

    func handle(_ event: RemoteInputEvent) {
        switch event {
        case .mouseMoveRelative(let dx, let dy):
            moveRelative(dx: dx, dy: dy)

        case .mouseMoveAbsolute(let nx, let ny):
            moveAbsolute(nx: nx, ny: ny)

        case .mouseButton(let button, let isDown):
            postMouseButton(button, isDown: isDown, clickCount: 1)

        case .mouseClick(let button, let clickCount):
            let count = max(1, min(clickCount, 3))
            for i in 1...count {
                postMouseButton(button, isDown: true, clickCount: i)
                postMouseButton(button, isDown: false, clickCount: i)
            }

        case .scroll(let dx, let dy):
            postSmoothScroll(dx: dx, dy: dy, phase: .changed, momentum: .none)

        case .keyPress(let keyCode, let modifiers, let isDown):
            postKey(keyCode: keyCode, flags: cgFlags(from: modifiers), isDown: isDown)

        case .commitText(let text, let pressEnterAfter):
            commitUnicodeText(text, pressEnterAfter: pressEnterAfter)

        case .systemAction(let action):
            performSystemAction(action)
        }
    }

    private func moveRelative(dx: Double, dy: Double) {
        lock.lock()
        let totalDx = dx + residualDx
        let totalDy = dy + residualDy
        let stepX = totalDx.rounded(.towardZero)
        let stepY = totalDy.rounded(.towardZero)
        residualDx = totalDx - stepX
        residualDy = totalDy - stepY
        lock.unlock()

        if stepX == 0 && stepY == 0 { return }

        let bounds = displayBounds()
        let cur = currentCursorLocation()
        let nextX = max(bounds.minX, min(bounds.maxX - 1, cur.x + stepX))
        let nextY = max(bounds.minY, min(bounds.maxY - 1, cur.y + stepY))
        postMouseMove(to: CGPoint(x: nextX, y: nextY), deltaX: Int64(stepX), deltaY: Int64(stepY))
    }

    private func moveAbsolute(nx: Double, ny: Double) {
        let bounds = displayBounds()
        let x = bounds.minX + max(0, min(1, nx)) * bounds.width
        let y = bounds.minY + max(0, min(1, ny)) * bounds.height
        let pt = CGPoint(x: x, y: y)
        postMouseMove(to: pt, deltaX: 0, deltaY: 0)
    }

    private func postSmoothScroll(
        dx: Double,
        dy: Double,
        phase: BinaryInputPacket.ScrollPhase,
        momentum: BinaryInputPacket.MomentumPhase
    ) {
        lock.lock()
        if phase == .began {
            residualScrollX = 0
            residualScrollY = 0
        }
        let totalX = dx + residualScrollX
        let totalY = dy + residualScrollY
        let stepX = Int32(totalX.rounded(.towardZero))
        let stepY = Int32(totalY.rounded(.towardZero))
        residualScrollX = totalX - Double(stepX)
        residualScrollY = totalY - Double(stepY)
        lock.unlock()

        let isPhaseBoundary = (phase == .began || phase == .ended || momentum == .began || momentum == .ended)
        if stepX == 0 && stepY == 0 && !isPhaseBoundary { return }

        if let ev = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: stepY,
            wheel2: stepX,
            wheel3: 0
        ) {
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(stepY))
            ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(stepX))

            let scrollPhaseVal: Int64
            switch phase {
            case .none: scrollPhaseVal = 0
            case .began: scrollPhaseVal = 1
            case .changed: scrollPhaseVal = 2
            case .ended: scrollPhaseVal = 4
            }
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhaseVal)

            let momentumVal: Int64
            switch momentum {
            case .none: momentumVal = 0
            case .began: momentumVal = 1
            case .continued: momentumVal = 2
            case .ended: momentumVal = 3
            }
            ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumVal)

            ev.post(tap: .cghidEventTap)
        }
    }

    private func postMouseMove(to point: CGPoint, deltaX: Int64, deltaY: Int64) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let leftDrag = isLeftDragging
        let rightDrag = isRightDragging
        lastInjectedPoint = point
        lastInjectedPointNs = now
        lock.unlock()

        let type: CGEventType
        let button: CGMouseButton
        if leftDrag {
            type = .leftMouseDragged
            button = .left
        } else if rightDrag {
            type = .rightMouseDragged
            button = .right
        } else {
            type = .mouseMoved
            button = .left
        }

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: button) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
            ev.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postMouseButton(_ button: MouseButtonType, isDown: Bool, clickCount: Int) {
        let point = currentCursorLocation()
        let eventType: CGEventType
        let cgButton: CGMouseButton

        lock.lock()
        switch button {
        case .left:
            isLeftDragging = isDown
            eventType = isDown ? .leftMouseDown : .leftMouseUp
            cgButton = .left
        case .right:
            isRightDragging = isDown
            eventType = isDown ? .rightMouseDown : .rightMouseUp
            cgButton = .right
        case .middle:
            eventType = isDown ? .otherMouseDown : .otherMouseUp
            cgButton = .center
        }
        lock.unlock()

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgButton) {
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postKey(keyCode: UInt16, flags: CGEventFlags = [], isDown: Bool) {
        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(keyCode), keyDown: isDown) {
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    private func tapKey(keyCode: UInt16, flags: CGEventFlags = []) {
        postKey(keyCode: keyCode, flags: flags, isDown: true)
        postKey(keyCode: keyCode, flags: flags, isDown: false)
    }

    /// Sends Control + Arrow with full HID modifier sequence and brief inter-event spacing
    /// so macOS WindowServer / Dock reliably triggers Space switching and Mission Control.
    private func tapControlArrow(keyCode: UInt16) {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            let arrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
            self.postKey(keyCode: 59, flags: .maskControl, isDown: true)
            usleep(15_000)
            self.postKey(keyCode: keyCode, flags: arrowFlags, isDown: true)
            usleep(25_000)
            self.postKey(keyCode: keyCode, flags: arrowFlags, isDown: false)
            usleep(15_000)
            self.postKey(keyCode: 59, flags: [], isDown: false)
        }
    }

    private func cgFlags(from mask: KeyModifierMask) -> CGEventFlags {
        var flags: CGEventFlags = []
        if mask.contains(.command) { flags.insert(.maskCommand) }
        if mask.contains(.shift) { flags.insert(.maskShift) }
        if mask.contains(.option) { flags.insert(.maskAlternate) }
        if mask.contains(.control) { flags.insert(.maskControl) }
        return flags
    }

    /// Injects arbitrary UTF-8 / Japanese / Emoji text cleanly without IME or keyboard layout corruption
    /// by temporarily swapping the pasteboard, triggering Cmd+V, and restoring the previous clipboard.
    private func commitUnicodeText(_ text: String, pressEnterAfter: Bool) {
        guard !text.isEmpty else {
            if pressEnterAfter {
                tapKey(keyCode: 36)
            }
            return
        }

        DispatchQueue.main.async { [weak self] in
            let pb = NSPasteboard.general
            let previousString = pb.string(forType: .string)

            pb.clearContents()
            pb.setString(text, forType: .string)

            // Wait 25ms so pasteboard change propagates reliably before Cmd+V
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                // Cmd + V (kVK_ANSI_V = 9)
                self?.tapKey(keyCode: 9, flags: .maskCommand)

                if pressEnterAfter {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                        self?.tapKey(keyCode: 36)
                    }
                }
            }

            if let previousString {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                    if pb.string(forType: .string) == text {
                        pb.clearContents()
                        pb.setString(previousString, forType: .string)
                    }
                }
            }
        }
    }

    private func performSystemAction(_ action: SystemActionType) {
        switch action {
        case .spaceLeft:
            tapControlArrow(keyCode: 123)
        case .spaceRight:
            tapControlArrow(keyCode: 124)
        case .missionControl:
            tapControlArrow(keyCode: 126)
        case .appExpose:
            tapControlArrow(keyCode: 125)
        case .spotlight:
            tapKey(keyCode: 49, flags: .maskCommand)
        case .appSwitcher:
            tapKey(keyCode: 48, flags: .maskCommand)
        case .showDesktop:
            tapKey(keyCode: 103) // F11
        case .copy:
            tapKey(keyCode: 8, flags: .maskCommand)
        case .paste:
            tapKey(keyCode: 9, flags: .maskCommand)
        case .undo:
            tapKey(keyCode: 6, flags: .maskCommand)
        case .redo:
            tapKey(keyCode: 6, flags: [.maskCommand, .maskShift])
        case .selectAll:
            tapKey(keyCode: 0, flags: .maskCommand)
        case .escape:
            tapKey(keyCode: 53)
        case .tab:
            tapKey(keyCode: 48)
        case .enter:
            tapKey(keyCode: 36)
        case .backspace:
            tapKey(keyCode: 51)
        case .ctrlC:
            tapKey(keyCode: 8, flags: .maskControl)
        case .arrowUp:
            tapKey(keyCode: 126)
        case .arrowDown:
            tapKey(keyCode: 125)
        case .arrowLeft:
            tapKey(keyCode: 123)
        case .arrowRight:
            tapKey(keyCode: 124)
        case .volumeUp:
            postMediaKey(0)
        case .volumeDown:
            postMediaKey(1)
        case .playPause:
            postMediaKey(16)
        }
    }

    private func postMediaKey(_ keyType: Int32) {
        func post(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((keyType << 16) | (down ? 0xa00 : 0xb00))
            let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
        post(down: true)
        post(down: false)
    }
}
