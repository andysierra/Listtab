import AppKit
import ApplicationServices

/// Todo lo que haya que preguntarle o pedirle a UNA app, en su propia cola: si se cuelga, solo se
/// atasca su cola.
final class AppWorker {
    let pid: pid_t
    let name: String
    let icon: NSImage?
    let queue: DispatchQueue

    // Solo hilo principal
    var inFlight = false
    var again = false
    var failures = 0

    // Solo `queue`
    private var elements: [CGWindowID: AXUIElement] = [:]   // sobreviven al cambio de Space de la ventana
    private var notFound: [CGWindowID: Date] = [:]
    private var observer: AXObserver?

    init(app: NSRunningApplication) {
        pid = app.processIdentifier
        name = app.localizedName ?? "?"
        icon = app.icon.map(Self.rasterize)
        queue = DispatchQueue(label: "listtab.app.\(app.processIdentifier)", qos: .userInteractive)
    }

    deinit {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    /// Icono ya dibujado en memoria: al abrir el panel no se lee nada del disco.
    private static func rasterize(_ icon: NSImage) -> NSImage {
        let px = 64
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return icon }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: px / 2, height: px / 2))
        img.addRepresentation(rep)
        return img
    }

    // MARK: - En `queue`

    private struct NoAnswer: Error {}

    /// nil = el atributo no existe o la ventana ya no esta. Lanza si la app no contesta.
    private func attr<T>(_ el: AXUIElement, _ name: String) throws -> T? {
        var ref: CFTypeRef?
        switch AXUIElementCopyAttributeValue(el, name as CFString, &ref) {
        case .success: return ref as? T
        case .cannotComplete, .apiDisabled: throw NoAnswer()
        default: return nil
        }
    }

    /// Ventanas de la app; `ids` son las que el WindowServer dice que tiene. nil = no contesta.
    func scan(_ ids: [CGWindowID]) -> [ScannedWindow]? {
        do {
            let axApp = AXUIElementCreateApplication(pid)
            var current: Set<CGWindowID> = []
            for el in try attr(axApp, kAXWindowsAttribute) as [AXUIElement]? ?? [] {
                var id: CGWindowID = 0
                _AXUIElementGetWindow(el, &id)
                if id != 0 { elements[id] = el; current.insert(id) }
            }
            let alive = Set(ids).union(current)
            elements = elements.filter { alive.contains($0.key) }
            notFound = notFound.filter { alive.contains($0.key) && $0.value.timeIntervalSinceNow > -60 }

            // Las de otros Spaces no salen en kAXWindows.
            let elsewhere = ids.filter { !current.contains($0) && ServerWindows.hasSpace($0) }
            try search(Set(elsewhere.filter { elements[$0] == nil && notFound[$0] == nil }))

            var out: [ScannedWindow] = []
            for id in current.union(elsewhere) {
                guard let el = elements[id] else { continue }
                guard let sub: String = try attr(el, kAXSubroleAttribute) else {
                    if !current.contains(id) { elements[id] = nil }   // elemento caducado: se volvera a buscar
                    continue
                }
                guard sub == kAXStandardWindowSubrole as String || sub == kAXDialogSubrole as String else { continue }
                out.append(ScannedWindow(id: id, element: el, title: try attr(el, kAXTitleAttribute) ?? "",
                                         minimized: try attr(el, kAXMinimizedAttribute) ?? false))
            }
            return out
        } catch { return nil }
    }

    /// Busca ventanas de otros Spaces probando ids internos de AXUIElement por token remoto. Son hasta
    /// 1000 consultas: se abandona en cuanto la app deja de contestar, y lo no hallado se recuerda 60 s.
    private func search(_ wanted: Set<CGWindowID>) throws {
        guard !wanted.isEmpty else { return }
        var pending = wanted
        let deadline = Date().addingTimeInterval(2)   // contesta, pero lentisimo: se sigue otro dia
        var token = Data(count: 20)
        withUnsafeBytes(of: pid) { token.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: Int32(0x636f636f)) { token.replaceSubrange(8..<12, with: $0) }   // "coco"
        for elementID: UInt64 in 0..<1000 where !pending.isEmpty {
            if elementID % 50 == 0, Date() > deadline { return }
            withUnsafeBytes(of: elementID) { token.replaceSubrange(12..<20, with: $0) }
            guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(el, &id) == .cannotComplete { throw NoAnswer() }
            if id != 0, pending.remove(id) != nil { elements[id] = el }
        }
        for id in pending { notFound[id] = Date() }
    }

    /// Avisos de foco y de ventana nueva. Suscribirse tambien es una llamada a la app: si no contesta
    /// (tipico mientras arranca), se reintenta en la siguiente actualizacion.
    func observeIfNeeded() {
        guard observer == nil else { return }
        var obs: AXObserver?
        guard AXObserverCreate(pid, focusCallback, &obs) == .success, let obs else { return }
        let axApp = AXUIElementCreateApplication(pid)
        for n in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification] {
            if AXObserverAddNotification(obs, axApp, n as CFString, nil) == .cannotComplete { return }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        observer = obs
    }

    func focusedWindow() -> CGWindowID? {
        guard let el: AXUIElement = try? attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute) else { return nil }
        var id: CGWindowID = 0
        _AXUIElementGetWindow(el, &id)
        return id == 0 ? nil : id
    }
}

private let focusCallback: AXObserverCallback = { _, element, _, _ in
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    Recency.shared.focusSignal(pid: pid)
}
