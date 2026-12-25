import Darwin
import Foundation
import Network

/// Snapshot of the device's active network path and Dual-SIM cellular data bearer state.
public struct CellularLinkSnapshot: Equatable, Sendable {
    public var isSatisfied: Bool
    public var isPrimaryCellular: Bool
    public var isPrimaryWiFi: Bool
    public var isCellularBearerActive: Bool
    public var activeCellularInterfaces: [String]
    public var isExpensive: Bool
    public var isConstrained: Bool

    /// True when Wi-Fi is the primary route while a cellular data bearer (`pdp_ip*`) is also live
    /// (the common Wi-Fi + Cellular coexistence state where iOS still runs background cell-tower
    /// positioning and `cl2.apple.com` / `gs-loc` verification over cellular).
    public var isWiFiAndCellularCoexisting: Bool {
        isPrimaryWiFi && isCellularBearerActive
    }

    public init(
        isSatisfied: Bool = false,
        isPrimaryCellular: Bool = false,
        isPrimaryWiFi: Bool = false,
        isCellularBearerActive: Bool = false,
        activeCellularInterfaces: [String] = [],
        isExpensive: Bool = false,
        isConstrained: Bool = false
    ) {
        self.isSatisfied = isSatisfied
        self.isPrimaryCellular = isPrimaryCellular
        self.isPrimaryWiFi = isPrimaryWiFi
        self.isCellularBearerActive = isCellularBearerActive
        self.activeCellularInterfaces = activeCellularInterfaces
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

/// Dual-SIM cellular bearer and network-handover monitor built solely on `Network` (`NWPathMonitor`)
/// and POSIX `getifaddrs()` without importing or linking deprecated `CoreTelephony`.
///
/// Intersecting `NWPath.availableInterfaces` (type `.cellular`) with active, non-link-local
/// `pdp_ip*` interfaces from `getifaddrs()` accurately detects live cellular data bearers on
/// Dual-SIM iPhones (even when Wi-Fi is the primary interface) while avoiding VoLTE/IMS-only
/// false positives when Cellular Data is turned OFF.
public final class CellularStateMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.reloc.cellular-state", qos: .utility)
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var isStarted = false
    private var generation: UInt64 = 0
    private var hasDeliveredInitialSnapshot = false
    private var _currentSnapshot = CellularLinkSnapshot()
    private var _onUpdate: (@Sendable (CellularLinkSnapshot) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var onUpdate: (@Sendable (CellularLinkSnapshot) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onUpdate
        }
        set {
            lock.lock()
            _onUpdate = newValue
            lock.unlock()
        }
    }

    public var currentSnapshot: CellularLinkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _currentSnapshot
    }

    public func start() {
        lock.lock()
        if isStarted {
            lock.unlock()
            return
        }
        isStarted = true
        generation &+= 1
        let activeGeneration = generation
        hasDeliveredInitialSnapshot = false
        let newMonitor = NWPathMonitor()
        monitor = newMonitor
        lock.unlock()

        newMonitor.pathUpdateHandler = { [weak self] path in
            self?.processPath(path, generation: activeGeneration)
        }
        newMonitor.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        isStarted = false
        generation &+= 1
        let oldMonitor = monitor
        monitor = nil
        lock.unlock()

        oldMonitor?.pathUpdateHandler = nil
        oldMonitor?.cancel()
    }

    public func refreshNow() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeMonitor = self.isStarted ? self.monitor : nil
            let activeGeneration = self.generation
            self.lock.unlock()
            guard let activeMonitor else { return }
            self.processPath(activeMonitor.currentPath, generation: activeGeneration)
        }
    }

    private func processPath(_ path: NWPath, generation expectedGeneration: UInt64) {
        let snapshot = Self.makeSnapshot(from: path)

        lock.lock()
        guard isStarted, generation == expectedGeneration else {
            lock.unlock()
            return
        }
        let shouldDeliver = !hasDeliveredInitialSnapshot || snapshot != _currentSnapshot
        _currentSnapshot = snapshot
        hasDeliveredInitialSnapshot = true
        let callback = shouldDeliver ? _onUpdate : nil
        lock.unlock()

        callback?(snapshot)
    }

    private static func makeSnapshot(from path: NWPath) -> CellularLinkSnapshot {
        let pathCellularNames = Set(
            path.availableInterfaces
                .filter { $0.type == .cellular }
                .map(\.name)
        )
        let usesCellular = path.usesInterfaceType(.cellular)
        let upPdpInterfaces = activeCellularPdpInterfaces()
        let resolved = resolveCellularInterfaces(
            pathCellularNames: pathCellularNames,
            usesCellular: usesCellular,
            upPdpInterfaces: upPdpInterfaces
        )

        return CellularLinkSnapshot(
            isSatisfied: path.status == .satisfied,
            isPrimaryCellular: usesCellular,
            isPrimaryWiFi: path.usesInterfaceType(.wifi),
            isCellularBearerActive: resolved.active,
            activeCellularInterfaces: resolved.interfaces,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }

    /// Resolves active cellular data interfaces while avoiding VoLTE/IMS-only `pdp_ip*` false positives
    /// when Cellular Data is disabled (in which case `NWPath.availableInterfaces` excludes `.cellular`).
    internal static func resolveCellularInterfaces(
        pathCellularNames: Set<String>,
        usesCellular: Bool,
        upPdpInterfaces: Set<String>
    ) -> (active: Bool, interfaces: [String]) {
        if !pathCellularNames.isEmpty {
            let intersection = pathCellularNames.intersection(upPdpInterfaces)
            let resolved = intersection.isEmpty ? pathCellularNames : intersection
            return (true, resolved.sorted())
        } else if usesCellular {
            return (true, upPdpInterfaces.sorted())
        } else {
            return (false, [])
        }
    }

    /// Enumerates live `pdp_ip*` cellular interfaces that are UP, RUNNING, non-loopback,
    /// and carry a valid non-link-local IPv4 or IPv6 address.
    internal static func activeCellularPdpInterfaces() -> Set<String> {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(firstAddr) }

        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        var result = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let entry = cursor {
            let ifa = entry.pointee
            cursor = ifa.ifa_next

            let flags = ifa.ifa_flags
            guard (flags & requiredFlags) == requiredFlags,
                  (flags & UInt32(IFF_LOOPBACK)) == 0,
                  let namePtr = ifa.ifa_name,
                  let addrPtr = ifa.ifa_addr else {
                continue
            }

            let name = String(cString: namePtr)
            guard name.hasPrefix("pdp_ip") else { continue }

            let family = Int32(addrPtr.pointee.sa_family)
            if family == AF_INET {
                let sin = UnsafeRawPointer(addrPtr).loadUnaligned(as: sockaddr_in.self)
                if isValidNonLinkLocalIPv4(networkOrderAddress: sin.sin_addr.s_addr) {
                    result.insert(name)
                }
            } else if family == AF_INET6 {
                let sin6 = UnsafeRawPointer(addrPtr).loadUnaligned(as: sockaddr_in6.self)
                if isValidNonLinkLocalIPv6(sin6.sin6_addr) {
                    result.insert(name)
                }
            }
        }

        return result
    }

    internal static func isValidNonLinkLocalIPv4(networkOrderAddress: UInt32) -> Bool {
        let hostOrder = UInt32(bigEndian: networkOrderAddress)
        let firstOctet = (hostOrder >> 24) & 0xFF
        let secondOctet = (hostOrder >> 16) & 0xFF
        // Reject unspecified/this-network (0.0.0.0/8), loopback (127.0.0.0/8),
        // IPv4 link-local (169.254.0.0/16), and multicast/reserved/broadcast (224.0.0.0/4+).
        if firstOctet == 0 || firstOctet == 127 || firstOctet >= 224 { return false }
        if firstOctet == 169 && secondOctet == 254 { return false }
        return true
    }

    internal static func isValidNonLinkLocalIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        return withUnsafeBytes(of: &copy) { raw -> Bool in
            guard raw.count == 16 else { return false }
            // Reject unspecified (::)
            if raw.allSatisfy({ $0 == 0 }) { return false }
            // Reject loopback (::1)
            if raw[0..<15].allSatisfy({ $0 == 0 }) && raw[15] == 1 { return false }
            // Reject link-local (fe80::/10)
            if raw[0] == 0xFE && (raw[1] & 0xC0) == 0x80 { return false }
            // Reject multicast (ff00::/8)
            if raw[0] == 0xFF { return false }
            return true
        }
    }
}
