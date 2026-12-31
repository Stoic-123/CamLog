import SwiftUI
import MetalKit

struct MetalViewfinderView: UIViewRepresentable {
    let processor: MetalLogProcessor?
    let frameGuide: FrameGuideOption
    let isFrontCamera: Bool
    let onTapFocus: (CGPoint, CGPoint) -> Void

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
        mtkView.clearColor = MTLClearColor(red: 0.03, green: 0.03, blue: 0.03, alpha: 1.0)
        mtkView.backgroundColor = .black
        mtkView.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mtkView.addGestureRecognizer(tap)
        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var parent: MetalViewfinderView

        init(_ parent: MetalViewfinderView) {
            self.parent = parent
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let loc = gesture.location(in: view)
            let ux = min(max(loc.x / max(view.bounds.width, 1), 0), 1)
            let uy = min(max(loc.y / max(view.bounds.height, 1), 0), 1)

            // Map UI screen tap coordinates to native landscape-right camera sensor coordinates
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            let sensorPt: CGPoint
            switch orientation {
            case .landscapeRight:
                sensorPt = CGPoint(x: ux, y: uy)
            case .landscapeLeft:
                sensorPt = CGPoint(x: 1.0 - ux, y: 1.0 - uy)
            case .portraitUpsideDown:
                sensorPt = CGPoint(x: 1.0 - uy, y: ux)
            default:
                sensorPt = CGPoint(x: uy, y: 1.0 - ux)
            }
            parent.onTapFocus(sensorPt, loc)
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

            var scale = SIMD2<Float>(1.0, 1.0)
            if texAspect > viewAspect {
                scale.y = viewAspect / texAspect
            } else {
                scale.x = texAspect / viewAspect
            }
            if parent.isFrontCamera {
                scale.x = -scale.x
            }

            var uniforms = ViewfinderUniforms(
                scale: scale,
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
