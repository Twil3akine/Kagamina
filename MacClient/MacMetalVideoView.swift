import SwiftUI
import AppKit
import Metal
import MetalKit
import CoreVideo
import KagaminaCore

struct MacViewportUniforms {
    var scale: SIMD2<Float>
    var offset: SIMD2<Float>
}

struct MacFragmentUniforms {
    var sharpness: Float
    var isFullRange: Float
}

final class MacMetalVideoRenderer: NSObject, MTKViewDelegate, VideoFrameSink, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private weak var mtkView: MTKView?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var videoAspect: Float = 16.0 / 9.0
    private var _zoomScale: Float = 1.0
    private var _panOffset: SIMD2<Float> = .zero
    private var _sharpness: Float = 0.45
    private var needsRender: Bool = false
    private var redrawScheduled: Bool = false
    private var renderedFrameCount: UInt64 = 0

    var zoomScale: Float {
        get { frameLock.lock(); defer { frameLock.unlock() }; return _zoomScale }
        set {
            let clamped = max(1.0, min(4.5, newValue))
            frameLock.lock()
            _zoomScale = clamped
            needsRender = true
            let shouldSchedule = !redrawScheduled
            if shouldSchedule { redrawScheduled = true }
            frameLock.unlock()
            if shouldSchedule { scheduleViewRedraw() }
        }
    }

    var panOffset: SIMD2<Float> {
        get { frameLock.lock(); defer { frameLock.unlock() }; return _panOffset }
        set {
            frameLock.lock()
            _panOffset = newValue
            needsRender = true
            let shouldSchedule = !redrawScheduled
            if shouldSchedule { redrawScheduled = true }
            frameLock.unlock()
            if shouldSchedule { scheduleViewRedraw() }
        }
    }

    var sharpness: Float {
        get { frameLock.lock(); defer { frameLock.unlock() }; return _sharpness }
        set {
            let clamped = max(0.0, min(1.0, newValue))
            frameLock.lock()
            if abs(_sharpness - clamped) < 0.001 {
                frameLock.unlock()
                return
            }
            _sharpness = clamped
            needsRender = true
            let shouldSchedule = !redrawScheduled
            if shouldSchedule { redrawScheduled = true }
            frameLock.unlock()
            if shouldSchedule { scheduleViewRedraw() }
        }
    }

    @MainActor
    init?(mtkView: MTKView) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let library = dev.makeDefaultLibrary(),
              let vertexFunc = library.makeFunction(name: "videoVertexShader"),
              let fragmentFunc = library.makeFunction(name: "videoFragmentNV12") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFunc
        desc.fragmentFunction = fragmentFunc
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let pipeline = try? dev.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = dev
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.mtkView = mtkView
        super.init()

        mtkView.device = dev
        mtkView.framebufferOnly = true
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        mtkView.enableSetNeedsDisplay = true
        mtkView.isPaused = true

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache
    }

    private func scheduleViewRedraw() {
        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.needsDisplay = true
        }
    }

    func updateFrame(_ pixelBuffer: CVPixelBuffer) {
        let w = Float(CVPixelBufferGetWidth(pixelBuffer))
        let h = Float(CVPixelBufferGetHeight(pixelBuffer))
        frameLock.lock()
        latestPixelBuffer = pixelBuffer
        if h > 0 {
            videoAspect = w / h
        }
        needsRender = true
        let shouldSchedule = !redrawScheduled
        if shouldSchedule { redrawScheduled = true }
        frameLock.unlock()

        if shouldSchedule {
            scheduleViewRedraw()
        }
    }

    func setViewport(zoom: Float, pan: SIMD2<Float>) {
        frameLock.lock()
        _zoomScale = max(1.0, min(4.5, zoom))
        _panOffset = pan
        needsRender = true
        let shouldSchedule = !redrawScheduled
        if shouldSchedule { redrawScheduled = true }
        frameLock.unlock()

        if shouldSchedule {
            scheduleViewRedraw()
        }
    }

    func resetViewport() {
        setViewport(zoom: 1.0, pan: .zero)
    }

    /// Maps an AppKit (bottom-left origin) view point to normalized [0, 1] macOS display coordinates,
    /// accurately accounting for letterboxing (aspect ratio), GPU zoom, and viewport pan.
    @MainActor
    func normalizedVideoPoint(for location: CGPoint, in view: NSView) -> (Float, Float) {
        let viewW = max(Float(view.bounds.width), 1.0)
        let viewH = max(Float(view.bounds.height), 1.0)
        let viewAspect = viewW / viewH

        frameLock.lock()
        let vAspect = videoAspect
        let zScale = _zoomScale
        let pOffset = _panOffset
        frameLock.unlock()

        var baseScale = SIMD2<Float>(1.0, 1.0)
        if vAspect > viewAspect {
            baseScale.y = viewAspect / vAspect
        } else {
            baseScale.x = vAspect / viewAspect
        }

        let effectiveScale = baseScale * zScale
        let ndcX = (Float(location.x) / viewW) * 2.0 - 1.0
        let ndcY = (Float(location.y) / viewH) * 2.0 - 1.0

        let videoNdcX = (ndcX - pOffset.x) / max(effectiveScale.x, 1e-4)
        let videoNdcY = (ndcY - pOffset.y) / max(effectiveScale.y, 1e-4)

        let nx = max(0.0, min(1.0, (videoNdcX + 1.0) * 0.5))
        let ny = max(0.0, min(1.0, (1.0 - videoNdcY) * 0.5))
        return (nx, ny)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        frameLock.lock()
        needsRender = true
        let shouldSchedule = !redrawScheduled
        if shouldSchedule { redrawScheduled = true }
        frameLock.unlock()

        if shouldSchedule {
            scheduleViewRedraw()
        }
    }

    func draw(in view: MTKView) {
        frameLock.lock()
        redrawScheduled = false
        guard needsRender, let pixelBuffer = latestPixelBuffer else {
            frameLock.unlock()
            return
        }
        needsRender = false
        let vAspect = videoAspect
        let zScale = _zoomScale
        let pOffset = _panOffset
        let sharp = _sharpness
        renderedFrameCount &+= 1
        let shouldFlush = (renderedFrameCount % 60 == 0)
        frameLock.unlock()

        guard let cache = textureCache,
              let drawable = view.currentDrawable,
              let renderPassDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) else {
            return
        }

        if shouldFlush {
            CVMetalTextureCacheFlush(cache, 0)
        }

        let widthY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let heightY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let widthUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let heightUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        var cvTexY: CVMetalTexture?
        var cvTexUV: CVMetalTexture?

        let stY = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, widthY, heightY, 0, &cvTexY
        )
        let stUV = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, widthUV, heightUV, 1, &cvTexUV
        )

        guard stY == kCVReturnSuccess, stUV == kCVReturnSuccess,
              let texY = cvTexY.flatMap({ CVMetalTextureGetTexture($0) }),
              let texUV = cvTexUV.flatMap({ CVMetalTextureGetTexture($0) }) else {
            encoder.endEncoding()
            return
        }

        let viewW = max(Float(view.drawableSize.width), 1.0)
        let viewH = max(Float(view.drawableSize.height), 1.0)
        let viewAspect = viewW / viewH

        var baseScale = SIMD2<Float>(1.0, 1.0)
        if vAspect > viewAspect {
            baseScale.y = viewAspect / vAspect
        } else {
            baseScale.x = vAspect / viewAspect
        }

        var uniforms = MacViewportUniforms(
            scale: baseScale * zScale,
            offset: pOffset
        )

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isFullRange: Float = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1.0 : 0.0
        var fragUniforms = MacFragmentUniforms(sharpness: sharp, isFullRange: isFullRange)

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<MacViewportUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&fragUniforms, length: MemoryLayout<MacFragmentUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texY, index: 0)
        encoder.setFragmentTexture(texUV, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

final class InteractiveMacMTKView: MTKView {
    weak var client: RemoteClientEngine?
    weak var videoRenderer: MacMetalVideoRenderer?
    var onInteraction: (() -> Void)?

    private var trackingArea: NSTrackingArea?
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private var markedTextStorage = NSMutableAttributedString()
    private var selectedTextRange = NSRange(location: 0, length: 0)
    private var markedTextRangeStorage = NSRange(location: NSNotFound, length: 0)
    private var handledByTextInput = false

    // Multi-finger trackpad gesture tracking for remote Space switching / Mission Control
    private var touchStartPositions: [ObjectIdentifier: NSPoint] = [:]
    private var multiFingerGestureFired = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        allowedTouchTypes = [.indirect]
        wantsRestingTouches = false
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    private func sendAbsoluteMove(for event: NSEvent) {
        guard let client, let videoRenderer else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let (nx, ny) = videoRenderer.normalizedVideoPoint(for: pt, in: self)
        client.sendBinaryInput(.mouseMoveAbsolute(nx: nx, ny: ny))
    }

    override func mouseMoved(with event: NSEvent) {
        sendAbsoluteMove(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        onInteraction?()
        window?.makeFirstResponder(self)
        sendAbsoluteMove(for: event)
        client?.sendBinaryInput(.mouseButton(.left, isDown: true))
    }

    override func mouseDragged(with event: NSEvent) {
        sendAbsoluteMove(for: event)
    }

    override func mouseUp(with event: NSEvent) {
        sendAbsoluteMove(for: event)
        client?.sendBinaryInput(.mouseButton(.left, isDown: false))
    }

    override func rightMouseDown(with event: NSEvent) {
        onInteraction?()
        window?.makeFirstResponder(self)
        sendAbsoluteMove(for: event)
        client?.sendBinaryInput(.mouseButton(.right, isDown: true))
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendAbsoluteMove(for: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendAbsoluteMove(for: event)
        client?.sendBinaryInput(.mouseButton(.right, isDown: false))
    }

    override func otherMouseDown(with event: NSEvent) {
        onInteraction?()
        window?.makeFirstResponder(self)
        sendAbsoluteMove(for: event)
        client?.sendBinaryInput(.mouseButton(.middle, isDown: true))
    }

    override func otherMouseDragged(with event: NSEvent) {
        sendAbsoluteMove(for: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        sendAbsoluteMove(for: event)
        client?.sendBinaryInput(.mouseButton(.middle, isDown: false))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let client else { return }
        let scale: Double = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
        let dx = Float(event.scrollingDeltaX * scale)
        let dy = Float(event.scrollingDeltaY * scale)

        let phase: BinaryInputPacket.ScrollPhase
        switch event.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended, .cancelled: phase = .ended
        default: phase = .none
        }

        let momentum: BinaryInputPacket.MomentumPhase
        switch event.momentumPhase {
        case .began: momentum = .began
        case .changed: momentum = .continued
        case .ended, .cancelled: momentum = .ended
        default: momentum = .none
        }

        client.sendBinaryInput(.scroll(dx: dx, dy: dy, phase: phase, momentum: momentum))
    }

    override func magnify(with event: NSEvent) {
        guard let videoRenderer else { return }
        let nextZoom = max(1.0, min(4.5, videoRenderer.zoomScale * Float(1.0 + event.magnification)))
        let maxOffset = nextZoom - 1.0
        let curPan = videoRenderer.panOffset
        let clampedPan = SIMD2<Float>(
            max(-maxOffset, min(maxOffset, curPan.x)),
            max(-maxOffset, min(maxOffset, curPan.y))
        )
        videoRenderer.setViewport(zoom: nextZoom, pan: clampedPan)
    }

    // MARK: - Multi-finger Trackpad Swipe (3+ fingers -> Remote Space / Mission Control)

    override func touchesBegan(with event: NSEvent) {
        let touches = event.touches(matching: .touching, in: self)
        if touches.count >= 3 {
            touchStartPositions.removeAll()
            for t in touches {
                touchStartPositions[ObjectIdentifier(t.identity as AnyObject)] = t.normalizedPosition
            }
            multiFingerGestureFired = false
        }
    }

    override func touchesMoved(with event: NSEvent) {
        guard !multiFingerGestureFired, !touchStartPositions.isEmpty else { return }
        let touches = event.touches(matching: .touching, in: self)
        guard touches.count >= 3 else { return }

        var sumDx: CGFloat = 0
        var sumDy: CGFloat = 0
        var matched = 0
        for t in touches {
            if let start = touchStartPositions[ObjectIdentifier(t.identity as AnyObject)] {
                sumDx += t.normalizedPosition.x - start.x
                sumDy += t.normalizedPosition.y - start.y
                matched += 1
            }
        }
        guard matched >= 3 else { return }
        let avgDx = sumDx / CGFloat(matched)
        let avgDy = sumDy / CGFloat(matched)

        let threshold: CGFloat = 0.14
        if abs(avgDx) > threshold && abs(avgDx) > abs(avgDy) * 1.4 {
            multiFingerGestureFired = true
            if avgDx < 0 {
                client?.sendInput(.systemAction(.spaceRight))
            } else {
                client?.sendInput(.systemAction(.spaceLeft))
            }
        } else if avgDy > threshold && abs(avgDy) > abs(avgDx) * 1.4 {
            multiFingerGestureFired = true
            client?.sendInput(.systemAction(.missionControl))
        }
    }

    override func touchesEnded(with event: NSEvent) {
        let remaining = event.touches(matching: .touching, in: self)
        if remaining.isEmpty {
            touchStartPositions.removeAll()
            multiFingerGestureFired = false
        }
    }

    override func touchesCancelled(with event: NSEvent) {
        touchStartPositions.removeAll()
        multiFingerGestureFired = false
    }

    // MARK: - Keyboard & IME (NSTextInputClient)

    private static let directForwardKeyCodes: Set<UInt16> = [
        36,  // Return
        48,  // Tab
        51,  // Delete (Backspace)
        53,  // Escape
        76,  // Keypad Enter
        96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122, // F1-F12
        115, // Home
        116, // PageUp
        117, // Forward Delete
        119, // End
        121, // PageDown
        123, 124, 125, 126 // Arrow keys
    ]

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasShortcutMod = flags.contains(.command) || flags.contains(.control)
        let isMarkedActive = markedTextRangeStorage.location != NSNotFound

        if hasShortcutMod || (!isMarkedActive && Self.directForwardKeyCodes.contains(event.keyCode)) {
            let mask = Self.modifierMask(from: event.modifierFlags)
            client?.sendInput(.keyPress(keyCode: event.keyCode, modifiers: mask, isDown: true))
            return
        }

        handledByTextInput = false
        interpretKeyEvents([event])

        if !handledByTextInput && markedTextRangeStorage.location == NSNotFound {
            let mask = Self.modifierMask(from: event.modifierFlags)
            client?.sendInput(.keyPress(keyCode: event.keyCode, modifiers: mask, isDown: true))
        }
    }

    override func keyUp(with event: NSEvent) {
        if markedTextRangeStorage.location != NSNotFound { return }
        let mask = Self.modifierMask(from: event.modifierFlags)
        client?.sendInput(.keyPress(keyCode: event.keyCode, modifiers: mask, isDown: false))
    }

    override func doCommand(by selector: Selector) {
        handledByTextInput = false
    }

    override func flagsChanged(with event: NSEvent) {
        let current = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let prev = lastModifierFlags
        lastModifierFlags = current

        let mapping: [(NSEvent.ModifierFlags, UInt16)] = [
            (.command, 55),
            (.shift, 56),
            (.option, 58),
            (.control, 59)
        ]

        let mask = Self.modifierMask(from: current)
        for (flag, keyCode) in mapping {
            let wasOn = prev.contains(flag)
            let isOn = current.contains(flag)
            if wasOn != isOn {
                client?.sendInput(.keyPress(keyCode: keyCode, modifiers: mask, isDown: isOn))
            }
        }
    }

    private static func modifierMask(from flags: NSEvent.ModifierFlags) -> KeyModifierMask {
        var mask: KeyModifierMask = []
        if flags.contains(.command) { mask.insert(.command) }
        if flags.contains(.shift) { mask.insert(.shift) }
        if flags.contains(.option) { mask.insert(.option) }
        if flags.contains(.control) { mask.insert(.control) }
        return mask
    }
}

extension InteractiveMacMTKView: @preconcurrency NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        handledByTextInput = true
        markedTextStorage = NSMutableAttributedString()
        markedTextRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedTextRange = NSRange(location: 0, length: 0)

        let text: String
        if let attr = string as? NSAttributedString {
            text = attr.string
        } else if let str = string as? String {
            text = str
        } else {
            return
        }

        if !text.isEmpty {
            client?.sendInput(.commitText(text: text, pressEnterAfter: false))
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handledByTextInput = true
        if let attr = string as? NSAttributedString {
            markedTextStorage = NSMutableAttributedString(attributedString: attr)
        } else if let str = string as? String {
            markedTextStorage = NSMutableAttributedString(string: str)
        }
        markedTextRangeStorage = markedTextStorage.length > 0
            ? NSRange(location: 0, length: markedTextStorage.length)
            : NSRange(location: NSNotFound, length: 0)
        selectedTextRange = selectedRange
    }

    func unmarkText() {
        markedTextStorage = NSMutableAttributedString()
        markedTextRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedTextRange = NSRange(location: 0, length: 0)
    }

    func selectedRange() -> NSRange {
        selectedTextRange
    }

    func markedRange() -> NSRange {
        markedTextRangeStorage
    }

    func hasMarkedText() -> Bool {
        markedTextRangeStorage.location != NSNotFound && markedTextStorage.length > 0
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window else { return .zero }
        let localRect = NSRect(x: 24, y: 24, width: 1, height: 18)
        let winRect = convert(localRect, to: nil)
        return win.convertToScreen(winRect)
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }
}

struct MacMetalVideoView: NSViewRepresentable {
    let client: RemoteClientEngine
    let sharpness: Double
    let resetZoomTrigger: Int
    var onInteraction: (() -> Void)? = nil

    final class Coordinator {
        var renderer: MacMetalVideoRenderer?
        var lastResetTrigger: Int = 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InteractiveMacMTKView {
        let mtkView = InteractiveMacMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        mtkView.client = client
        mtkView.onInteraction = onInteraction
        if let renderer = MacMetalVideoRenderer(mtkView: mtkView) {
            renderer.sharpness = Float(sharpness)
            mtkView.delegate = renderer
            mtkView.videoRenderer = renderer
            context.coordinator.renderer = renderer
            client.attachRenderer(renderer)
        }
        return mtkView
    }

    func updateNSView(_ nsView: InteractiveMacMTKView, context: Context) {
        nsView.onInteraction = onInteraction
        context.coordinator.renderer?.sharpness = Float(sharpness)
        if context.coordinator.lastResetTrigger != resetZoomTrigger {
            context.coordinator.lastResetTrigger = resetZoomTrigger
            context.coordinator.renderer?.resetViewport()
        }
    }
}
