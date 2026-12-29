import Foundation
import Darwin

/// Prioridad de ListTab en un Mac saturado. macOS no deja que una app de terceros se declare "del
/// sistema" (las bandas de memoria altas exigen un entitlement privado de Apple); esto es lo que si permite:
///  - hilo principal en clase de tiempo real, la misma de coreaudiod: despierta antes que cualquier
///    compilacion o navegador. No quema CPU: ListTab duerme casi siempre.
///  - actividad de latencia critica: sin App Nap ni temporizadores agrupados.
enum Priority {
    private static var activity: NSObjectProtocol?

    /// Llamar desde el hilo principal.
    static func raise() {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Cambio de ventanas con ⌘Tab")

        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ms = 1_000_000 * Double(tb.denom) / Double(tb.numer)
        var policy = thread_time_constraint_policy_data_t(
            period: 0, computation: UInt32(10 * ms), constraint: UInt32(30 * ms), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout.size(ofValue: policy) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()),
                                  thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        Log.write("prioridad: tiempo real \(result == KERN_SUCCESS ? "activo" : "rechazado (\(result))")")
    }
}
