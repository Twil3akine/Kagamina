import SwiftUI
import UIKit
import Metal
import MetalKit
import CoreVideo
import QuartzCore
import KagaminaCore

struct ViewportUniforms {
    var scale: SIMD2<Float>
    var offset: SIMD2<Float>
}

struct FragmentUniforms {
    var sharpness: Float
    var isFullRange: Float
}

final class MetalVideoRenderer: NSObject, MTKViewDelegate, VideoFrameSink, @unchecked Sendable {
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

    var zoomScale: Float {
        get { frameLock.lock(); defer { frameLock.unlock() }; return _zoomScale }
        set {
            frameLock.lock()
            _zoomScale = newValue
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
        desc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat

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
        // Event-driven rendering: wake GPU/CPU only when a new frame arrives or viewport changes
        mtkView.enableSetNeedsDisplay = true
        mtkView.isPaused = true

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache
    }

    private func scheduleViewRedraw() {
        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.setNeedsDisplay()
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
        _zoomScale = zoom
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
        frameLock.lock()
        _zoomScale = 1.0
        _panOffset = .zero
        needsRender = true
        let shouldSchedule = !redrawScheduled
        if shouldSchedule { redrawScheduled = true }
        frameLock.unlock()

        if shouldSchedule {
            scheduleViewRedraw()
        }
    }

    /// Maps a UIKit touch point to normalized [0, 1] macOS display coordinates,
    /// accurately accounting for letterboxing (aspect ratio), GPU pinch-to-zoom, and viewport pan.
    @MainActor
    func normalizedVideoPoint(for location: CGPoint, in view: UIView) -> (Float, Float) {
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
        let ndcY = 1.0 - (Float(location.y) / viewH) * 2.0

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

        var uniforms = ViewportUniforms(
            scale: baseScale * zScale,
            offset: pOffset
        )

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isFullRange: Float = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1.0 : 0.0
        var fragUniforms = FragmentUniforms(sharpness: sharp, isFullRange: isFullRange)

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&fragUniforms, length: MemoryLayout<FragmentUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texY, index: 0)
        encoder.setFragmentTexture(texUV, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

enum TouchInteractionMode: String, CaseIterable, Identifiable {
    case trackpad = "トラックパッド"
    case directTouch = "ダイレクトタッチ"

    var id: String { rawValue }
}

/// MTKView subclass that accepts hardware keyboard focus (iPad Magic Keyboard / Bluetooth keyboards)
/// and forwards physical key presses directly to macOS as virtual keycodes + modifiers.
final class InteractiveMTKView: MTKView {
    var onPhysicalKey: ((UInt16, KeyModifierMask, Bool) -> Void)?

    override var canBecomeFirstResponder: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let code = Self.macKeyCode(for: key.keyCode) {
                onPhysicalKey?(code, Self.modifierMask(from: key.modifierFlags), true)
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
            if let key = press.key, let code = Self.macKeyCode(for: key.keyCode) {
                onPhysicalKey?(code, Self.modifierMask(from: key.modifierFlags), false)
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    private static func modifierMask(from flags: UIKeyModifierFlags) -> KeyModifierMask {
        var mask: KeyModifierMask = []
        if flags.contains(.command) { mask.insert(.command) }
        if flags.contains(.shift) { mask.insert(.shift) }
        if flags.contains(.alternate) { mask.insert(.option) }
        if flags.contains(.control) { mask.insert(.control) }
        return mask
    }

    private static func macKeyCode(for usage: UIKeyboardHIDUsage) -> UInt16? {
        switch usage {
        case .keyboardA: return 0
        case .keyboardS: return 1
        case .keyboardD: return 2
        case .keyboardF: return 3
        case .keyboardH: return 4
        case .keyboardG: return 5
        case .keyboardZ: return 6
        case .keyboardX: return 7
        case .keyboardC: return 8
        case .keyboardV: return 9
        case .keyboardB: return 11
        case .keyboardQ: return 12
        case .keyboardW: return 13
        case .keyboardE: return 14
        case .keyboardR: return 15
        case .keyboardY: return 16
        case .keyboardT: return 17
        case .keyboard1: return 18
        case .keyboard2: return 19
        case .keyboard3: return 20
        case .keyboard4: return 21
        case .keyboard6: return 22
        case .keyboard5: return 23
        case .keyboardEqualSign: return 24
        case .keyboard9: return 25
        case .keyboard7: return 26
        case .keyboardHyphen: return 27
        case .keyboard8: return 28
        case .keyboard0: return 29
        case .keyboardCloseBracket: return 30
        case .keyboardO: return 31
        case .keyboardU: return 32
        case .keyboardOpenBracket: return 33
        case .keyboardI: return 34
        case .keyboardP: return 35
        case .keyboardReturnOrEnter: return 36
        case .keyboardL: return 37
        case .keyboardJ: return 38
        case .keyboardQuote: return 39
        case .keyboardK: return 40
        case .keyboardSemicolon: return 41
        case .keyboardBackslash: return 42
        case .keyboardComma: return 43
        case .keyboardSlash: return 44
        case .keyboardN: return 45
        case .keyboardM: return 46
        case .keyboardPeriod: return 47
        case .keyboardTab: return 48
        case .keyboardSpacebar: return 49
        case .keyboardGraveAccentAndTilde: return 50
        case .keyboardDeleteOrBackspace: return 51
        case .keyboardEscape: return 53
        case .keyboardF1: return 122
        case .keyboardF2: return 120
        case .keyboardF3: return 99
        case .keyboardF4: return 118
        case .keyboardF5: return 96
        case .keyboardF6: return 97
        case .keyboardF7: return 98
        case .keyboardF8: return 100
        case .keyboardF9: return 101
        case .keyboardF10: return 109
        case .keyboardF11: return 103
        case .keyboardF12: return 111
        case .keyboardDeleteForward: return 117
        case .keyboardHome: return 115
        case .keyboardEnd: return 119
        case .keyboardPageUp: return 116
        case .keyboardPageDown: return 121
        case .keyboardLeftArrow: return 123
        case .keyboardRightArrow: return 124
        case .keyboardDownArrow: return 125
        case .keyboardUpArrow: return 126
        default: return nil
        }
    }
}

struct MetalVideoView: UIViewRepresentable {
    let client: RemoteClientEngine
    let touchMode: TouchInteractionMode
    let cursorSensitivity: Double
    let sharpness: Double
    let edgeSwipeSpaceSwitch: Bool
    let resetZoomTrigger: Int
    @Binding var isDragLocked: Bool
    var onInteraction: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            client: client,
            onDragLockChange: { locked in
                DispatchQueue.main.async {
                    if isDragLocked != locked {
                        isDragLocked = locked
                    }
                }
            },
            onInteraction: onInteraction
        )
    }

    func makeUIView(context: Context) -> InteractiveMTKView {
        let mtkView = InteractiveMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        mtkView.backgroundColor = .black
        mtkView.isMultipleTouchEnabled = true
        mtkView.onPhysicalKey = { [weak client] keyCode, modifiers, isDown in
            client?.sendInput(.keyPress(keyCode: keyCode, modifiers: modifiers, isDown: isDown))
        }

        if let renderer = MetalVideoRenderer(mtkView: mtkView) {
            renderer.sharpness = Float(sharpness)
            mtkView.delegate = renderer
            context.coordinator.renderer = renderer
            client.attachRenderer(renderer)
        }

        context.coordinator.touchMode = touchMode
        context.coordinator.cursorSensitivity = cursorSensitivity
        context.coordinator.edgeSwipeSpaceSwitch = edgeSwipeSpaceSwitch
        context.coordinator.installGestures(on: mtkView)
        DispatchQueue.main.async {
            mtkView.becomeFirstResponder()
        }
        return mtkView
    }

    func updateUIView(_ uiView: InteractiveMTKView, context: Context) {
        context.coordinator.touchMode = touchMode
        context.coordinator.cursorSensitivity = cursorSensitivity
        context.coordinator.edgeSwipeSpaceSwitch = edgeSwipeSpaceSwitch
        context.coordinator.onInteraction = onInteraction
        context.coordinator.renderer?.sharpness = Float(sharpness)
        context.coordinator.syncExternalDragLock(isDragLocked)
        if context.coordinator.lastResetTrigger != resetZoomTrigger {
            context.coordinator.lastResetTrigger = resetZoomTrigger
            context.coordinator.resetZoom()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let client: RemoteClientEngine
        let onDragLockChange: (Bool) -> Void
        var onInteraction: (() -> Void)?
        var renderer: MetalVideoRenderer?
        var touchMode: TouchInteractionMode = .trackpad
        var cursorSensitivity: Double = 1.65
        var edgeSwipeSpaceSwitch: Bool = true
        var lastResetTrigger: Int = 0

        private weak var hostView: MTKView?
        private var lastPanPoint: CGPoint = .zero
        private var lastLongPressPoint: CGPoint = .zero
        private var lastScrollPoint: CGPoint = .zero
        private var pinchStartZoom: Float = 1.0

        // Instant multi-tap & 1.5-tap (double-tap-and-drag) state
        private var lastTapTime: CFTimeInterval = 0
        private var lastTapPoint: CGPoint = .zero
        private var consecutiveTapCount: Int = 0

        // Drag & Drag-Lock state
        private var isDraggingButton = false
        private var isDragLocked = false
        private var isLongPressDrivingPan = false
        private var edgeSwipeFired = false

        // Smooth scroll inertia & auto edge-scroll during drag
        nonisolated(unsafe) private var displayLink: CADisplayLink?
        private var momentumVx: Double = 0
        private var momentumVy: Double = 0
        private var isMomentumActive = false
        private var scrollAxisLock: ScrollAxis = .none
        private var scrollAccumX: Double = 0
        private var scrollAccumY: Double = 0
        private var activeEdgeScrollVelocityY: Double = 0
        private var lastDisplayLinkTimestamp: CFTimeInterval = 0

        private enum ScrollAxis {
            case none, vertical, horizontal
        }

        private let hapticLight = UIImpactFeedbackGenerator(style: .light)
        private let hapticMedium = UIImpactFeedbackGenerator(style: .medium)

        init(client: RemoteClientEngine, onDragLockChange: @escaping (Bool) -> Void, onInteraction: (() -> Void)? = nil) {
            self.client = client
            self.onDragLockChange = onDragLockChange
            self.onInteraction = onInteraction
            super.init()
            hapticLight.prepare()
            hapticMedium.prepare()
        }

        deinit {
            displayLink?.invalidate()
        }

        func resetZoom() {
            renderer?.resetViewport()
        }

        func syncExternalDragLock(_ locked: Bool) {
            if locked != isDragLocked {
                setDragLock(locked, notifyBinding: false)
            }
        }

        private func setDragLock(_ locked: Bool, notifyBinding: Bool = true) {
            guard isDragLocked != locked else { return }
            isDragLocked = locked
            if locked {
                if !isDraggingButton {
                    isDraggingButton = true
                    client.sendBinaryInput(.mouseButton(.left, isDown: true))
                }
                hapticMedium.impactOccurred()
            } else {
                activeEdgeScrollVelocityY = 0
                if isDraggingButton {
                    isDraggingButton = false
                    client.sendBinaryInput(.mouseButton(.left, isDown: false))
                }
                hapticLight.impactOccurred(intensity: 0.65)
            }
            if notifyBinding {
                onDragLockChange(locked)
            }
        }

        private func ensureDisplayLink() {
            if displayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                lastDisplayLinkTimestamp = CACurrentMediaTime()
                displayLink = link
            }
        }

        private func stopDisplayLinkIfIdle() {
            if !isMomentumActive && abs(activeEdgeScrollVelocityY) < 0.01 {
                displayLink?.invalidate()
                displayLink = nil
            }
        }

        private func cancelScrollMomentum() {
            if isMomentumActive {
                isMomentumActive = false
                momentumVx = 0
                momentumVy = 0
                client.sendBinaryInput(.scroll(dx: 0, dy: 0, phase: .none, momentum: .ended))
                stopDisplayLinkIfIdle()
            }
        }

        @objc private func handleDisplayLink(_ link: CADisplayLink) {
            let now = link.timestamp
            let dt = min(max(now - lastDisplayLinkTimestamp, 1.0 / 240.0), 1.0 / 20.0)
            lastDisplayLinkTimestamp = now

            // 1. Auto edge-scroll while dragging near top/bottom screen edges
            if (isDraggingButton || isDragLocked) && abs(activeEdgeScrollVelocityY) > 0.1 {
                let stepY = Float(activeEdgeScrollVelocityY * dt)
                client.sendBinaryInput(.scroll(dx: 0, dy: stepY, phase: .changed, momentum: .none))
            }

            // 2. Smooth inertial scroll momentum after 2-finger release
            if isMomentumActive {
                let stepX = Float(momentumVx * dt)
                let stepY = Float(momentumVy * dt)
                client.sendBinaryInput(.scroll(dx: stepX, dy: stepY, phase: .none, momentum: .continued))

                // Frame-rate-independent exponential friction (feels like macOS trackpad)
                let decay = pow(0.035, dt)
                momentumVx *= decay
                momentumVy *= decay

                if hypot(momentumVx, momentumVy) < 18.0 {
                    isMomentumActive = false
                    momentumVx = 0
                    momentumVy = 0
                    client.sendBinaryInput(.scroll(dx: 0, dy: 0, phase: .none, momentum: .ended))
                }
            }

            stopDisplayLinkIfIdle()
        }

        func installGestures(on view: MTKView) {
            self.hostView = view

            // Zero-latency single tap (no require(toFail: doubleTap) delay!)
            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.numberOfTouchesRequired = 1

            let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
            twoFingerTap.numberOfTapsRequired = 1
            twoFingerTap.numberOfTouchesRequired = 2

            let twoFingerDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerDoubleTap(_:)))
            twoFingerDoubleTap.numberOfTapsRequired = 2
            twoFingerDoubleTap.numberOfTouchesRequired = 2
            twoFingerTap.require(toFail: twoFingerDoubleTap)

            let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
            oneFingerPan.minimumNumberOfTouches = 1
            oneFingerPan.maximumNumberOfTouches = 1
            oneFingerPan.delegate = self

            let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
            twoFingerPan.minimumNumberOfTouches = 2
            twoFingerPan.maximumNumberOfTouches = 2
            twoFingerPan.delegate = self

            let longPressDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPressDrag(_:)))
            longPressDrag.minimumPressDuration = 0.26
            longPressDrag.allowableMovement = 14
            longPressDrag.delegate = self

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self

            let swipeLeft3 = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
            swipeLeft3.numberOfTouchesRequired = 3
            swipeLeft3.direction = .left

            let swipeRight3 = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
            swipeRight3.numberOfTouchesRequired = 3
            swipeRight3.direction = .right

            let swipeUp3 = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
            swipeUp3.numberOfTouchesRequired = 3
            swipeUp3.direction = .up

            let leftEdgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
            leftEdgePan.edges = .left

            let rightEdgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
            rightEdgePan.edges = .right

            oneFingerPan.require(toFail: leftEdgePan)
            oneFingerPan.require(toFail: rightEdgePan)

            for g in [
                singleTap, twoFingerTap, twoFingerDoubleTap,
                oneFingerPan, twoFingerPan, longPressDrag, pinch,
                swipeLeft3, swipeRight3, swipeUp3, leftEdgePan, rightEdgePan
            ] {
                view.addGestureRecognizer(g)
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer || otherGestureRecognizer is UILongPressGestureRecognizer {
                return true
            }
            if (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
                || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer) {
                return true
            }
            return false
        }

        private func normalizedPoint(for location: CGPoint, in view: UIView) -> (Float, Float) {
            if let renderer {
                return renderer.normalizedVideoPoint(for: location, in: view)
            }
            let w = max(view.bounds.width, 1)
            let h = max(view.bounds.height, 1)
            return (Float(location.x / w), Float(location.y / h))
        }

        private func updateAutoEdgeScroll(for point: CGPoint, in view: UIView) {
            guard isDraggingButton || isDragLocked else {
                activeEdgeScrollVelocityY = 0
                return
            }
            let h = max(view.bounds.height, 1)
            let edgeZone = max(56.0, h * 0.12)
            if point.y < edgeZone {
                // Finger near top -> scroll up (positive dy on macOS pixel scroll)
                let ratio = Double((edgeZone - point.y) / edgeZone)
                activeEdgeScrollVelocityY = 260.0 + 780.0 * ratio * ratio
                ensureDisplayLink()
            } else if point.y > h - edgeZone {
                // Finger near bottom -> scroll down (negative dy)
                let ratio = Double((point.y - (h - edgeZone)) / edgeZone)
                activeEdgeScrollVelocityY = -(260.0 + 780.0 * ratio * ratio)
                ensureDisplayLink()
            } else {
                activeEdgeScrollVelocityY = 0
                stopDisplayLinkIfIdle()
            }
        }

        private func sendRelativeMove(rawDx: Double, rawDy: Double) {
            // Smooth macOS-like acceleration curve: pixel-accurate when slow, fast across screen when brisk
            let speed = hypot(rawDx, rawDy)
            let accel = min(2.6, 0.92 + pow(speed, 1.12) * 0.038)
            let zoomDamp = Double(1.0 / max(renderer?.zoomScale ?? 1.0, 1.0))
            let scale = cursorSensitivity * accel * (0.45 + 0.55 * zoomDamp)
            client.sendBinaryInput(.mouseMoveRelative(dx: Float(rawDx * scale), dy: Float(rawDy * scale)))
        }

        @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            onInteraction?()
            cancelScrollMomentum()

            // Tapping once while Drag Lock is active drops the dragged item cleanly
            if isDragLocked {
                setDragLock(false)
                return
            }

            let pt = gesture.location(in: view)
            if touchMode == .directTouch {
                let (nx, ny) = normalizedPoint(for: pt, in: view)
                client.sendBinaryInput(.mouseMoveAbsolute(nx: nx, ny: ny))
            }

            let now = CACurrentMediaTime()
            let dist = hypot(pt.x - lastTapPoint.x, pt.y - lastTapPoint.y)
            if now - lastTapTime < 0.29 && dist < 34 {
                consecutiveTapCount = min(consecutiveTapCount + 1, 3)
            } else {
                consecutiveTapCount = 1
            }
            lastTapTime = now
            lastTapPoint = pt

            hapticLight.impactOccurred(intensity: consecutiveTapCount >= 2 ? 0.78 : 0.5)
            client.sendBinaryInput(.mouseClick(.left, clickCount: consecutiveTapCount))
        }

        @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
            onInteraction?()
            cancelScrollMomentum()
            hapticMedium.impactOccurred(intensity: 0.7)
            client.sendBinaryInput(.mouseClick(.right, clickCount: 1))
        }

        @objc private func handleTwoFingerDoubleTap(_ gesture: UITapGestureRecognizer) {
            cancelScrollMomentum()
            if let renderer, renderer.zoomScale > 1.02 {
                hapticLight.impactOccurred(intensity: 0.7)
                renderer.resetViewport()
            } else {
                // When not zoomed, 2-finger double-tap toggles Drag Lock for effortless drag-and-scroll!
                setDragLock(!isDragLocked)
            }
        }

        @objc private func handleLongPressDrag(_ gesture: UILongPressGestureRecognizer) {
            guard let view = gesture.view else { return }
            let pt = gesture.location(in: view)

            switch gesture.state {
            case .began:
                onInteraction?()
                cancelScrollMomentum()
                lastLongPressPoint = pt
                isLongPressDrivingPan = true
                if touchMode == .directTouch {
                    let (nx, ny) = normalizedPoint(for: pt, in: view)
                    client.sendBinaryInput(.mouseMoveAbsolute(nx: nx, ny: ny))
                }
                if !isDraggingButton {
                    isDraggingButton = true
                    hapticMedium.impactOccurred()
                    client.sendBinaryInput(.mouseButton(.left, isDown: true))
                }
            case .changed:
                if isLongPressDrivingPan {
                    if touchMode == .directTouch {
                        let (nx, ny) = normalizedPoint(for: pt, in: view)
                        client.sendBinaryInput(.mouseMoveAbsolute(nx: nx, ny: ny))
                    } else {
                        let dx = Double(pt.x - lastLongPressPoint.x)
                        let dy = Double(pt.y - lastLongPressPoint.y)
                        if dx != 0 || dy != 0 {
                            sendRelativeMove(rawDx: dx, rawDy: dy)
                        }
                    }
                    lastLongPressPoint = pt
                    updateAutoEdgeScroll(for: pt, in: view)
                }
            case .ended, .cancelled, .failed:
                isLongPressDrivingPan = false
                activeEdgeScrollVelocityY = 0
                stopDisplayLinkIfIdle()
                if isDraggingButton && !isDragLocked {
                    isDraggingButton = false
                    client.sendBinaryInput(.mouseButton(.left, isDown: false))
                }
            default:
                break
            }
        }

        @objc private func handleOneFingerPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            // Avoid double-sending movement when longPressDrag is already driving this touch
            if isLongPressDrivingPan { return }

            let pt = gesture.location(in: view)

            switch gesture.state {
            case .began:
                onInteraction?()
                cancelScrollMomentum()
                lastPanPoint = pt

                // Tap-and-a-half (double-tap & drag): if user starts dragging right after a tap, engage left drag immediately!
                let now = CACurrentMediaTime()
                let dist = hypot(pt.x - lastTapPoint.x, pt.y - lastTapPoint.y)
                if !isDraggingButton && !isDragLocked && (now - lastTapTime) < 0.28 && dist < 44 {
                    isDraggingButton = true
                    hapticMedium.impactOccurred(intensity: 0.75)
                    client.sendBinaryInput(.mouseButton(.left, isDown: true))
                }

                if touchMode == .directTouch {
                    let (nx, ny) = normalizedPoint(for: pt, in: view)
                    client.sendBinaryInput(.mouseMoveAbsolute(nx: nx, ny: ny))
                }

            case .changed:
                if touchMode == .directTouch {
                    let (nx, ny) = normalizedPoint(for: pt, in: view)
                    client.sendBinaryInput(.mouseMoveAbsolute(nx: nx, ny: ny))
                } else {
                    let rawDx = Double(pt.x - lastPanPoint.x)
                    let rawDy = Double(pt.y - lastPanPoint.y)
                    if rawDx != 0 || rawDy != 0 {
                        sendRelativeMove(rawDx: rawDx, rawDy: rawDy)
                    }
                }
                lastPanPoint = pt
                updateAutoEdgeScroll(for: pt, in: view)

            case .ended, .cancelled, .failed:
                activeEdgeScrollVelocityY = 0
                stopDisplayLinkIfIdle()
                if isDraggingButton && !isDragLocked {
                    isDraggingButton = false
                    client.sendBinaryInput(.mouseButton(.left, isDown: false))
                }

            default:
                break
            }
        }

        @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let pt = gesture.location(in: view)

            // If user puts a 2nd finger down while actively dragging, promote to Drag Lock so they can scroll & drag freely!
            if gesture.state == .began && isDraggingButton && !isDragLocked {
                setDragLock(true)
            }

            let shouldPanViewport = (renderer?.zoomScale ?? 1.0) > 1.05 && !isDragLocked

            switch gesture.state {
            case .began:
                cancelScrollMomentum()
                lastScrollPoint = pt
                scrollAxisLock = .none
                scrollAccumX = 0
                scrollAccumY = 0
                if !shouldPanViewport {
                    client.sendBinaryInput(.scroll(dx: 0, dy: 0, phase: .began, momentum: .none))
                }

            case .changed:
                let rawDx = Double(pt.x - lastScrollPoint.x)
                let rawDy = Double(pt.y - lastScrollPoint.y)
                lastScrollPoint = pt

                if shouldPanViewport, let renderer {
                    let ndcDx = Float(rawDx / max(view.bounds.width, 1)) * 2.0
                    let ndcDy = -Float(rawDy / max(view.bounds.height, 1)) * 2.0
                    let maxOffset = renderer.zoomScale - 1.0
                    var nextPan = renderer.panOffset
                    nextPan.x = max(-maxOffset, min(maxOffset, nextPan.x + ndcDx))
                    nextPan.y = max(-maxOffset, min(maxOffset, nextPan.y + ndcDy))
                    renderer.panOffset = nextPan
                } else {
                    scrollAccumX += abs(rawDx)
                    scrollAccumY += abs(rawDy)
                    if scrollAxisLock == .none && (scrollAccumX + scrollAccumY) > 10 {
                        if scrollAccumY > scrollAccumX * 1.7 {
                            scrollAxisLock = .vertical
                        } else if scrollAccumX > scrollAccumY * 1.7 {
                            scrollAxisLock = .horizontal
                        }
                    }

                    let gain = 2.1
                    let outDx = (scrollAxisLock == .vertical) ? 0.0 : rawDx * gain
                    let outDy = (scrollAxisLock == .horizontal) ? 0.0 : rawDy * gain
                    client.sendBinaryInput(.scroll(dx: Float(outDx), dy: Float(outDy), phase: .changed, momentum: .none))
                }

            case .ended, .cancelled:
                if !shouldPanViewport {
                    client.sendBinaryInput(.scroll(dx: 0, dy: 0, phase: .ended, momentum: .none))

                    let vel = gesture.velocity(in: view)
                    let gain = 1.65
                    let vx = (scrollAxisLock == .vertical) ? 0.0 : Double(vel.x) * gain
                    let vy = (scrollAxisLock == .horizontal) ? 0.0 : Double(vel.y) * gain
                    if hypot(vx, vy) > 140 {
                        momentumVx = vx
                        momentumVy = vy
                        isMomentumActive = true
                        client.sendBinaryInput(.scroll(dx: 0, dy: 0, phase: .none, momentum: .began))
                        ensureDisplayLink()
                    }
                }
                scrollAxisLock = .none

            default:
                break
            }
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let renderer else { return }
            switch gesture.state {
            case .began:
                pinchStartZoom = renderer.zoomScale
            case .changed:
                let nextZoom = max(1.0, min(4.5, pinchStartZoom * Float(gesture.scale)))
                let maxOffset = nextZoom - 1.0
                let curPan = renderer.panOffset
                let clampedPan = SIMD2<Float>(
                    max(-maxOffset, min(maxOffset, curPan.x)),
                    max(-maxOffset, min(maxOffset, curPan.y))
                )
                renderer.setViewport(zoom: nextZoom, pan: clampedPan)
            default:
                break
            }
        }

        @objc private func handleThreeFingerSwipe(_ gesture: UISwipeGestureRecognizer) {
            cancelScrollMomentum()
            hapticMedium.impactOccurred()
            switch gesture.direction {
            case .left:
                client.sendInput(.systemAction(.spaceRight))
            case .right:
                client.sendInput(.systemAction(.spaceLeft))
            case .up:
                client.sendInput(.systemAction(.missionControl))
            default:
                break
            }
        }

        @objc private func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard edgeSwipeSpaceSwitch, let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                edgeSwipeFired = false
            case .changed:
                guard !edgeSwipeFired else { return }
                let tx = gesture.translation(in: view).x
                if gesture.edges.contains(.left) && tx > 42 {
                    edgeSwipeFired = true
                    hapticMedium.impactOccurred()
                    client.sendInput(.systemAction(.spaceLeft))
                } else if gesture.edges.contains(.right) && tx < -42 {
                    edgeSwipeFired = true
                    hapticMedium.impactOccurred()
                    client.sendInput(.systemAction(.spaceRight))
                }
            case .ended, .cancelled, .failed:
                edgeSwipeFired = false
            default:
                break
            }
        }
    }
}
