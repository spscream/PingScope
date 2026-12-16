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

func setIPv6HopLimit(_ fd: Int32, hop: Int) {
    var hops = Int32(hop)
    #if canImport(Glibc) && !canImport(Darwin)
    _ = setsockopt(fd, Int32(IPPROTO_IPV6), Int32(IPV6_UNICAST_HOPS), &hops, socklen_t(MemoryLayout.size(ofValue: hops)))
    #else
    _ = setsockopt(fd, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &hops, socklen_t(MemoryLayout.size(ofValue: hops)))
    #endif
}

func setIPv4TTL(_ fd: Int32, hop: Int) {
    var ttl = UInt8(min(hop, 255))
    #if canImport(Glibc) && !canImport(Darwin)
    _ = setsockopt(fd, Int32(IPPROTO_IP), Int32(IP_TTL), &ttl, socklen_t(MemoryLayout.size(ofValue: ttl)))
    #else
    _ = setsockopt(fd, IPPROTO_IP, IP_TTL, &ttl, socklen_t(MemoryLayout.size(ofValue: ttl)))
    #endif
}