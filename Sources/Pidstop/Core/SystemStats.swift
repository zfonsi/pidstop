import Darwin
import Foundation
import IOKit

// Machine-wide load: CPU per core, GPU, memory and network — all public APIs, no root needed.

enum CoreKind: Sendable {
    case performance, efficiency, unknown
}

struct CoreLoad: Sendable {
    var user: Double      // 0…1, includes nice
    var system: Double
    var total: Double { min(1, user + system) }
}

struct MemoryStats: Sendable {
    var total: UInt64 = 0
    var app: UInt64 = 0
    var wired: UInt64 = 0
    var compressed: UInt64 = 0
    var swapUsed: UInt64 = 0
    /// kern.memorystatus_vm_pressure_level: 1 normal, 2 warn, 4 critical
    var pressure: Int = 1

    /// Same definition as Activity Monitor's "Memory Used".
    var used: UInt64 { app + wired + compressed }
    var fraction: Double { total > 0 ? min(1, Double(used) / Double(total)) : 0 }
}

struct SystemSample: Sendable {
    var date = Date()
    var cores: [CoreLoad] = []
    var gpu: Double?             // nil when the GPU does not report utilization
    var gpuMemory: UInt64?
    var memory = MemoryStats()
    var netIn: Double = 0        // bytes per second
    var netOut: Double = 0
    var load: [Double] = [0, 0, 0]

    var cpu: Double { cores.isEmpty ? 0 : cores.map(\.total).reduce(0, +) / Double(cores.count) }
    var cpuUser: Double { cores.isEmpty ? 0 : cores.map(\.user).reduce(0, +) / Double(cores.count) }
    var cpuSystem: Double { cores.isEmpty ? 0 : cores.map(\.system).reduce(0, +) / Double(cores.count) }
}

/// Static facts about the machine, read once.
struct SystemInfo: Sendable {
    let chip: String
    let coreKinds: [CoreKind]    // index = logical CPU
    let gpuCores: Int?
    let memory: UInt64
    let bootTime: Date?

    static let current = SystemInfo.read()

    /// "P3", "E1" — or "K4" on machines without performance levels.
    func coreLabel(_ index: Int) -> String {
        let kind = index < coreKinds.count ? coreKinds[index] : .unknown
        let number = coreKinds.prefix(index + 1).filter { $0 == kind }.count
        switch kind {
        case .performance: return "P\(number)"
        case .efficiency: return "E\(number)"
        case .unknown: return "C\(index + 1)"
        }
    }

    var performanceCores: Int { coreKinds.filter { $0 == .performance }.count }
    var efficiencyCores: Int { coreKinds.filter { $0 == .efficiency }.count }

    private static func read() -> SystemInfo {
        let ncpu = max(1, sysctlInt("hw.logicalcpu") ?? ProcessInfo.processInfo.activeProcessorCount)
        var bootTime: Date?
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 {
            bootTime = Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000)
        }
        return SystemInfo(chip: sysctlString("machdep.cpu.brand_string") ?? "Mac",
                          coreKinds: readCoreKinds(count: ncpu),
                          gpuCores: GPU.coreCount(),
                          memory: UInt64(sysctlInt("hw.memsize") ?? 0),
                          bootTime: bootTime)
    }

    /// Apple Silicon publishes the cluster type of every CPU in the device tree; the
    /// perflevel counts are the fallback (efficiency cores come first there).
    private static func readCoreKinds(count: Int) -> [CoreKind] {
        var kinds = [CoreKind](repeating: .unknown, count: count)
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        if cpus != 0 {
            defer { IOObjectRelease(cpus) }
            var iter: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iter) == KERN_SUCCESS {
                defer { IOObjectRelease(iter) }
                while case let child = IOIteratorNext(iter), child != 0 {
                    defer { IOObjectRelease(child) }
                    guard let id = property(child, "logical-cpu-id") as? NSNumber, id.intValue < count,
                          let type = property(child, "cluster-type") as? Data, let first = type.first else { continue }
                    kinds[id.intValue] = first == UInt8(ascii: "E") ? .efficiency : .performance
                }
            }
        }
        if kinds.contains(.unknown), let p = sysctlInt("hw.perflevel0.logicalcpu"), let e = sysctlInt("hw.perflevel1.logicalcpu"),
           p + e == count {
            kinds = Array(repeating: .efficiency, count: e) + Array(repeating: .performance, count: p)
        }
        return kinds
    }
}

/// Samples the machine; call `sample()` about once a second from a single queue.
final class SystemSampler {
    private let host = mach_host_self()
    private var lastTicks: [[UInt32]] = []
    private var lastNet: [String: (UInt32, UInt32)] = [:]
    private var lastDate = Date()
    private var gpu = GPU()

    init() {
        lastTicks = readTicks()
        _ = readNetwork()
        lastDate = Date()
    }

    func sample() -> SystemSample {
        let now = Date()
        let elapsed = max(0.05, now.timeIntervalSince(lastDate))
        lastDate = now

        var s = SystemSample(date: now)
        let ticks = readTicks()
        if ticks.count == lastTicks.count {
            s.cores = zip(ticks, lastTicks).map { cur, old in
                // counters are 32-bit and wrap — wrapping subtraction keeps deltas right
                let user = Double(cur[Int(CPU_STATE_USER)] &- old[Int(CPU_STATE_USER)])
                    + Double(cur[Int(CPU_STATE_NICE)] &- old[Int(CPU_STATE_NICE)])
                let system = Double(cur[Int(CPU_STATE_SYSTEM)] &- old[Int(CPU_STATE_SYSTEM)])
                let idle = Double(cur[Int(CPU_STATE_IDLE)] &- old[Int(CPU_STATE_IDLE)])
                let total = user + system + idle
                return total > 0 ? CoreLoad(user: user / total, system: system / total) : CoreLoad(user: 0, system: 0)
            }
        } else {
            s.cores = ticks.map { _ in CoreLoad(user: 0, system: 0) }
        }
        lastTicks = ticks

        (s.gpu, s.gpuMemory) = gpu.utilization()
        s.memory = readMemory()
        let (rx, tx) = readNetwork()
        s.netIn = Double(rx) / elapsed
        s.netOut = Double(tx) / elapsed
        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 { s.load = load }
        return s
    }

    private func readTicks() -> [[UInt32]] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let states = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { cpu in
            (0..<states).map { UInt32(bitPattern: info[cpu * states + $0]) }
        }
    }

    private func readMemory() -> MemoryStats {
        var m = MemoryStats(total: UInt64(sysctlInt("hw.memsize") ?? 0))
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        if kr == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            let anon = UInt64(stats.internal_page_count), purgeable = UInt64(stats.purgeable_count)
            m.app = (anon > purgeable ? anon - purgeable : 0) * page
            m.wired = UInt64(stats.wire_count) * page
            m.compressed = UInt64(stats.compressor_page_count) * page
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { m.swapUsed = swap.xsu_used }
        m.pressure = sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1
        return m
    }

    /// Bytes received / sent on physical interfaces (en*) since the last call.
    private func readNetwork() -> (UInt64, UInt64) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return (0, 0) }
        defer { freeifaddrs(ifaddr) }
        var rx: UInt64 = 0, tx: UInt64 = 0
        var seen: [String: (UInt32, UInt32)] = [:]
        var cursor = ifaddr
        while let ifa = cursor?.pointee {
            defer { cursor = ifa.ifa_next }
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }   // utun/VPN traffic also shows up on en*
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            seen[name] = (d.ifi_ibytes, d.ifi_obytes)
            if let old = lastNet[name] {
                rx += UInt64(d.ifi_ibytes &- old.0)
                tx += UInt64(d.ifi_obytes &- old.1)
            }
        }
        lastNet = seen
        return (rx, tx)
    }
}

/// Fixed-size ring of the most recent samples.
struct SystemHistory {
    let capacity: Int
    private(set) var samples: [SystemSample] = []

    init(capacity: Int) { self.capacity = capacity }

    var latest: SystemSample? { samples.last }

    mutating func append(_ s: SystemSample) {
        samples.append(s)
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
    }

    func series(_ value: (SystemSample) -> Double) -> [Double] { samples.map(value) }

    func core(_ index: Int) -> [Double] {
        samples.map { index < $0.cores.count ? $0.cores[index].total : 0 }
    }
}

// MARK: - GPU (IOAccelerator "PerformanceStatistics")

private struct GPU {
    private var service: io_registry_entry_t = 0
    private var searched = false

    mutating func utilization() -> (Double?, UInt64?) {
        if !searched {
            searched = true
            service = Self.findService()
        }
        guard service != 0, let stats = Self.stats(service) else { return (nil, nil) }
        let value = (stats["Device Utilization %"] ?? stats["GPU Activity(%)"]) as? NSNumber
        let memory = (stats["In use system memory"] as? NSNumber)?.uint64Value
        return (value.map { min(1, max(0, $0.doubleValue / 100)) }, memory)
    }

    static func coreCount() -> Int? {
        let s = findService()
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        return (property(s, "gpu-core-count") as? NSNumber)?.intValue
    }

    private static func findService() -> io_registry_entry_t {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iter) }
        var found: io_registry_entry_t = 0
        while case let s = IOIteratorNext(iter), s != 0 {
            if found == 0, stats(s) != nil { found = s } else { IOObjectRelease(s) }
        }
        return found
    }

    private static func stats(_ s: io_registry_entry_t) -> [String: Any]? {
        property(s, "PerformanceStatistics") as? [String: Any]
    }
}

// MARK: - Helpers

private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func sysctlInt(_ name: String) -> Int? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    // 32-bit values only fill the low half
    return size == 4 ? Int(Int32(truncatingIfNeeded: value)) : Int(value)
}

private func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    return String(cString: buffer)
}
