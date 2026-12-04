import Foundation
import Darwin

struct NetworkSpeedStats: Equatable {
    let uploadBytesPerSec: Double
    let downloadBytesPerSec: Double
    let totalUploadBytes: UInt64
    let totalDownloadBytes: UInt64
    let sampledAt: Date
    
    static let zero = NetworkSpeedStats(
        uploadBytesPerSec: 0,
        downloadBytesPerSec: 0,
        totalUploadBytes: 0,
        totalDownloadBytes: 0,
        sampledAt: Date()
    )
    
    /// 卡片内详细速率格式化，如 "12.4 KB/s" / "1.85 MB/s"
    static func formatDetailedRate(_ bytesPerSec: Double) -> String {
        let b = max(0, bytesPerSec)
        if b < 1024 {
            return String(format: "%.0f B/s", b)
        }
        let kb = b / 1024.0
        if kb < 1024 {
            if kb >= 100 {
                return String(format: "%.0f KB/s", kb)
            }
            return String(format: "%.1f KB/s", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024 {
            if mb >= 100 {
                return String(format: "%.0f MB/s", mb)
            }
            return String(format: "%.2f MB/s", mb)
        }
        let gb = mb / 1024.0
        return String(format: "%.2f GB/s", gb)
    }
    
    /// 菜单栏双行紧凑格式化，如 "0B", "12K", "1.8M"
    static func formatCompactRate(_ bytesPerSec: Double) -> String {
        let b = max(0, bytesPerSec)
        if b < 1024 {
            return String(format: "%.0fB", b)
        }
        let kb = b / 1024.0
        if kb < 1024 {
            if kb >= 10 {
                return String(format: "%.0fK", kb)
            }
            return String(format: "%.1fK", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024 {
            if mb >= 10 {
                return String(format: "%.0fM", mb)
            }
            return String(format: "%.1fM", mb)
        }
        let gb = mb / 1024.0
        return String(format: "%.1fG", gb)
    }
}

final class NetworkMonitorService: @unchecked Sendable {
    static let shared = NetworkMonitorService()
    
    private let lock = NSLock()
    private var prevSampleTime: Date? = nil
    private var prevInBytes: UInt64 = 0
    private var prevOutBytes: UInt64 = 0
    private var latestStats: NetworkSpeedStats = .zero
    
    func sample() -> NetworkSpeedStats {
        let now = Date()
        let (inBytes, outBytes) = readPhysicalInterfaceBytes64()
        
        lock.lock()
        defer { lock.unlock() }
        
        if let prevTime = prevSampleTime {
            let dt = now.timeIntervalSince(prevTime)
            if dt >= 0.3 {
                let dIn = inBytes >= prevInBytes ? Double(inBytes - prevInBytes) : 0
                let dOut = outBytes >= prevOutBytes ? Double(outBytes - prevOutBytes) : 0
                let dlRate = dIn / dt
                let ulRate = dOut / dt
                prevSampleTime = now
                prevInBytes = inBytes
                prevOutBytes = outBytes
                latestStats = NetworkSpeedStats(
                    uploadBytesPerSec: ulRate,
                    downloadBytesPerSec: dlRate,
                    totalUploadBytes: outBytes,
                    totalDownloadBytes: inBytes,
                    sampledAt: now
                )
            }
        } else {
            prevSampleTime = now
            prevInBytes = inBytes
            prevOutBytes = outBytes
            latestStats = NetworkSpeedStats(
                uploadBytesPerSec: 0,
                downloadBytesPerSec: 0,
                totalUploadBytes: outBytes,
                totalDownloadBytes: inBytes,
                sampledAt: now
            )
        }
        return latestStats
    }
    
    /// 使用 XNU sysctl NET_RT_IFLIST2 获取 64 位真实物理网卡 (en*) 累计收发字节，避免 32 位回绕与 VPN 虚拟网卡重复计数
    private func readPhysicalInterfaceBytes64() -> (inBytes: UInt64, outBytes: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len: size_t = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else {
            return (0, 0)
        }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else {
            return (0, 0)
        }
        
        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0
        let sdlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) ?? 8
        
        buf.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.load(fromByteOffset: offset, as: if_msghdr.self)
                let msgLen = Int(hdr.ifm_msglen)
                if msgLen <= 0 || offset + msgLen > len { break }
                
                if Int32(hdr.ifm_type) == RTM_IFINFO2,
                   offset + MemoryLayout<if_msghdr2>.size <= len {
                    let hdr2 = raw.load(fromByteOffset: offset, as: if_msghdr2.self)
                    let sdlOffset = offset + MemoryLayout<if_msghdr2>.size
                    if sdlOffset + MemoryLayout<sockaddr_dl>.size <= offset + msgLen {
                        let sdl = raw.load(fromByteOffset: sdlOffset, as: sockaddr_dl.self)
                        let nlen = Int(sdl.sdl_nlen)
                        if nlen > 0 && nlen <= 16,
                           sdlOffset + sdlDataOffset + nlen <= offset + msgLen,
                           let base = raw.baseAddress {
                            let namePtr = base.advanced(by: sdlOffset + sdlDataOffset).assumingMemoryBound(to: UInt8.self)
                            let name = String(bytes: UnsafeBufferPointer(start: namePtr, count: nlen), encoding: .utf8) ?? ""
                            let flags = hdr2.ifm_flags
                            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0 && name.hasPrefix("en") {
                                totalIn &+= hdr2.ifm_data.ifi_ibytes
                                totalOut &+= hdr2.ifm_data.ifi_obytes
                            }
                        }
                    }
                }
                offset += msgLen
            }
        }
        
        return (totalIn, totalOut)
    }
}
