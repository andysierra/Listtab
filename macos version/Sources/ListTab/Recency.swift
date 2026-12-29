import AppKit
import ApplicationServices

/// MRU por VENTANA (no por app). El z-order de macOS no sirve: al activar una app sube TODAS sus
/// ventanas juntas, asi que "iTerm(yazi)" arrastraria a "iTerm(docker)" por encima de Chrome.
/// Aqui solo cuenta la ventana que de verdad tuvo el foco, via notificaciones de Accesibilidad.
final class Recency {
    static let shared = Recency()

    private(set) var order: [CGWindowID] = []          // [0] = la mas reciente
    private var settle: [pid_t: DispatchWorkItem] = [:]
    private let me = ProcessInfo.processInfo.processIdentifier

    func touch(_ id: CGWindowID) {
        guard id != 0 else { return }
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
        if order.count > 300 { order.removeLast(order.count - 300) }
    }

    /// Primera vez (o tras un reinicio): arranca con el z-order actual, frente -> fondo.
    func seed(frontToBack ids: [CGWindowID]) {
        guard order.isEmpty else { return }
        order = Array(ids.prefix(300))
    }

    /// Pregunta a la app cual es su ventana con foco, sin esperar la respuesta. Si contesta tarde y ya
    /// no es la app activa, se descarta.
    private func touchFocusedWindow(of pid: pid_t) {
        guard let w = WindowStore.shared.worker(for: pid) else { return }
        w.queue.async {
            guard let id = w.focusedWindow() else { return }
            DispatchQueue.main.async { [self] in if isFrontmost(pid) { touch(id) } }
        }
    }

    private func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// El foco se anota cuando se ASIENTA, no al primer aviso: al reactivar una app macOS enfoca un
    /// instante la ventana que tenia antes (p. ej. iTerm(docker)) y justo despues la que se pidio.
    /// Si anotaramos el primer aviso, esa ventana intermedia se colaria como "reciente".
    func focusSignal(pid: pid_t) {
        settle[pid]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settle[pid] = nil
            if self.isFrontmost(pid) { self.touchFocusedWindow(of: pid) }
            WindowStore.shared.refresh(pid)
        }
        settle[pid] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: - Seguimiento del foco

    func start() {
        WindowStore.shared.refreshAll()   // tambien suscribe los avisos de cada app
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { WindowStore.shared.refresh(app.processIdentifier) }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                WindowStore.shared.forget(app.processIdentifier)
            }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != me { focusSignal(pid: app.processIdentifier) }
        }
    }
}
