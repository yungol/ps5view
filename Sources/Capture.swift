import AVFoundation
import CoreAudio
import QuartzCore

/// Abre la capturadora USB (video + audio) y entrega cada fotograma al renderer sin colas intermedias.
final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    // Video y audio van en sesiones separadas: un cambio de audio (p. ej. conectar audífonos
    // Bluetooth) nunca detiene la imagen.
    private let session = AVCaptureSession()
    private let audioSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "ps5view.session")
    private let videoQueue = DispatchQueue(label: "ps5view.video", qos: .userInteractive)
    private let renderer: Renderer
    private let stats: Stats
    private var audioOutput: AVCaptureAudioPreviewOutput?
    private var volume: Float = 1.0
    /// FPS pedidos a la capturadora (30 o 60). Solo se toca en sessionQueue.
    private var targetFps: Double = 30
    /// IDs de los dispositivos en uso (solo sessionQueue), para ignorar los que no son nuestros.
    private var videoUID: String?
    private var audioUID: String?
    private var lastRestart = 0.0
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
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] n in
            self?.deviceChanged(n.object as? AVCaptureDevice, connected: true)
        }
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] n in
            self?.deviceChanged(n.object as? AVCaptureDevice, connected: false)
        }
        nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            NSLog("PS5View: error de captura de video: \(String(describing: n.userInfo))")
            self?.sessionQueue.async { self?.configureVideo() }
        }
        nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: audioSession, queue: nil) { [weak self] _ in
            self?.sessionQueue.async { self?.configureAudio() }
        }
        // Si cambia la salida de audio del sistema (audífonos Bluetooth, parlantes), se rehace solo el audio.
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, sessionQueue) { [weak self] _, _ in
            self?.configureAudio()
        }
        // Vigilante: si la imagen se detiene más de 3 s con la capturadora conectada, se reinicia el video.
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 5, repeating: 1)
        timer.setEventHandler { [weak self] in self?.watchdog() }
        timer.resume()
        watchdogTimer = timer
    }
    private var watchdogTimer: DispatchSourceTimer?

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { _ in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async { self.configureVideo(); self.configureAudio() }
            }
        }
    }

    func setVolume(_ v: Float) {
        sessionQueue.async { self.volume = v; self.audioOutput?.volume = v }
    }

    func setTargetFps(_ fps: Double) {
        sessionQueue.async { self.targetFps = fps; self.configureVideo() }
    }

    /// Solo reacciona a dispositivos que nos importan: la capturadora y su audio.
    private func deviceChanged(_ device: AVCaptureDevice?, connected: Bool) {
        sessionQueue.async {
            guard let device else { return }
            if device.hasMediaType(.video) {
                if connected ? self.videoUID == nil : device.uniqueID == self.videoUID { self.configureVideo() }
            } else if device.hasMediaType(.audio) {
                if connected ? self.audioUID == nil : device.uniqueID == self.audioUID { self.configureAudio() }
            }
        }
    }

    private func watchdog() {
        let now = CACurrentMediaTime()
        guard videoUID != nil, now - stats.peek().lastFrame > 3, now - lastRestart > 5 else { return }
        NSLog("PS5View: sin fotogramas, reiniciando la captura")
        configureVideo()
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

    private func configureVideo() {
        lastRestart = CACurrentMediaTime()
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        videoUID = nil

        guard let device = Self.findVideoDevice(), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            deviceName = "Capturadora no encontrada"
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        deviceName = device.localizedName
        videoUID = device.uniqueID

        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        out.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(out) { session.addOutput(out) }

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
        NSLog("PS5View: \(deviceName) \(formatInfo)")
    }

    /// Audio de la capturadora hacia la salida actual del sistema (parlantes o audífonos).
    private func configureAudio() {
        if audioSession.isRunning { audioSession.stopRunning() }
        audioSession.beginConfiguration()
        audioSession.inputs.forEach { audioSession.removeInput($0) }
        audioSession.outputs.forEach { audioSession.removeOutput($0) }
        audioOutput = nil
        audioUID = nil

        guard let device = Self.findAudioDevice(), let input = try? AVCaptureDeviceInput(device: device),
              audioSession.canAddInput(input) else {
            audioName = "sin audio"
            audioSession.commitConfiguration()
            return
        }
        audioSession.addInput(input)
        let preview = AVCaptureAudioPreviewOutput()
        preview.volume = volume
        if audioSession.canAddOutput(preview) { audioSession.addOutput(preview); audioOutput = preview }
        audioSession.commitConfiguration()
        audioSession.startRunning()
        audioUID = device.uniqueID
        audioName = device.localizedName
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
