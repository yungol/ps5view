import AppKit
import IOKit.pwr_mgt
import QuartzCore

final class MetalView: NSView {
    let metalLayer = CAMetalLayer()
    var onKey: ((NSEvent) -> Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = metalLayer
        metalLayer.backgroundColor = NSColor.black.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func makeBackingLayer() -> CALayer { metalLayer }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); updateDrawableSize() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateDrawableSize() }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
    override func mouseMoved(with event: NSEvent) { NSCursor.setHiddenUntilMouseMoves(true) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var view: MetalView!
    let overlay = NSTextField(labelWithString: "")
    let settings = Settings()
    let stats = Stats()
    var renderer: Renderer!
    var capture: Capture!
    var showInfo = false
    var muted = false
    var fps60 = false
    var helpUntil = CACurrentMediaTime() + 6
    var sleepAssertion: IOPMAssertionID = 0
    var activity: NSObjectProtocol?
    let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PS5View.log")
    var logHandle: FileHandle?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        view = MetalView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "PS5View"
        window.contentView = view
        window.backgroundColor = .black
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()

        overlay.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        overlay.textColor = .white
        overlay.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        overlay.drawsBackground = true
        overlay.maximumNumberOfLines = 0
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            overlay.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
        ])

        guard let r = Renderer(layer: view.metalLayer, settings: settings, stats: stats) else {
            fatalError("Metal no disponible")
        }
        renderer = r
        capture = Capture(renderer: r, stats: stats)
        r.startDisplayLink()
        view.onKey = { [weak self] e in self?.handleKey(e) ?? false }

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        window.acceptsMouseMovedEvents = true
        NSApp.activate(ignoringOtherApps: true)
        window.toggleFullScreen(nil)
        NSCursor.setHiddenUntilMouseMoves(true)

        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), "PS5View jugando" as CFString, &sleepAssertion)

        // Evita App Nap y el agrupamiento de temporizadores: la app es sensible al retraso.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
                                                         reason: "Visor de consola en tiempo real")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: logURL)

        capture.start()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshOverlay() }
        refreshOverlay()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { IOPMAssertionRelease(sleepAssertion) }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Salir de PS5View", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        if e.keyCode == 53 { // Esc
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            return true
        }
        guard let key = e.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "f": window.toggleFullScreen(nil)
        case "u": settings.update { $0.mode = $0.mode == .original ? .enhanced : .original }
        case "c": settings.update { $0.mode = $0.mode == .split ? .enhanced : .split }
        case "m": muted.toggle(); capture.setVolume(muted ? 0 : 1)
        case "i": showInfo.toggle()
        case "[": settings.update { $0.sharpness = max(0, $0.sharpness - 0.1) }
        case "]": settings.update { $0.sharpness = min(1, $0.sharpness + 0.1) }
        case "r": settings.update { $0.fullRange.toggle() }
        case "v": settings.update { $0.vsync.toggle() }
        case "t": fps60.toggle(); capture.setTargetFps(fps60 ? 60 : 30)
        case "h": helpUntil = helpUntil > CACurrentMediaTime() ? 0 : CACurrentMediaTime() + 3600
        default: return false
        }
        refreshOverlay(keepCounters: true)
        return true
    }

    private func writeLog() {
        let cfg = settings.get()
        let info = stats.peek()
        let thermal = ["normal", "regular", "alto", "crítico"][ProcessInfo.processInfo.thermalState.rawValue]
        let df = DateFormatter(); df.dateFormat = "HH:mm:ss"
        let line = String(format: "%@ captura %.0f mostrados %.0f descartados %d | macOS %.0f ms + app %.0f ms | %@ -> %@ modo %d fullscreen %@ bajoConsumo %@ térmico %@ | %@\n",
                          df.string(from: Date()), last.fps, last.shown, last.dropped, last.macos, last.latency,
                          info.input, info.output, cfg.mode.rawValue,
                          window.styleMask.contains(.fullScreen) ? "sí" : "no",
                          ProcessInfo.processInfo.isLowPowerModeEnabled ? "sí" : "no", thermal, capture.formatInfo)
        logHandle?.write(line.data(using: .utf8)!)
    }

    private var last = (fps: 0.0, shown: 0.0, dropped: 0, latency: 0.0, macos: 0.0)

    private func refreshOverlay(keepCounters: Bool = false) {
        let now = CACurrentMediaTime()
        if !keepCounters {
            let s = stats.snapshot()
            last = (Double(s.captured) * 2, Double(s.presented) * 2, s.dropped * 2, s.latencyMs, s.macosMs)
            writeLog()
        }
        let cfg = settings.get()
        let info = stats.peek()
        let noSignal = now - info.lastFrame > 1.0
        var lines: [String] = []
        if noSignal { lines.append("Sin señal: \(capture.deviceName)") }

        if showInfo {
            let modeName = ["Original", "MetalFX", "Comparación (izq. original / der. MetalFX)"][Int(cfg.mode.rawValue)]
            lines += [
                "Capturadora: \(capture.deviceName)  \(capture.formatInfo)",
                "Audio:       \(capture.audioName)\(muted ? " (silenciado)" : "")",
                "Entrada:     \(info.input)  ->  pantalla \(info.output)",
                "Modo:        \(modeName)  escalador \(info.scaler ? "activo" : "inactivo")",
                "Nitidez:     \(String(format: "%.1f", cfg.sharpness))   Rango: \(cfg.fullRange ? "completo" : "limitado")   VSync: \(cfg.vsync ? "sí" : "no")",
                String(format: "FPS:         captura %.0f  mostrados %.0f  descartados %d", last.fps, last.shown, last.dropped),
                String(format: "Latencia:    macOS/USB %.1f ms + PS5View %.1f ms = %.1f ms", last.macos, last.latency, last.macos + last.latency),
            ]
        }
        if helpUntil > now {
            if !lines.isEmpty { lines.append("") }
            lines += [
                "F pantalla completa · U escalado on/off · C comparar · M silencio",
                "T 30/60 fps · I info · [ ] nitidez · R rango de color · V vsync · H ayuda · ⌘Q salir",
            ]
        }
        overlay.stringValue = lines.joined(separator: "\n")
        overlay.isHidden = lines.isEmpty
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
