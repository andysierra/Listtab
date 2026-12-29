import AppKit

/// Estado del switcher. Todo ocurre en el hilo principal.
final class Switcher {
    let model = ListModel()
    private lazy var panel = SwitcherPanel(model: model)
    var panelFrame: NSRect { panel.frame }

    init() {
        model.onClose = { [weak self] index, quitApp in self?.close(at: index, quitApp: quitApp) }
        model.onPick = { [weak self] index in self?.pick(index) }
        WindowStore.shared.onChange = { [weak self] in self?.merge() }
    }

    /// Deja listos en memoria la lista y el panel, para que el Mac no los mande a swap entre usos.
    func keepWarm() {
        guard !active else { return }
        model.items = Windows.list()
        panel.layout(count: model.items.count)
    }

    /// Ventanas cerradas desde la lista hace un instante: no reaparecen hasta releer el estado real.
    private var closing: Set<CGWindowID> = []
    private var isDemo = false
    private(set) var active = false
    private var showWork: DispatchWorkItem?
    private var releaseWatch: Timer?

    /// Se llama al pulsar ⌘Tab / ⌘⇧Tab estando inactivo.
    func begin(reverse: Bool, demo: [SwitchWindow]? = nil, select: Int? = nil) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let wins = demo ?? Windows.list()
        guard !wins.isEmpty else { return }
        model.items = wins
        model.selected = select ?? (wins.count > 1 ? (reverse ? wins.count - 1 : 1) : 0)
        active = true
        isDemo = demo != nil
        closing = []
        Log.write("lista en \((DispatchTime.now().uptimeNanoseconds - t0) / 1000) µs")
        Log.write("begin sel=\(model.selected) :: " + wins.prefix(5).map { "\($0.windowID)[\($0.appName):\($0.title)]" }.joined(separator: " | "))
        Keyboard.shared.setActive(true)
        // Panel con retardo: un ⌘Tab rapido cambia de ventana sin parpadeo.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            self.panel.show(count: self.model.items.count)
            Log.write("panel a los \((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000) ms")
        }
        showWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        if !isDemo { WindowStore.shared.refreshAll() }   // lo que cambie entra por merge()

        // Red de seguridad: si el evento "soltar ⌘" se pierde (toque muy rapido, evento sintetico),
        // el panel quedaria abierto para siempre. Se consulta el estado real del teclado.
        if demo == nil {   // en --demo no hay ⌘ pulsada: el vigilante cerraria el panel al instante
            releaseWatch = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
                if !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) { self?.commit() }
            }
        }
    }

    func step(_ delta: Int) {
        guard active, !model.items.isEmpty else { return }
        let n = model.items.count
        model.selected = ((model.selected + delta) % n + n) % n
    }

    func commit() {
        guard active else { return }
        let target = model.items.indices.contains(model.selected) ? model.items[model.selected] : nil
        Log.write("commit -> \(target.map { "\($0.windowID)[\($0.appName):\($0.title)]" } ?? "nil")")
        end()
        if let target { Windows.focus(target) }
    }

    /// Clic en una fila: seleccionarla y saltar a esa ventana (como soltar ⌘ sobre ella).
    func pick(_ index: Int) {
        guard active, model.items.indices.contains(index) else { return }
        model.selected = index
        commit()
    }

    func cancel() { end() }

    func closeSelected(quitApp: Bool) { close(at: model.selected, quitApp: quitApp) }

    /// Cierra la ventana de la fila `index` (o toda su app). La fila desaparece de inmediato y, un
    /// instante despues, se relee el estado real: si la app no la dejo cerrar (¿guardar cambios?), reaparece.
    func close(at index: Int, quitApp: Bool) {
        guard active, model.items.indices.contains(index) else { return }
        let target = model.items[index]
        let keepID = model.items.indices.contains(model.selected) ? model.items[model.selected].windowID : nil
        Log.write("close \(quitApp ? "app" : "window") \(target.windowID)[\(target.appName):\(target.title)]")

        if quitApp {
            NSRunningApplication(processIdentifier: target.pid)?.terminate()
            closing.formUnion(model.items.filter { $0.pid == target.pid }.map { $0.windowID })
            model.items.removeAll { $0.pid == target.pid }
        } else {
            Windows.close(target)
            closing.insert(target.windowID)
            model.items.remove(at: index)
        }
        reselect(keeping: keepID, fallback: index)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.active else { return }
            self.closing = []
            WindowStore.shared.refresh(target.pid)
        }
    }

    /// Mete en la lista abierta lo que acaba de cambiar, sin reordenar lo que el usuario ya esta viendo.
    private func merge() {
        guard active, !isDemo else { return }
        let fresh = Windows.list().filter { !closing.contains($0.windowID) }
        let byID = Dictionary(fresh.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        var items = model.items.compactMap { byID[$0.windowID] }
        var present = Set(items.map { $0.windowID })
        for (i, w) in fresh.enumerated() where present.insert(w.windowID).inserted {
            let before = i > 0 ? items.firstIndex { $0.windowID == fresh[i - 1].windowID } : nil
            items.insert(w, at: before.map { $0 + 1 } ?? 0)
        }
        let same = items.count == model.items.count && zip(items, model.items).allSatisfy {
            $0.windowID == $1.windowID && $0.title == $1.title && $0.minimized == $1.minimized
        }
        let keepID = model.items.indices.contains(model.selected) ? model.items[model.selected].windowID : nil
        let resized = items.count != model.items.count
        model.items = items   // aunque se vean igual: los elementos de Accesibilidad pueden ser nuevos
        if !same { reselect(keeping: keepID, fallback: model.selected, resize: resized) }
    }

    private func reselect(keeping id: CGWindowID?, fallback: Int, resize: Bool = true) {
        guard !model.items.isEmpty else { cancel(); return }
        if let id, let i = model.items.firstIndex(where: { $0.windowID == id }) { model.selected = i }
        else { model.selected = min(max(fallback, 0), model.items.count - 1) }
        if resize, panel.isVisible { panel.show(count: model.items.count) }   // reajusta alto y tamano de fila
    }

    private func end() {
        active = false
        releaseWatch?.invalidate(); releaseWatch = nil
        showWork?.cancel()
        panel.hide()
        Keyboard.shared.setActive(false)
    }
}
