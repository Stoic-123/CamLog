import SwiftUI
import MetalKit
import UIKit

struct MetalViewfinderView: UIViewRepresentable {
    let processor: MetalLogProcessor?
    let frameGuide: FrameGuideOption
    let isFrontCamera: Bool
    /// Called with (sensorNormalizedPoint, clampedScreenPointInView, isLongPressLock)
    let onFocusGesture: (CGPoint, CGPoint, Bool) -> Void
    /// Called with vertical EV delta in stops when dragging on the viewfinder
    let onExposureDragDelta: (Float) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView()
        mtkView.device = processor?.device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.preferredFramesPerSecond = 60
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        mtkView.backgroundColor = .black
        mtkView.isUserInteractionEnabled = true
        mtkView.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false

        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        tap.require(toFail: longPress)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleVerticalPan(_:)))
        pan.maximumNumberOfTouches = 1

        mtkView.addGestureRecognizer(tap)
        mtkView.addGestureRecognizer(longPress)
        mtkView.addGestureRecognizer(pan)
        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var parent: MetalViewfinderView
        /// Normalized aspect-fit scale in [-1, 1] NDC space from most recent draw pass
        private var currentAbsScale = SIMD2<Float>(1.0, 1.0)
        private var currentRotationMode: UInt32 = 1
        private var lastPanY: CGFloat = 0

        init(_ parent: MetalViewfinderView) {
            self.parent = parent
        }

        /// Computes the exact rendered video CGRect inside `view.bounds` (accounting for 4:3 or 16:9 letterbox bars)
        private func renderedVideoRect(in bounds: CGRect) -> CGRect {
            let sx = CGFloat(min(max(currentAbsScale.x, 0.05), 1.0))
            let sy = CGFloat(min(max(currentAbsScale.y, 0.05), 1.0))
            let videoW = bounds.width * sx
            let videoH = bounds.height * sy
            let originX = (bounds.width - videoW) * 0.5
            let originY = (bounds.height - videoH) * 0.5
            return CGRect(x: originX, y: originY, width: max(videoW, 1), height: max(videoH, 1))
        }

        private func resolveTouch(_ loc: CGPoint, in view: UIView) -> (sensorPoint: CGPoint, screenPoint: CGPoint)? {
            let videoRect = renderedVideoRect(in: view.bounds)
            // Ignore accidental taps deep inside top/bottom black bars where HUD buttons sit
            guard videoRect.insetBy(dx: -16, dy: -16).contains(loc) else {
                return nil
            }

            let clampedX = min(max(loc.x, videoRect.minX + 8), videoRect.maxX - 8)
            let clampedY = min(max(loc.y, videoRect.minY + 8), videoRect.maxY - 8)

            let fx = min(max((loc.x - videoRect.minX) / videoRect.width, 0.0), 1.0)
            let fy = min(max((loc.y - videoRect.minY) / videoRect.height, 0.0), 1.0)

            // Account for horizontal mirror on front camera
            let uvX = parent.isFrontCamera ? (1.0 - fx) : fx
            let uvY = fy

            // Match the exact UV transform used in `viewfinderVertex` (AppleLogShaders.metal)
            let sensorPt: CGPoint
            switch currentRotationMode {
            case 0: // Landscape Right (USB-C port on right — native sensor orientation)
                sensorPt = CGPoint(x: uvX, y: uvY)
            case 1: // Portrait upright (back camera)
                sensorPt = CGPoint(x: uvY, y: 1.0 - uvX)
            case 2: // Landscape Left (USB-C port on left)
                sensorPt = CGPoint(x: 1.0 - uvX, y: 1.0 - uvY)
            case 3: // Portrait Upside Down (or front portrait)
                sensorPt = CGPoint(x: 1.0 - uvY, y: uvX)
            default:
                sensorPt = CGPoint(x: uvY, y: 1.0 - uvX)
            }

            return (sensorPt, CGPoint(x: clampedX, y: clampedY))
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let view = gesture.view,
                  let resolved = resolveTouch(gesture.location(in: view), in: view) else {
                return
            }
            let haptic = UIImpactFeedbackGenerator(style: .light)
            haptic.impactOccurred()
            parent.onFocusGesture(resolved.sensorPoint, resolved.screenPoint, false)
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began,
                  let view = gesture.view,
                  let resolved = resolveTouch(gesture.location(in: view), in: view) else {
                return
            }
            let haptic = UIImpactFeedbackGenerator(style: .medium)
            haptic.impactOccurred()
            parent.onFocusGesture(resolved.sensorPoint, resolved.screenPoint, true)
        }

        @objc func handleVerticalPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let y = gesture.location(in: view).y
            switch gesture.state {
            case .began:
                lastPanY = y
            case .changed:
                let dy = lastPanY - y // Dragging up increases exposure (+EV)
                lastPanY = y
                let evDelta = Float(dy / max(view.bounds.height * 0.22, 120.0))
                if abs(evDelta) > 0.001 {
                    parent.onExposureDragDelta(evDelta)
                }
            default:
                break
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let processor = parent.processor,
                  let previewTex = processor.latestPreviewTexture,
                  let drawable = view.currentDrawable,
                  let passDesc = view.currentRenderPassDescriptor,
                  let cmdBuf = processor.commandQueue.makeCommandBuffer(),
                  let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }

            let interfaceOrientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            let rotMode = Self.rotationMode(for: interfaceOrientation, isFront: parent.isFrontCamera)
            let isRotated90 = (rotMode == 1 || rotMode == 3)

            let texW = Float(isRotated90 ? previewTex.height : previewTex.width)
            let texH = Float(isRotated90 ? previewTex.width  : previewTex.height)
            let viewW = Float(max(view.drawableSize.width, 1))
            let viewH = Float(max(view.drawableSize.height, 1))

            let texAspect = texW / max(texH, 1)
            let viewAspect = viewW / max(viewH, 1)

            var absScale = SIMD2<Float>(1.0, 1.0)
            if texAspect > viewAspect {
                absScale.y = viewAspect / texAspect
            } else {
                absScale.x = texAspect / viewAspect
            }

            self.currentAbsScale = absScale
            self.currentRotationMode = rotMode

            var signedScale = absScale
            if parent.isFrontCamera {
                signedScale.x = -signedScale.x
            }

            var uniforms = ViewfinderUniforms(
                scale: signedScale,
                rotationMode: rotMode,
                showFrameGuide: parent.frameGuide.rawValue
            )

            encoder.setRenderPipelineState(processor.viewfinderRenderPSO)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewfinderUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ViewfinderUniforms>.stride, index: 0)
            encoder.setFragmentTexture(previewTex, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            cmdBuf.present(drawable)
            cmdBuf.commit()
        }

        private static func rotationMode(for orientation: UIInterfaceOrientation, isFront: Bool) -> UInt32 {
            switch orientation {
            case .landscapeRight:
                return 0
            case .landscapeLeft:
                return 2
            case .portraitUpsideDown:
                return isFront ? 1 : 3
            default:
                return isFront ? 3 : 1
            }
        }
    }
}
