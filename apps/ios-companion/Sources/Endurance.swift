import Foundation
import UIKit

/// Battery, thermal and memory figures for the Diagnostics screen.
final class Endurance {
    private let started = Date()

    func snapshotSummary() -> String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let up = Int(Date().timeIntervalSince(started))
        let battery = UIDevice.current.batteryLevel
        return "up=\(up / 60)m\(up % 60)s battery=\(Self.pct(battery)) (\(Self.batteryState())) thermal=\(Self.thermal()) mem=\(Self.footprintMB())MB"
    }

    private static func pct(_ level: Float) -> String { level < 0 ? "?" : "\(Int((level * 100).rounded()))%" }

    private static func batteryState() -> String {
        switch UIDevice.current.batteryState {
        case .charging: return "charging"
        case .full: return "full"
        case .unplugged: return "unplugged"
        default: return "unknown"
        }
    }

    private static func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "?"
        }
    }

    /// The app's physical memory footprint, the figure iOS terminates on.
    private static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}
