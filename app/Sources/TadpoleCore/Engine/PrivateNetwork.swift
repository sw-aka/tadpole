import Darwin
import Foundation

/// The networks a shared Mac may be reached through. A public address is never one of them.
enum PrivateNetwork {
    enum Kind: Equatable { case tailscale, meshnet, mesh, local }

    /// One address of this Mac.
    struct Interface: Equatable, Sendable { var name: String; var address: String }

    /// nil for anything that is not a plain address in one of the allowed ranges.
    /// `mesh`: Tailscale and Meshnet use the same IPv4 range, so the address alone does not tell which.
    static func kind(_ address: String) -> Kind? {
        var four = in_addr(), six = in6_addr()
        if inet_pton(AF_INET, address, &four) == 1 {
            let value = UInt32(bigEndian: four.s_addr)
            // Others read a number with a zero in front as octal, which is another address.
            guard address == [24, 16, 8, 0].map({ String(value >> $0 & 0xFF) }).joined(separator: ".") else { return nil }
            func isIn(_ a: UInt32, _ b: UInt32, _ bits: UInt32) -> Bool { value >> (32 - bits) == (a << 24 | b << 16) >> (32 - bits) }
            if isIn(100, 64, 10) { return .mesh }
            return isIn(10, 0, 8) || isIn(172, 16, 12) || isIn(192, 168, 16) ? .local : nil
        }
        guard inet_pton(AF_INET6, address, &six) == 1 else { return nil }
        let prefix = withUnsafeBytes(of: &six) { Array($0.prefix(6)) }
        if prefix == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] { return .tailscale }
        return prefix == [0xFD, 0x74, 0x65, 0x6C, 0x69, 0x6F] ? .meshnet : nil
    }

    /// What to share on, best first. The mesh range only counts on a tunnel: a mobile carrier may use it too,
    /// and there strangers have the addresses next to ours.
    static func shared(_ interfaces: [Interface], withLocal: Bool) -> [Engines.SharedAddress] {
        var tunnels: [String: Engines.SharedAddress.Network] = [:]
        for interface in interfaces where interface.name.hasPrefix("utun") {
            switch kind(interface.address) {
            case .tailscale: tunnels[interface.name] = .tailscale
            case .meshnet: tunnels[interface.name] = .meshnet
            default: break
            }
        }
        var found: [Engines.SharedAddress] = []
        for interface in interfaces {
            let network: Engines.SharedAddress.Network
            switch kind(interface.address) {
            // Tailscale always gives out an IPv6 address too, Meshnet does not.
            case .mesh where interface.name.hasPrefix("utun"): network = tunnels[interface.name] ?? .meshnet
            case .tailscale where interface.name.hasPrefix("utun"): network = .tailscale
            case .meshnet where interface.name.hasPrefix("utun"): network = .meshnet
            case .local where withLocal && interface.name.hasPrefix("en"): network = .local
            default: continue
            }
            if !found.contains(where: { $0.address == interface.address }) { found.append(.init(address: interface.address, network: network)) }
        }
        func rank(_ address: Engines.SharedAddress) -> Int { address.network == .local ? 2 : address.address.contains(":") ? 1 : 0 }
        return found.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    static func interfaces() -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { item in
            guard let item = item?.pointee, let address = item.ifa_addr, item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { return nil }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return Interface(name: String(cString: item.ifa_name), address: String(cString: text))
        }
    }

    /// Whether another program already listens there.
    static func isTaken(_ address: String, port: Int) -> Bool {
        var hints = addrinfo(), info: UnsafeMutablePointer<addrinfo>?
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(address, String(port), &hints, &info) == 0, let first = info?.pointee else { return false }
        defer { freeaddrinfo(info) }
        let fd = socket(first.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Connections that have just ended do not count.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        return bind(fd, first.ai_addr, first.ai_addrlen) != 0 && errno == EADDRINUSE
    }
}
