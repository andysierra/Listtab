import AppKit
import ApplicationServices

struct SwitchWindow {
    let pid: pid_t
    let windowID: CGWindowID
    let element: AXUIElement
    let appName: String
    let title: String
    let icon: NSImage?
    let minimized: Bool
}

enum Windows {
    /// Ventanas de TODOS los Spaces (escritorios, pantalla completa, minimizadas, apps ocultas),
    /// de la mas reciente a la mas antigua.
    /// Orden: MRU por ventana (Recency); las que nunca tuvieron foco, por z-order (primero las visibles).
    static func list() -> [SwitchWindow] {
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var z: [CGWindowID: Int] = [:]
        for (i, d) in onScreen.enumerated() {
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let num = d[kCGWindowNumber as String] as? UInt32 else { continue }
            z[num] = i
        }
        Recency.shared.seed(frontToBack: z.sorted { $0.value < $1.value }.map { $0.key })
        Recency.shared.touchFrontmost()   // la ventana actual siempre va primera

        // Todas las ventanas normales (capa 0) de cualquier Space, agrupadas por proceso.
        let everything = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var cgByPid: [pid_t: [CGWindowID]] = [:]
        for (i, d) in everything.enumerated() {
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let num = d[kCGWindowNumber as String] as? UInt32,
                  let pid = d[kCGWindowOwnerPID as String] as? Int32 else { continue }
            if z[num] == nil { z[num] = 100_000 + i }   // fuera de pantalla: despues de las visibles
            cgByPid[pid, default: []].append(num)
        }

        let me = ProcessInfo.processInfo.processIdentifier
        var all: [(z: Int, w: SwitchWindow)] = []

        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.processIdentifier != me && !app.isTerminated {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.2)
            var byID: [CGWindowID: AXUIElement] = [:]
            for w in (attr(axApp, kAXWindowsAttribute) as [AXUIElement]?) ?? [] {
                var wid: CGWindowID = 0
                _AXUIElementGetWindow(w, &wid)
                if wid != 0 { byID[wid] = w }
            }
            // Las de otros Spaces no salen en kAXWindows: se buscan por token remoto.
            let missing = (cgByPid[pid] ?? []).filter { byID[$0] == nil && livesInSomeSpace($0) }
            if !missing.isEmpty {
                for (wid, w) in RemoteWindows.shared.find(pid: pid, wids: Set(missing)) { byID[wid] = w }
            }
            for (wid, w) in byID {
                let sub: String? = attr(w, kAXSubroleAttribute)
                guard sub == kAXStandardWindowSubrole as String || sub == kAXDialogSubrole as String else { continue }
                let isMin: Bool = attr(w, kAXMinimizedAttribute) ?? false
                let appName = app.localizedName ?? "?"
                var title: String = attr(w, kAXTitleAttribute) ?? ""
                if title.isEmpty { title = appName }
                let sw = SwitchWindow(pid: pid, windowID: wid, element: w,
                                      appName: appName, title: title, icon: app.icon, minimized: isMin)
                all.append((isMin ? Int.max : (z[wid] ?? 200_000), sw))
            }
        }
        let rec = Recency.shared
        return all.sorted { a, b in
            switch (rec.rank(a.w.windowID), rec.rank(b.w.windowID)) {
            case let (x?, y?): return x < y          // ambas con historial: MRU
            case (_?, nil):    return true            // con historial antes que sin historial
            case (nil, _?):    return false
            case (nil, nil):   return a.z < b.z       // sin historial: z-order
            }
        }.map { $0.w }
    }

    /// Una ventana real vive en al menos un Space (o esta minimizada); las fantasma no.
    private static func livesInSomeSpace(_ wid: CGWindowID) -> Bool {
        guard let spaces = CGSCopySpacesForWindows(CGSMainConnectionID(), 7, [wid] as CFArray)?.takeRetainedValue() else { return false }
        return CFArrayGetCount(spaces) > 0
    }

    /// Cierra la ventana pulsando su boton de cerrar (como el circulo rojo). Si la app pide guardar,
    /// la ventana sigue ahi y el siguiente refresco de la lista la vuelve a mostrar.
    static func close(_ w: SwitchWindow) {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w.element, kAXCloseButtonAttribute as CFString, &ref) == .success,
              let ref else { return }
        AXUIElementPerformAction(ref as! AXUIElement, kAXPressAction as CFString)
    }

    static func focus(_ w: SwitchWindow) {
        Recency.shared.touch(w.windowID)   // registrar ya: el AXObserver puede tardar unos ms
        if w.minimized {
            AXUIElementSetAttributeValue(w.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        // Trae el proceso con ESA ventana al frente: si esta en otro Space (o en pantalla completa),
        // macOS salta a ese Space. Despues se la hace ventana clave y se levanta.
        var psn = ProcessSerialNumber()
        GetProcessForPID(w.pid, &psn)
        _SLPSSetFrontProcessWithOptions(&psn, w.windowID, 0x200)   // 0x200 = userGenerated
        makeKeyWindow(&psn, w.windowID)
        let axApp = AXUIElementCreateApplication(w.pid)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(w.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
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

    fileprivate static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success else { return nil }
        return ref as? T
    }
}

/// Encuentra las ventanas de otros Spaces probando ids internos de AXUIElement por token remoto.
/// Es costoso (hasta 1000 llamadas por app), asi que se cachea: lo hallado por id de ventana y lo
/// que no se encontro (para no volver a buscarlo en cada ⌘Tab).
final class RemoteWindows {
    static let shared = RemoteWindows()
    private var found: [CGWindowID: AXUIElement] = [:]
    private var notFound: Set<CGWindowID> = []

    func find(pid: pid_t, wids: Set<CGWindowID>) -> [CGWindowID: AXUIElement] {
        var result: [CGWindowID: AXUIElement] = [:]
        var pending = Set<CGWindowID>()
        for wid in wids {
            if let el = found[wid] { result[wid] = el } else if !notFound.contains(wid) { pending.insert(wid) }
        }
        guard !pending.isEmpty else { return result }

        var token = Data(count: 20)
        withUnsafeBytes(of: pid) { token.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: Int32(0)) { token.replaceSubrange(4..<8, with: $0) }
        withUnsafeBytes(of: Int32(0x636f636f)) { token.replaceSubrange(8..<12, with: $0) }   // "coco"
        for elementID: UInt64 in 0..<1000 where !pending.isEmpty {
            withUnsafeBytes(of: elementID) { token.replaceSubrange(12..<20, with: $0) }
            guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(el, 0.1)
            var wid: CGWindowID = 0
            _AXUIElementGetWindow(el, &wid)
            guard wid != 0, pending.contains(wid) else { continue }
            pending.remove(wid); found[wid] = el; result[wid] = el
        }
        notFound.formUnion(pending)
        return result
    }
}
