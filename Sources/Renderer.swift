import AVFoundation
import Metal
import MetalFX
import QuartzCore

/// Ajustes compartidos entre el hilo principal (teclado) y el hilo de captura (render).
final class Settings: @unchecked Sendable {
    enum Mode: Int32 { case original = 0, enhanced = 1, split = 2 }
    struct State {
        var mode: Mode = .enhanced
        var sharpness: Float = 0.3
        var fullRange = false
        var vsync = true
    }
    private let lock = NSLock()
    private var state = State()
    func get() -> State { lock.lock(); defer { lock.unlock() }; return state }
    func update(_ f: (inout State) -> Void) { lock.lock(); f(&state); lock.unlock() }
}

/// Estadísticas que lee el overlay.
final class Stats: @unchecked Sendable {
    private let lock = NSLock()
    private var captured = 0, presented = 0, dropped = 0
    private var latencySum = 0.0, latencyCount = 0
    private var macosSum = 0.0, macosCount = 0
    private var inputSize = "-", outputSize = "-", scalerActive = false
    private var lastFrameTime = 0.0

    /// Lectura sin reiniciar contadores.
    func peek() -> (input: String, output: String, scaler: Bool, lastFrame: Double) {
        lock.lock(); defer { lock.unlock() }
        return (inputSize, outputSize, scalerActive, lastFrameTime)
    }

    func frameCaptured() { lock.lock(); captured += 1; lastFrameTime = CACurrentMediaTime(); lock.unlock() }
    func frameDropped() { lock.lock(); dropped += 1; lock.unlock() }
    /// Tiempo desde la marca del fotograma (pts) hasta que macOS nos lo entrega.
    func frameArrived(macosDelay: Double) {
        lock.lock()
        if macosDelay > 0 && macosDelay < 1 { macosSum += macosDelay; macosCount += 1 }
        lock.unlock()
    }
    /// Tiempo desde que nos llega el fotograma hasta que está en pantalla.
    func framePresented(latency: Double) {
        lock.lock(); presented += 1
        if latency > 0 && latency < 1 { latencySum += latency; latencyCount += 1 }
        lock.unlock()
    }
    func setInfo(input: String, output: String, scaler: Bool) {
        lock.lock(); inputSize = input; outputSize = output; scalerActive = scaler; lock.unlock()
    }
    /// Devuelve y reinicia los contadores del intervalo.
    func snapshot() -> (captured: Int, presented: Int, dropped: Int, latencyMs: Double, macosMs: Double) {
        lock.lock(); defer { lock.unlock() }
        let r = (captured, presented, dropped,
                 latencyCount > 0 ? latencySum / Double(latencyCount) * 1000 : 0,
                 macosCount > 0 ? macosSum / Double(macosCount) * 1000 : 0)
        captured = 0; presented = 0; dropped = 0; latencySum = 0; latencyCount = 0; macosSum = 0; macosCount = 0
        return r
    }
}

private struct PresentParams {
    var sharpness: Float
    var mode: Int32
    var split: Float
    var lineWidth: Float
}

final class Renderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    let device: MTLDevice
    let layer: CAMetalLayer
    private let queue: MTLCommandQueue
    private let yuvPipeline: MTLRenderPipelineState
    private let presentPipeline: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache!
    private let settings: Settings
    private let stats: Stats

    private var rgbTex: MTLTexture?
    private var upTex: MTLTexture?
    private var scaler: MTLFXSpatialScaler?
    private var scalerKey = (0, 0, 0, 0)
    private let scalerSupported: Bool

    // Último fotograma recibido; la capturadora lo deja aquí y el display link lo dibuja.
    private let frameLock = NSLock()
    private var pending: (CVPixelBuffer, Double)?
    private var displayLink: CAMetalDisplayLink?
    private var linkThread: Thread?

    init?(layer: CAMetalLayer, settings: Settings, stats: Stats) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.layer = layer
        self.queue = queue
        self.settings = settings
        self.stats = stats
        self.scalerSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)

        do {
            let lib = try device.makeLibrary(source: shaderSource, options: nil)
            let vs = lib.makeFunction(name: "fullscreenVS")

            let d1 = MTLRenderPipelineDescriptor()
            d1.vertexFunction = vs
            d1.fragmentFunction = lib.makeFunction(name: "yuvToRGB")
            d1.colorAttachments[0].pixelFormat = .rgba16Float
            yuvPipeline = try device.makeRenderPipelineState(descriptor: d1)

            let d2 = MTLRenderPipelineDescriptor()
            d2.vertexFunction = vs
            d2.fragmentFunction = lib.makeFunction(name: "present")
            d2.colorAttachments[0].pixelFormat = .bgra8Unorm
            presentPipeline = try device.makeRenderPipelineState(descriptor: d2)
        } catch {
            NSLog("PS5View: error compilando shaders: \(error)")
            return nil
        }
        super.init()

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.maximumDrawableCount = 3
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// Arranca el bucle de dibujo sincronizado con la pantalla, en su propio hilo.
    func startDisplayLink() {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = self
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.preferredFrameLatency = 1
        displayLink = link
        let t = Thread {
            link.add(to: .current, forMode: .default)
            RunLoop.current.run()
        }
        t.name = "ps5view.render"
        t.qualityOfService = .userInteractive
        t.start()
        linkThread = t
    }

    /// Llamado desde la cola de captura: guarda el fotograma y vuelve enseguida (nunca bloquea).
    func submit(pixelBuffer pb: CVPixelBuffer, arrival: Double) {
        frameLock.lock(); pending = (pb, arrival); frameLock.unlock()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        frameLock.lock(); let p = pending; pending = nil; frameLock.unlock()
        guard let (pb, arrival) = p else { return } // sin fotograma nuevo: la pantalla mantiene el anterior
        draw(pixelBuffer: pb, arrival: arrival, drawable: update.drawable)
    }

    private func makeTexture(_ w: Int, _ h: Int, usage: MTLTextureUsage) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    private func planeTexture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        var out: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, format, w, h, plane, &out)
        return out
    }

    private func ensureScaler(inW: Int, inH: Int, outW: Int, outH: Int) -> Bool {
        if scaler != nil && scalerKey == (inW, inH, outW, outH) { return true }
        scaler = nil; upTex = nil
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = inW; d.inputHeight = inH
        d.outputWidth = outW; d.outputHeight = outH
        d.colorTextureFormat = .rgba16Float
        d.outputTextureFormat = .rgba16Float
        d.colorProcessingMode = .perceptual
        guard let s = d.makeSpatialScaler(device: device),
              let out = makeTexture(outW, outH, usage: s.outputTextureUsage.union([.shaderRead])) else {
            NSLog("PS5View: no se pudo crear el escalador MetalFX")
            return false
        }
        scaler = s; upTex = out
        scalerKey = (inW, inH, outW, outH)
        return true
    }

    /// Dibuja un fotograma en el drawable que entrega el display link.
    private func draw(pixelBuffer pb: CVPixelBuffer, arrival: Double, drawable: CAMetalDrawable) {
        let cfg = settings.get()
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard CVPixelBufferGetPlaneCount(pb) == 2,
              let yRef = planeTexture(pb, plane: 0, format: .r8Unorm),
              let cRef = planeTexture(pb, plane: 1, format: .rg8Unorm),
              let yTex = CVMetalTextureGetTexture(yRef),
              let cTex = CVMetalTextureGetTexture(cRef) else { return }

        if rgbTex == nil || rgbTex!.width != w || rgbTex!.height != h {
            rgbTex = makeTexture(w, h, usage: [.renderTarget, .shaderRead])
            scaler = nil
        }
        guard let rgbTex, let cb = queue.makeCommandBuffer() else { return }

        // 1) YUV -> RGB a resolución nativa de la capturadora.
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = rgbTex
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        if let enc = cb.makeRenderCommandEncoder(descriptor: rp) {
            var full: Int32 = cfg.fullRange ? 1 : 0
            enc.setRenderPipelineState(yuvPipeline)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(cTex, index: 1)
            enc.setFragmentBytes(&full, length: 4, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        if layer.displaySyncEnabled != cfg.vsync { layer.displaySyncEnabled = cfg.vsync }
        let dw = drawable.texture.width, dh = drawable.texture.height

        // Rectángulo que mantiene la proporción de la imagen (barras negras si hace falta).
        let scale = min(Double(dw) / Double(w), Double(dh) / Double(h))
        let rw = Int((Double(w) * scale).rounded()), rh = Int((Double(h) * scale).rounded())
        let rx = (dw - rw) / 2, ry = (dh - rh) / 2

        // 2) MetalFX: escala la imagen al tamaño exacto en pantalla.
        var enhancedTex: MTLTexture = rgbTex
        var usingScaler = false
        if cfg.mode != .original && scalerSupported && rw > w && rh > h && ensureScaler(inW: w, inH: h, outW: rw, outH: rh),
           let scaler, let upTex {
            scaler.colorTexture = rgbTex
            scaler.outputTexture = upTex
            scaler.inputContentWidth = w
            scaler.inputContentHeight = h
            scaler.encode(commandBuffer: cb)
            enhancedTex = upTex
            usingScaler = true
        }

        // 3) Presentación en pantalla.
        let pp = MTLRenderPassDescriptor()
        pp.colorAttachments[0].texture = drawable.texture
        pp.colorAttachments[0].loadAction = .clear
        pp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pp.colorAttachments[0].storeAction = .store
        if let enc = cb.makeRenderCommandEncoder(descriptor: pp) {
            var params = PresentParams(sharpness: cfg.sharpness, mode: cfg.mode.rawValue,
                                       split: 0.5, lineWidth: 1.0 / Float(rw))
            enc.setViewport(MTLViewport(originX: Double(rx), originY: Double(ry),
                                        width: Double(rw), height: Double(rh), znear: 0, zfar: 1))
            enc.setRenderPipelineState(presentPipeline)
            enc.setFragmentTexture(rgbTex, index: 0)
            enc.setFragmentTexture(enhancedTex, index: 1)
            enc.setFragmentBytes(&params, length: MemoryLayout<PresentParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        stats.setInfo(input: "\(w)x\(h)", output: "\(rw)x\(rh)", scaler: usingScaler)
        let stats = self.stats
        drawable.addPresentedHandler { d in
            stats.framePresented(latency: d.presentedTime > 0 ? d.presentedTime - arrival : -1)
        }
        // Mantener vivas las texturas de CoreVideo hasta que la GPU termine.
        cb.addCompletedHandler { _ in _ = yRef; _ = cRef }
        cb.present(drawable)
        cb.commit()
    }
}
