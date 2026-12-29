import AppKit
import ServiceManagement

let args = CommandLine.arguments

// --restore-native: red de seguridad si la app murio con el ⌘Tab nativo apagado.
if args.contains("--restore-native") {
    setNativeCommandTabEnabled(true)
    print("⌘Tab nativo restaurado")
    exit(0)
}

// --login-on / --login-off: abrir (o no) al iniciar sesion, sin pasar por el menu.
if args.contains("--login-on") || args.contains("--login-off") {
    do {
        if args.contains("--login-on") { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        print("inicio de sesion: \(SMAppService.mainApp.status == .enabled ? "activado" : "desactivado")")
    } catch { print("error: \(error.localizedDescription)"); exit(1) }
    exit(0)
}

// --selftest-close: cierra de verdad ventanas de TextEdit con el mismo codigo de ListTab.
// Prepara antes 2 documentos:  osascript -e 'tell application "TextEdit" to make new document' (x2)
if args.contains("--selftest-close") {
    guard AXIsProcessTrusted() else { print("Sin permiso de Accesibilidad"); exit(1) }
    func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    let editPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").first?.processIdentifier
    func edits() -> [SwitchWindow] { Windows.freshList().filter { $0.pid == editPID } }
    let before = edits()
    guard before.count >= 2 else { print("hacen falta 2 ventanas de TextEdit (hay \(before.count))"); exit(2) }
    Windows.close(before[0]); pump(1.0)
    let afterOne = edits().count
    print("cerrar ventana: \(before.count) -> \(afterOne)  \(afterOne == before.count - 1 ? "OK" : "FALLA")")
    NSRunningApplication(processIdentifier: before[0].pid)?.terminate(); pump(2.0)
    let afterQuit = edits().count
    print("cerrar app:     \(afterOne) -> \(afterQuit)  \(afterQuit == 0 ? "OK" : "FALLA")")
    exit(afterOne == before.count - 1 && afterQuit == 0 ? 0 : 1)
}

// --selftest: reproduce el bug del MRU con ventanas reales usando el MISMO camino de ListTab
// (Windows.focus). Requiere 2 ventanas de iTerm con titulo "yazi…" y una de Google Chrome.
// Secuencia: B -> Chrome -> A  =>  el orden debe quedar A, Chrome, B (no A, B, Chrome).
if args.contains("--selftest") {
    guard AXIsProcessTrusted() else { print("Sin permiso de Accesibilidad"); exit(1) }
    func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    Recency.shared.start(); pump(0.5)
    let l = Windows.freshList()
    let yazis = l.filter { $0.appName == "iTerm2" && $0.title.hasPrefix("yazi") }
    guard yazis.count >= 2, let c = l.first(where: { $0.appName == "Google Chrome" }) else {
        print("faltan ventanas (2 de iTerm 'yazi…' y 1 de Chrome)"); exit(2)
    }
    let a = yazis[0], b = yazis[1]
    for w in [b, c, a] { Windows.focus(w); pump(1.5) }
    let r = Windows.freshList().prefix(3).map { $0.windowID }
    print("esperado: A=\(a.windowID) Chrome=\(c.windowID) B=\(b.windowID)")
    print("obtenido: \(Array(r))")
    let ok = r == [a.windowID, c.windowID, b.windowID]
    print(ok ? "OK" : "FALLA")
    exit(ok ? 0 : 1)
}

// --track[=N]: sigue el foco N segundos (def. 8) y luego imprime el orden MRU. Para probar el seguimiento.
if let t = args.first(where: { $0.hasPrefix("--track") }) {
    guard AXIsProcessTrusted() else { print("Sin permiso de Accesibilidad"); exit(1) }
    let secs = Double(t.split(separator: "=").last ?? "") ?? 8
    Recency.shared.start()
    RunLoop.main.run(until: Date().addingTimeInterval(secs))
    for (i, w) in Windows.freshList().enumerated() { print("\(i)\t\(w.appName)\t\(w.title)") }
    exit(0)
}

// --list: imprime las ventanas que veria el switcher (prueba sin teclado).
if args.contains("--list") {
    guard AXIsProcessTrusted() else { print("Sin permiso de Accesibilidad"); exit(1) }
    for (i, w) in Windows.freshList().enumerated() {
        print("\(i)\t\(w.appName)\t\(w.title)\(w.minimized ? "\t[minimizada]" : "")")
    }
    exit(0)
}

// --bench: cuanto tarda la lista que se arma al pulsar ⌘Tab (sin consultar a las apps).
if args.contains("--bench") {
    guard AXIsProcessTrusted() else { print("Sin permiso de Accesibilidad"); exit(1) }
    Priority.raise()
    let n = Windows.freshList().count
    let ms = (0..<50).map { _ -> Double in
        let t = DispatchTime.now().uptimeNanoseconds; _ = Windows.list(); usleep(10_000 / 2)
        return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 - 5
    }.sorted()
    print(String(format: "%d ventanas  mediana %.1f ms  max %.1f ms", n, ms[25], ms[49]))
    exit(0)
}

// --focus=TEXTO: salta a la primera ventana cuyo titulo contiene TEXTO (prueba de cambio de Space).
if let f = args.first(where: { $0.hasPrefix("--focus=") }) {
    guard AXIsProcessTrusted() else { print("Sin permiso de Accesibilidad"); exit(1) }
    let q = String(f.dropFirst("--focus=".count))
    guard let w = Windows.freshList().first(where: { $0.title.contains(q) }) else { print("no hay ventana con '\(q)'"); exit(2) }
    Windows.focus(w); RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    print("frente: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
