import ApplicationServices
import CoreGraphics

// APIs privadas que usa AltTab (lwouis/alt-tab-macos, src/macos/api-wrappers/).

/// Id de CGWindow de un AXUIElement de ventana.
@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Activa/desactiva un atajo simbolico del sistema. 1 = ⌘Tab, 2 = ⌘⇧Tab.
/// OJO: el efecto PERSISTE aunque la app muera -> siempre restaurar al salir.
@_silgen_name("CGSSetSymbolicHotKeyEnabled") @discardableResult
func CGSSetSymbolicHotKeyEnabled(_ hotKey: Int, _ isEnabled: Bool) -> CGError

func setNativeCommandTabEnabled(_ enabled: Bool) {
    CGSSetSymbolicHotKeyEnabled(1, enabled)
    CGSSetSymbolicHotKeyEnabled(2, enabled)
}

// --- Ventanas de otros Spaces (escritorios y pantalla completa) ---

/// AXUIElement a partir de un token remoto (pid + id interno). El atributo kAXWindows solo devuelve
/// las ventanas del Space actual; con esto se encuentran las de los demas Spaces (tecnica de AltTab).
@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> Int32

/// Spaces en los que vive cada ventana. mask 7 = todos. Vacio = ventana fantasma (sin Space).
@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> Unmanaged<CFArray>?

/// Trae al frente un proceso y una ventana concreta, cambiando de Space si hace falta.
@_silgen_name("_SLPSSetFrontProcessWithOptions") @discardableResult
func _SLPSSetFrontProcessWithOptions(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID, _ mode: UInt32) -> CGError

@_silgen_name("SLPSPostEventRecordTo") @discardableResult
func SLPSPostEventRecordTo(_ psn: inout ProcessSerialNumber, _ bytes: inout UInt8) -> CGError

@_silgen_name("GetProcessForPID") @discardableResult
func GetProcessForPID(_ pid: pid_t, _ psn: inout ProcessSerialNumber) -> OSStatus
