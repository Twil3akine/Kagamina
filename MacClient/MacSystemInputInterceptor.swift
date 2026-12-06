import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import KagaminaCore

/// Intercepts system-level shortcuts (Ctrl+Arrow Space switching, Mission Control, Cmd+Tab, Cmd+Space)
/// and multi-finger trackpad gestures when KagaminaClient is active (especially in Full Screen),
/// preventing the local client Mac from switching Spaces and forwarding the actions to the remote host.
@MainActor
@Observable
final class MacSystemInputInterceptor {
    var captureSystemShortcutsInFullScreen: Bool = true {
        didSet { UserDefaults.standard.set(captureSystemShortcutsInFullScreen, forKey: "Kagamina.CaptureSystemShortcuts") }
    }
    var captureSystemShortcutsAlwaysWhenFocused: Bool = false {
        didSet { UserDefaults.standard.set(captureSystemShortcutsAlwaysWhenFocused, forKey: "Kagamina.CaptureSystemShortcutsAlways") }
    }
    var hasAccessibilityPermission: Bool = AXIsProcessTrusted()
    var isTapActive: Bool = false

    private weak var client: RemoteClientEngine?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "Kagamina.CaptureSystemShortcuts") != nil {
            self.captureSystemShortcutsInFullScreen = defaults.bool(forKey: "Kagamina.CaptureSystemShortcuts")
        }
        if defaults.object(forKey: "Kagamina.CaptureSystemShortcutsAlways") != nil {
            self.captureSystemShortcutsAlwaysWhenFocused = defaults.bool(forKey: "Kagamina.CaptureSystemShortcutsAlways")
        }
    }

    func start(client: RemoteClientEngine) {
        self.client = client
        refreshPermission()
        installTapIfPossible()

        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshPermission()
                if self.hasAccessibilityPermission && self.eventTap == nil {
                    self.installTapIfPossible()
                }
            }
        }
    }

    func stop() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        isTapActive = false
    }

    func refreshPermission() {
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    func requestAccessibilityPermission() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        refreshPermission()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    var shouldInterceptNow: Bool {
        guard NSApp.isActive, let win = NSApp.keyWindow else { return false }
        if captureSystemShortcutsAlwaysWhenFocused {
            return true
        }
        if captureSystemShortcutsInFullScreen && win.styleMask.contains(.fullScreen) {
            return true
        }
        return false
    }

    private func installTapIfPossible() {
        guard eventTap == nil else { return }
        refreshPermission()
        guard hasAccessibilityPermission else {
            isTapActive = false
            return
        }

        // Listen for keyDown, keyUp, and gesture events (kCGEventGesture = 29)
        let keyDownMask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let keyUpMask = CGEventMask(1) << CGEventType.keyUp.rawValue
        let gestureMask = CGEventMask(1) << 29
        let eventMask = keyDownMask | keyUpMask | gestureMask

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let interceptor = Unmanaged<MacSystemInputInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                return interceptor.handleCGEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            isTapActive = false
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        self.isTapActive = true
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard shouldInterceptNow, let client else {
            return Unmanaged.passUnretained(event)
        }

        // Block Dock/WindowServer system trackpad gestures (3/4-finger Space swipe & Mission Control) on local Mac;
        // InteractiveMacMTKView handles the NSTouch gesture and forwards it to the remote host.
        if type.rawValue == 29 {
            return nil
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }

        let isDown = (type == .keyDown)
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        let hasCtrl = flags.contains(.maskControl)
        let hasCmd = flags.contains(.maskCommand)
        let hasOpt = flags.contains(.maskAlternate)
        let hasShift = flags.contains(.maskShift)

        // Ctrl + Arrow keys -> Remote Space / Mission Control / App Expose
        if hasCtrl && !hasCmd && !hasOpt {
            switch keyCode {
            case 123: // Left Arrow
                if isDown { client.sendInput(.systemAction(.spaceLeft)) }
                return nil
            case 124: // Right Arrow
                if isDown { client.sendInput(.systemAction(.spaceRight)) }
                return nil
            case 126: // Up Arrow
                if isDown { client.sendInput(.systemAction(.missionControl)) }
                return nil
            case 125: // Down Arrow
                if isDown { client.sendInput(.systemAction(.appExpose)) }
                return nil
            default:
                break
            }
        }

        // Cmd + Tab -> Remote App Switcher
        if hasCmd && !hasCtrl && !hasOpt && keyCode == 48 {
            if isDown {
                var mask: KeyModifierMask = [.command]
                if hasShift { mask.insert(.shift) }
                client.sendInput(.keyPress(keyCode: 48, modifiers: mask, isDown: true))
                client.sendInput(.keyPress(keyCode: 48, modifiers: mask, isDown: false))
            }
            return nil
        }

        // Cmd + Space -> Remote Spotlight
        if hasCmd && !hasCtrl && !hasOpt && !hasShift && keyCode == 49 {
            if isDown {
                client.sendInput(.systemAction(.spotlight))
            }
            return nil
        }

        return Unmanaged.passUnretained(event)
    }
}
