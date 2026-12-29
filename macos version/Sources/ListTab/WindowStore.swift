import AppKit
import ApplicationServices

/// Memoria de las ventanas de cada app, para que ⌘Tab NUNCA espere a otra app.
///
/// Preguntar por Accesibilidad es una llamada sincrona a la otra app: si esta colgada, en swap o
/// arrancando, no contesta. Por eso cada app tiene su propia cola en segundo plano; el hilo principal
/// solo lee lo ultimo que se supo y lo contrasta con el WindowServer, que siempre responde.
/// Todo el estado de esta clase se toca en el hilo principal.
final class WindowStore {
    static let shared = WindowStore()

    /// Aviso (hilo principal) de que cambio lo que se sabe de alguna app.
    var onChange: (() -> Void)?

    private var workers: [pid_t: AppWorker] = [:]
    private var known: [pid_t: [ScannedWindow]] = [:]
    var busy: Bool { workers.values.contains { $0.inFlight } }

    private init() {
        // Limite para TODAS las llamadas de Accesibilidad del proceso (de fabrica son ~6 s).
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
    }

    func worker(for pid: pid_t) -> AppWorker? {
        if let w = workers[pid] { return w }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return worker(for: app)
    }

    private func worker(for app: NSRunningApplication) -> AppWorker? {
        let pid = app.processIdentifier
        if let w = workers[pid] { return w }
        guard app.activationPolicy == .regular, !app.isTerminated,
              pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let w = AppWorker(app: app)
        workers[pid] = w
        return w
    }

    func forget(_ pid: pid_t) {
        workers[pid] = nil
        known[pid] = nil
        onChange?()
    }

    // MARK: - Actualizar (en segundo plano)

    func refreshAll() {
        let ids = ServerWindows.read().idsByPid
        for app in NSWorkspace.shared.runningApplications {
            if let w = worker(for: app) { refresh(w, ids: ids[w.pid] ?? []) }
        }
    }

    func refresh(_ pid: pid_t) {
        guard let w = worker(for: pid) else { return }
        refresh(w, ids: ServerWindows.read().idsByPid[pid] ?? [])
    }

    private func refresh(_ w: AppWorker, ids: [CGWindowID]) {
        // Una consulta a la vez por app: a una app colgada no se le acumulan preguntas.
        guard !w.inFlight else { w.again = true; return }
        w.inFlight = true
        w.queue.async {
            w.observeIfNeeded()
            let result = w.scan(ids)
            DispatchQueue.main.async { [self] in
                w.inFlight = false
                guard workers[w.pid] === w else { return }   // la app termino entretanto
                if let result {
                    w.failures = 0
                    known[w.pid] = result
                    onChange?()
                } else {
                    // No contesto: se conserva lo ultimo que se supo y se reintenta cada vez mas espaciado.
                    w.failures += 1
                    Log.write("sin respuesta: \(w.name) (intento \(w.failures))")
                    let wait = min(pow(2, Double(w.failures)), 30)
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak w] in
                        guard let self, let w, w.failures > 0 else { return }
                        self.refresh(w.pid)
                    }
                }
                if w.again { w.again = false; if result != nil { refresh(w.pid) } }
            }
        }
    }

    // MARK: - Leer (inmediato)

    /// Ventanas de TODOS los Spaces, de la mas reciente a la mas antigua, sin consultar a ninguna app.
    func snapshot() -> [SwitchWindow] {
        let server = ServerWindows.read()
        Recency.shared.seed(frontToBack: server.onScreen.map { $0.id })

        var all: [(z: Int, w: SwitchWindow)] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let w = worker(for: app) else { continue }
            func add(_ id: CGWindowID, _ element: AXUIElement?, _ title: String, minimized: Bool) {
                all.append((minimized ? Int.max : (server.z[id] ?? Int.max),
                            SwitchWindow(pid: w.pid, windowID: id, element: element, appName: w.name,
                                         title: title.isEmpty ? w.name : title, icon: w.icon, minimized: minimized)))
            }
            if let windows = known[w.pid] {
                for s in windows where server.z[s.id] != nil {
                    guard s.minimized || server.isOnScreen(s.id) || app.isHidden || ServerWindows.hasSpace(s.id) else { continue }
                    add(s.id, s.element, s.title, minimized: s.minimized)
                }
            } else {
                // Aun no ha contestado nunca (colgada o arrancando): lo que se ve de ella en pantalla.
                for o in server.onScreen where o.pid == w.pid && o.size.width >= 100 && o.size.height >= 60 {
                    add(o.id, nil, o.title, minimized: false)
                }
            }
        }

        // La ventana actual siempre va primera: la de delante de la app activa, segun el WindowServer.
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            let listed = Set(all.lazy.filter { $0.w.pid == front }.map { $0.w.windowID })
            if let current = server.onScreen.first(where: { listed.contains($0.id) }) { Recency.shared.touch(current.id) }
        }
        var rank: [CGWindowID: Int] = [:]
        for (i, id) in Recency.shared.order.enumerated() { rank[id] = i }
        return all.sorted { a, b in
            switch (rank[a.w.windowID], rank[b.w.windowID]) {
            case let (x?, y?): return x < y          // ambas con historial: MRU
            case (_?, nil):    return true            // con historial antes que sin historial
            case (nil, _?):    return false
            case (nil, nil):   return a.z < b.z       // sin historial: z-order
            }
        }.map { $0.w }
    }
}

struct ScannedWindow {
    let id: CGWindowID
    let element: AXUIElement
    let title: String
    let minimized: Bool
}

/// Lo que sabe el WindowServer. No depende de que las apps respondan.
struct ServerWindows {
    struct OnScreen { let id: CGWindowID; let pid: pid_t; let size: CGSize; let title: String }
    private(set) var onScreen: [OnScreen] = []             // frente -> fondo
    private(set) var z: [CGWindowID: Int] = [:]            // todas; las visibles primero
    private(set) var idsByPid: [pid_t: [CGWindowID]] = [:]

    func isOnScreen(_ id: CGWindowID) -> Bool { (z[id] ?? Int.max) < onScreen.count }

    static func read() -> ServerWindows {
        var s = ServerWindows()
        for d in windows(.optionOnScreenOnly) {
            let b = (d[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            s.z[d.id] = s.onScreen.count
            s.onScreen.append(OnScreen(id: d.id, pid: d.pid, size: b.size, title: d[kCGWindowName as String] as? String ?? ""))
        }
        for (i, d) in windows(.optionAll).enumerated() {
            if s.z[d.id] == nil { s.z[d.id] = 100_000 + i }
            s.idsByPid[d.pid, default: []].append(d.id)
        }
        return s
    }

    /// Una ventana real vive en al menos un Space; las fantasma, no.
    static func hasSpace(_ id: CGWindowID) -> Bool {
        guard let spaces = CGSCopySpacesForWindows(CGSMainConnectionID(), 7, [id] as CFArray)?.takeRetainedValue() else { return false }
        return CFArrayGetCount(spaces) > 0
    }

    private struct Info {
        let id: CGWindowID, pid: pid_t, raw: [String: Any]
        subscript(key: String) -> Any? { raw[key] }
    }

    private static func windows(_ option: CGWindowListOption) -> [Info] {
        let list = CGWindowListCopyWindowInfo([option, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let id = d[kCGWindowNumber as String] as? UInt32,
                  let pid = d[kCGWindowOwnerPID as String] as? Int32 else { return nil }
            return Info(id: id, pid: pid, raw: d)
        }
    }
}
