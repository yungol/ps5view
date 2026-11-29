import AVFoundation
import CoreAudio
import QuartzCore

/// Abre la capturadora USB (video + audio) y entrega cada fotograma al renderer sin colas intermedias.
final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "ps5view.session")
    private let videoQueue = DispatchQueue(label: "ps5view.video", qos: .userInteractive)
    private let renderer: Renderer
    private let stats: Stats
    private var audioOutput: AVCaptureAudioPreviewOutput?
    private var volume: Float = 1.0
    /// FPS pedidos a la capturadora (30 o 60). Solo se toca en sessionQueue.
    private var targetFps: Double = 30
    // Se escriben en la cola de sesión y se leen desde el overlay: protegidos con un lock.
    private let infoLock = NSLock()
    private var _deviceName = "-", _audioName = "-", _formatInfo = "-"
    private func locked<T>(_ f: () -> T) -> T { infoLock.lock(); defer { infoLock.unlock() }; return f() }
    var deviceName: String { get { locked { _deviceName } } set { locked { _deviceName = newValue } } }
    var audioName: String { get { locked { _audioName } } set { locked { _audioName = newValue } } }
    var formatInfo: String { get { locked { _formatInfo } } set { locked { _formatInfo = newValue } } }

    init(renderer: Renderer, stats: Stats) {
        self.renderer = renderer
        self.stats = stats
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] _ in self?.restart() }
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] _ in self?.restart() }
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { _ in
            AVCaptureDevice.requestAccess(for: .audio) { _ in self.restart() }
        }
    }

    func setVolume(_ v: Float) {
        sessionQueue.async { self.volume = v; self.audioOutput?.volume = v }
    }

    func setTargetFps(_ fps: Double) {
        sessionQueue.async { self.targetFps = fps; self.configure() }
    }

    private func restart() {
        sessionQueue.async { self.configure() }
    }

    private static func findVideoDevice() -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
        let ignored = ["OBS", "iPhone", "Vista del Escritorio", "Desk View"]
        return devices.first { d in !ignored.contains { d.localizedName.contains($0) } }
    }

    private static func findAudioDevice() -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        let usb = Int32(bitPattern: kAudioDeviceTransportTypeUSB)
        return devices.first { $0.transportType == usb && !$0.localizedName.contains("iPhone") }
    }

    /// Mejor formato: la mayor resolución que llegue a los fps pedidos, prefiriendo 4:2:0.
    /// Usa siempre la duración exacta de uno de los rangos del dispositivo (p. ej. 30.00003 fps),
    /// porque las capturadoras UVC solo aceptan valores discretos y lanzan una excepción si no.
    private static func bestFormat(_ d: AVCaptureDevice, targetFps: Double) -> (AVCaptureDevice.Format, CMTime)? {
        var best: (AVCaptureDevice.Format, CMTime, Double)?
        for f in d.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let pixels = Double(dims.width) * Double(dims.height)
            for r in f.videoSupportedFrameRateRanges {
                let fps = r.maxFrameRate
                // Penaliza alejarse del objetivo; quedarse corto pesa más que pasarse.
                let gap = fps >= targetFps - 0.5 ? (fps - targetFps) / targetFps * 0.1 : (targetFps - fps) / targetFps
                var score = pixels * (1 - min(gap, 0.99))
                if sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange { score *= 1.01 }
                if best == nil || score > best!.2 { best = (f, r.minFrameDuration, score) }
            }
        }
        return best.map { ($0.0, $0.1) }
    }


    private func configure() {
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        audioOutput = nil

        guard let device = Self.findVideoDevice(), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            deviceName = "Capturadora no encontrada"
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        deviceName = device.localizedName

        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        out.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(out) { session.addOutput(out) }

        if let audioDevice = Self.findAudioDevice(), let ain = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(ain) {
            session.addInput(ain)
            let preview = AVCaptureAudioPreviewOutput()
            preview.volume = volume
            if session.canAddOutput(preview) { session.addOutput(preview); audioOutput = preview }
            audioName = audioDevice.localizedName
        } else {
            audioName = "sin audio"
        }

        // En macOS el formato elegido se mantiene si el dispositivo sigue bloqueado al arrancar la sesión.
        var locked = false
        if let (format, duration) = Self.bestFormat(device, targetFps: targetFps), (try? device.lockForConfiguration()) != nil {
            locked = true
            device.activeFormat = format
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        }
        session.commitConfiguration()
        session.startRunning()
        if locked { device.unlockForConfiguration() }

        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let fps = 1.0 / device.activeVideoMinFrameDuration.seconds
        formatInfo = "\(dims.width)x\(dims.height) @ \(Int(fps.rounded())) fps"
        NSLog("PS5View: \(deviceName) \(formatInfo), audio: \(audioName)")
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        stats.frameCaptured()
        let arrival = CACurrentMediaTime()
        stats.frameArrived(macosDelay: arrival - CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds)
        renderer.submit(pixelBuffer: pb, arrival: arrival)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        stats.frameDropped()
    }
}
