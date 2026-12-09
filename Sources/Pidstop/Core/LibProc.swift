import Darwin
import Foundation

/// A TCP port a process is listening on.
struct ListenPort: Hashable, Sendable {
    enum Scope: Sendable { case loopback, any, specific }
    let port: UInt16
    let scope: Scope
}

/// Thin Swift wrappers around Darwin's `libproc` + `sysctl`.
/// Everything here works without root for processes owned by the current user.
enum LibProc {
    // MARK: Process list

    static func allPids() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
        let count = pids.withUnsafeMutableBytes { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count)))
    }

    static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let r = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return r == size ? info : nil
    }

    static func name(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        let r = proc_name(pid, &buf, UInt32(buf.count))
        guard r > 0 else { return "" }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func executablePath(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let r = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard r > 0 else { return "" }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func currentDirectory(_ pid: pid_t) -> String? {
        var vpi = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let r = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, size)
        guard r == size else { return nil }
        return withUnsafeBytes(of: &vpi.pvi_cdir.vip_path) { raw -> String in
            guard let base = raw.baseAddress else { return "" }
            return String(cString: base.assumingMemoryBound(to: CChar.self))
        }
    }

    enum OutputTarget: Equatable {
        case file(String)        // stdout/stderr redirected into a file → readable
        case terminal(String)    // a tty: the output only exists in that terminal window
        case none                // /dev/null, a pipe or a socket
    }

    /// Where a process writes its stdout (or stderr, if stdout isn't a file).
    static func output(_ pid: pid_t) -> OutputTarget {
        var terminal: String?
        for fd in [Int32(1), 2] {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw -> String in
                guard let base = raw.baseAddress else { return "" }
                return String(cString: base.assumingMemoryBound(to: CChar.self))
            }
            let type = mode_t(info.pvip.vip_vi.vi_stat.vst_mode) & S_IFMT
            if type == S_IFREG, !path.isEmpty { return .file(path) }
            if type == S_IFCHR, path.hasPrefix("/dev/tty") { terminal = path }
        }
        return terminal.map { .terminal($0) } ?? .none
    }

    static func taskInfo(_ pid: pid_t) -> proc_taskinfo? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let r = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        return r == size ? info : nil
    }

    /// Converts `pti_total_user/system` (Mach ticks on Apple Silicon) to nanoseconds.
    static let ticksToNanos: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        guard tb.denom != 0 else { return 1 }
        return Double(tb.numer) / Double(tb.denom)
    }()

    // MARK: Sockets

    static func listeningPorts(_ pid: pid_t) -> [ListenPort] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let got = fds.withUnsafeMutableBytes { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
        }
        guard got > 0 else { return [] }

        var result: [ListenPort] = []
        for fd in fds.prefix(Int(got) / stride) where Int(fd.proc_fdtype) == Int(PROX_FDTYPE_SOCKET) {
            var si = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            let r = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &si, size)
            guard r == size else { continue }
            guard Int(si.psi.soi_kind) == Int(SOCKINFO_TCP) else { continue }
            let tcp = si.psi.soi_proto.pri_tcp
            guard Int(tcp.tcpsi_state) == Int(TSI_S_LISTEN) else { continue }
            let ini = tcp.tcpsi_ini
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            guard port > 0 else { continue }
            result.append(ListenPort(port: port, scope: scope(of: ini)))
        }
        return result
    }

    private static func scope(of ini: in_sockinfo) -> ListenPort.Scope {
        if Int(ini.insi_vflag) & Int(INI_IPV6) != 0 {
            var a6 = ini.insi_laddr.ina_6
            let bytes = withUnsafeBytes(of: &a6) { Array($0) }
            if bytes.allSatisfy({ $0 == 0 }) { return .any }
            if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes.last == 1 { return .loopback }
            // v4-mapped loopback ::ffff:127.x.x.x
            if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127 {
                return .loopback
            }
            return .specific
        }
        let addr = UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr)
        if addr == 0 { return .any }
        if addr >> 24 == 127 { return .loopback }
        return .specific
    }

    // MARK: argv / environment

    static let argMax: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &value, &size, nil, 0) == 0, value > 0 else { return 1 << 20 }
        return Int(value)
    }()

    /// Kernel "apple" strings that follow the environment in KERN_PROCARGS2.
    private static let appleKeys: Set<String> = [
        "executable_path", "ptr_munge", "main_stack", "executable_file", "dyld_file",
        "executable_cdhash", "executable_boothash", "arm64e_abi", "th_port", "stack_guard",
        "malloc_entropy", "dyld_flags", "has_sec_transition", "apple_platform", "pfz",
    ]

    /// Reads argv (and optionally the environment) of a process via KERN_PROCARGS2.
    /// `buffer` is reused between calls to avoid allocating ARG_MAX bytes per process.
    static func arguments(_ pid: pid_t, includeEnvironment: Bool, buffer: inout [UInt8]) -> (argv: [String], env: [String: String])? {
        if buffer.count < argMax { buffer = [UInt8](repeating: 0, count: argMax) }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        let r = buffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, 3, raw.baseAddress, &size, nil, 0)
        }
        guard r == 0, size > MemoryLayout<Int32>.size else { return nil }

        return buffer.withUnsafeBytes { raw -> (argv: [String], env: [String: String])? in
            let bytes = raw.bindMemory(to: UInt8.self)
            let argc = Int(raw.load(as: Int32.self))
            var i = MemoryLayout<Int32>.size
            // Skip exec path, then the NUL padding.
            while i < size && bytes[i] != 0 { i += 1 }
            while i < size && bytes[i] == 0 { i += 1 }

            var argv: [String] = []
            argv.reserveCapacity(argc)
            var start = i
            while i < size && argv.count < argc {
                if bytes[i] == 0 {
                    argv.append(String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<i]), as: UTF8.self))
                    start = i + 1
                }
                i += 1
            }

            var env: [String: String] = [:]
            if includeEnvironment {
                start = i
                while i < size {
                    if bytes[i] == 0 {
                        if i == start { break }
                        let s = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<i]), as: UTF8.self)
                        if let eq = s.firstIndex(of: "=") {
                            let key = String(s[..<eq])
                            if !appleKeys.contains(key) {
                                env[key] = String(s[s.index(after: eq)...])
                            }
                        }
                        start = i + 1
                    }
                    i += 1
                }
            }
            return (argv, env)
        }
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
