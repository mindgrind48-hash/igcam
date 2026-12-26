import SwiftUI
import MetalKit
import CoreImage

/// High-frequency live Metal viewfinder wrapping `MTKView` and rendering `CIImage` via `AGMetalRenderer`
/// with zero unnecessary CPU readbacks. Supports aspect-fill display cleanly.
public struct AGMetalView: UIViewRepresentable {
    public let image: CIImage?
    public let renderer: AGMetalRenderer
    public let aspectRatio: AGAspectRatio?
    public let fitMode: IGPreviewFitMode
    public let showZebra: Bool
    public let zebraThreshold: Double
    public let showPeaking: Bool

    public init(
        image: CIImage?,
        renderer: AGMetalRenderer,
        aspectRatio: AGAspectRatio? = nil,
        fitMode: IGPreviewFitMode = .fit,
        showZebra: Bool = false,
        zebraThreshold: Double = 0.92,
        showPeaking: Bool = false
    ) {
        self.image = image
        self.renderer = renderer
        self.aspectRatio = aspectRatio
        self.fitMode = fitMode
        self.showZebra = showZebra
        self.zebraThreshold = zebraThreshold
        self.showPeaking = showPeaking
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(renderer: renderer)
    }

    public func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = renderer.device
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.035, green: 0.035, blue: 0.043, alpha: 1.0)
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.delegate = context.coordinator
        view.contentMode = .scaleAspectFill
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.currentImage = image
        context.coordinator.aspectRatio = aspectRatio
        context.coordinator.fitMode = fitMode
        context.coordinator.showZebra = showZebra
        context.coordinator.zebraThreshold = zebraThreshold
        context.coordinator.showPeaking = showPeaking
        uiView.setNeedsDisplay()
    }

    public final class Coordinator: NSObject, MTKViewDelegate {
        let renderer: AGMetalRenderer
        var currentImage: CIImage?
        var aspectRatio: AGAspectRatio?
        var fitMode: IGPreviewFitMode = .fit
        var showZebra = false
        var zebraThreshold: Double = 0.92
        var showPeaking = false

        init(renderer: AGMetalRenderer) {
            self.renderer = renderer
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard var image = currentImage,
                  let drawable = view.currentDrawable,
                  let queue = renderer.commandQueue,
                  let commandBuffer = queue.makeCommandBuffer() else {
                return
            }

            // Optional lightweight Core Image preview overlays (fallback + simulator compatible)
            if showPeaking, let edges = CIFilter(name: "CIEdges") {
                edges.setValue(image, forKey: kCIInputImageKey)
                edges.setValue(3.5, forKey: kCIInputIntensityKey)
                if let eImg = edges.outputImage,
                   let amber = CIFilter(name: "CIFalseColor"),
                   let screen = CIFilter(name: "CIScreenBlendMode") {
                    amber.setValue(eImg, forKey: kCIInputImageKey)
                    amber.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 0), forKey: "inputColor0")
                    amber.setValue(CIColor(red: 0.95, green: 0.70, blue: 0.30, alpha: 0.75), forKey: "inputColor1")
                    if let tint = amber.outputImage {
                        screen.setValue(tint, forKey: kCIInputImageKey)
                        screen.setValue(image, forKey: kCIInputBackgroundImageKey)
                        if let out = screen.outputImage { image = out }
                    }
                }
            }

            let drawableSize = view.drawableSize
            var imgExtent = image.extent
            guard imgExtent.width > 0, imgExtent.height > 0 else { return }

            // Bug #2 fix: apply selected aspect ratio crop directly inside live preview so it matches saved photo!
            if let aspectRatio {
                let crop = AGMath.aspectCropRect(for: imgExtent.size, aspectRatio: aspectRatio.ratio)
                    .offsetBy(dx: imgExtent.origin.x, dy: imgExtent.origin.y)
                image = image.cropped(to: crop)
                imgExtent = image.extent
            }

            let scaleX = drawableSize.width / imgExtent.width
            let scaleY = drawableSize.height / imgExtent.height
            let scale = (fitMode == .fit) ? min(scaleX, scaleY) : max(scaleX, scaleY)
            let scaled = image.transformed(by: CGAffineTransform(translationX: -imgExtent.origin.x, y: -imgExtent.origin.y)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            let ox = (scaled.extent.width - drawableSize.width) * 0.5
            let oy = (scaled.extent.height - drawableSize.height) * 0.5
            let targetRect = CGRect(x: ox, y: oy, width: drawableSize.width, height: drawableSize.height)

            // Clear letterbox background to obsidian when fitting
            let background = CIImage(color: CIColor(red: 0.035, green: 0.035, blue: 0.043, alpha: 1.0))
                .cropped(to: targetRect)
            let composited = scaled.composited(over: background)

            renderer.ciContext.render(
                composited,
                to: drawable.texture,
                commandBuffer: commandBuffer,
                bounds: targetRect,
                colorSpace: renderer.colourSpace
            )
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
