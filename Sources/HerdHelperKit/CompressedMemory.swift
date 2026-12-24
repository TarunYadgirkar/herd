import Darwin

// phys_footprint counts memory the compressor has squeezed or swapped to disk, so an app can read 15 GB while using
// well under 1 GB of RAM. TASK_VM_INFO splits that part out; a task name port is enough to read it, for our own
// user's processes and, in the root helper, for everyone else's.
public enum CompressedMemory {
    // Small processes can't hide much in the compressor, so they skip the extra kernel calls each tick.
    public static let minimumFootprint: UInt64 = 32 << 20

    public static func bytes(of pid: pid_t, footprint: UInt64) -> UInt64? {
        footprint >= minimumFootprint ? bytes(of: pid) : nil
    }

    public static func bytes(of pid: pid_t) -> UInt64? {
        var port: mach_port_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(port, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        // A virtual machine's compressed pages can exceed its own footprint, so the part counted as elsewhere stops at what
        // the footprint holds beyond the anonymous memory still resident.
        let resident = min(info.internal, info.phys_footprint)
        return min(info.compressed, info.phys_footprint - resident)
    }
}
