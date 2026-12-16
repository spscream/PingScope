#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

func socketClose(_ fd: Int32) {
    #if canImport(Darwin)
    Darwin.close(fd)
    #elseif canImport(Glibc)
    Glibc.close(fd)
    #endif
}

#if canImport(Glibc) && !canImport(Darwin)
var sockTypeDatagram: Int32 { Int32(SOCK_DGRAM.rawValue) }

func openDatagramSocket(family: Int32, protocolNumber proto: Int32) -> Int32 {
    socket(family, Int32(SOCK_DGRAM.rawValue), proto)
}

func openStreamSocket(family: Int32) -> Int32 {
    socket(family, Int32(SOCK_STREAM.rawValue), 0)
}
#else
var sockTypeDatagram: Int32 { SOCK_DGRAM }

func openDatagramSocket(family: Int32, protocolNumber proto: Int32) -> Int32 {
    socket(family, SOCK_DGRAM, proto)
}

func openStreamSocket(family: Int32) -> Int32 {
    socket(family, SOCK_STREAM, 0)
}
#endif

func icmpProtocol(ipv6: Bool) -> Int32 {
    #if canImport(Glibc) && !canImport(Darwin)
    return Int32(ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
    #else
    return ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP
    #endif
}

func ipProtocolLevel(ipv6: Bool) -> Int32 {
    #if canImport(Glibc) && !canImport(Darwin)
    return Int32(ipv6 ? IPPROTO_IPV6 : IPPROTO_IP)
    #else
    return ipv6 ? IPPROTO_IPV6 : IPPROTO_IP
    #endif
}

#if canImport(Glibc) && !canImport(Darwin)
func setsockoptIgnoreSIGPipe(_ fd: Int32) {}
#else
func setsockoptIgnoreSIGPipe(_ fd: Int32) {
    var noSignal: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
}
#endif

#if canImport(Glibc) && !canImport(Darwin)
func configureICMPv6Checksum(_ fd: Int32) {}
#else
func configureICMPv6Checksum(_ fd: Int32) {
    var offset: Int32 = 2
    _ = setsockopt(fd, IPPROTO_IPV6, IPV6_CHECKSUM, &offset, socklen_t(MemoryLayout.size(ofValue: offset)))
}
#endif

/// `0` при успехе, иначе `-1` и выставлен `errno`.
func setIPv6HopLimit(_ fd: Int32, hop: Int) -> Int32 {
    var hops = Int32(min(hop, 255))
    #if canImport(Glibc) && !canImport(Darwin)
    return setsockopt(fd, Int32(IPPROTO_IPV6), Int32(IPV6_UNICAST_HOPS), &hops, socklen_t(MemoryLayout.size(ofValue: hops)))
    #else
    return setsockopt(fd, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &hops, socklen_t(MemoryLayout.size(ofValue: hops)))
    #endif
}

/// Linux принимает `unsigned char` для `IP_TTL`, Darwin — `int` (иначе `EINVAL`).
/// `0` при успехе, иначе `-1` и выставлен `errno`.
func setIPv4TTL(_ fd: Int32, hop: Int) -> Int32 {
    #if canImport(Glibc) && !canImport(Darwin)
    var ttl = UInt8(min(hop, 255))
    return setsockopt(fd, Int32(IPPROTO_IP), Int32(IP_TTL), &ttl, socklen_t(MemoryLayout.size(ofValue: ttl)))
    #else
    var ttl = Int32(min(hop, 255))
    return setsockopt(fd, IPPROTO_IP, IP_TTL, &ttl, socklen_t(MemoryLayout.size(ofValue: ttl)))
    #endif
}