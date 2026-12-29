import AppKit
import ApplicationServices

struct SwitchWindow {
    let pid: pid_t
    let windowID: CGWindowID
    let element: AXUIElement?   // nil = la app aun no ha contestado; se puede saltar a ella igual
    let appName: String
    let title: String
    let icon: NSImage?
    let minimized: Bool
}

enum Windows {
    /// Lista inmediata: nunca espera a otra app.
    static func list() -> [SwitchWindow] { WindowStore.shared.snapshot() }

    /// Para la linea de comandos: pregunta a todas las apps y espera lo que haga falta (con tope).
    static func freshList(timeout: Double = 5) -> [SwitchWindow] {
        WindowStore.shared.refreshAll()
        let end = Date().addingTimeInterval(timeout)
        while WindowStore.shared.busy, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return list()
    }

    /// Cierra la ventana pulsando su boton de cerrar (como el circulo rojo). Si la app pide guardar,
    /// la ventana sigue ahi y el siguiente refresco de la lista la vuelve a mostrar.
    static func close(_ w: SwitchWindow) {
        guard let element = w.element else { return }
        WindowStore.shared.worker(for: w.pid)?.queue.async {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &ref) == .success,
                  let ref else { return }
            AXUIElementPerformAction(ref as! AXUIElement, kAXPressAction as CFString)
        }
    }

    static func focus(_ w: SwitchWindow) {
        Recency.shared.touch(w.windowID)   // registrar ya: el AXObserver puede tardar unos ms
        // El salto lo hace el WindowServer: funciona aunque la app no responda.
        if !w.minimized { bringToFront(w) }
        WindowStore.shared.worker(for: w.pid)?.queue.async {
            if let element = w.element, w.minimized {
                AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            if w.minimized { bringToFront(w) }
            let axApp = AXUIElementCreateApplication(w.pid)
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            guard let element = w.element else { return }
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
    }

    /// Trae el proceso con ESA ventana al frente: si esta en otro Space (o en pantalla completa),
    /// macOS salta a ese Space.
    private static func bringToFront(_ w: SwitchWindow) {
        var psn = ProcessSerialNumber()
        GetProcessForPID(w.pid, &psn)
        _SLPSSetFrontProcessWithOptions(&psn, w.windowID, 0x200)   // 0x200 = userGenerated
        makeKeyWindow(&psn, w.windowID)
    }

    /// Evento sintetico que convierte la ventana en ventana clave de su proceso (igual que AltTab).
    private static func makeKeyWindow(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID) {
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        withUnsafeBytes(of: wid) { for (i, b) in $0.enumerated() { bytes[0x3c + i] = b } }
        for i in 0x20..<0x30 { bytes[i] = 0xff }
        bytes[0x08] = 0x01
        SLPSPostEventRecordTo(&psn, &bytes[0])
        bytes[0x08] = 0x02
        SLPSPostEventRecordTo(&psn, &bytes[0])
    }
}
