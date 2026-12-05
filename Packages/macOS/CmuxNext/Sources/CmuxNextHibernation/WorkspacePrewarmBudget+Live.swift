import Darwin
import Foundation
package import CmuxNextCompat

extension WorkspacePrewarmBudget {
    /// The warm-up's budget now: the system's `pressure`, Low Power Mode and the Mac's memory, then the app's own
    /// footprint and the thermal state (``limited(footprintBytes:physicalBytes:thermal:)``). One `task_info` read; a
    /// warm-up reads it once per intent, after the dwell.
    package static func live(pressure: MemoryPressureLevel, lowPower: Bool) -> WorkspacePrewarmBudget {
        let physical = ProcessInfo.processInfo.physicalMemory
        let heat: WorkspacePrewarmHeat = switch ProcessInfo.processInfo.thermalState {
        case .critical: .critical
        case .serious: .serious
        default: .nominal
        }
        return WorkspacePrewarmBudget(pressure: pressure, lowPower: lowPower, physicalBytes: physical)
            .limited(footprintBytes: footprint(), physicalBytes: physical, thermal: heat)
    }

    /// This process's `phys_footprint` (Activity Monitor's "Memory"); 0 when unknown (no brake).
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
