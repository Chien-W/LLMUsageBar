import Foundation

final class InsecureSessionDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

struct LiveQuotaBucket {
    let bucketId: String
    let displayName: String
    let description: String
    let window: String
    let remainingFraction: Double
    let percentage: Int
    let isDisabled: Bool
    let resetTime: Date?
    let resetTimeRaw: String
    let localizedDescription: String
}

struct LiveQuotaGroup {
    let displayName: String
    let description: String
    let buckets: [LiveQuotaBucket]
}

struct LiveQuotaResult {
    let groups: [LiveQuotaGroup]
    let port: Int
    let csrfToken: String
    let userEmail: String?
    let userTier: String?
}

final class LocalIDEService {
    static let shared = LocalIDEService()
    
    private(set) var cachedUserEmail: String?
    private(set) var cachedUserTier: String?
    private var cachedScheme: String?
    private var cachedPort: Int?
    private var cachedCsrfToken: String?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config, delegate: InsecureSessionDelegate(), delegateQueue: nil)
    }()
    
    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    
    private let isoFormatterNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    
    func parseISODate(_ str: String) -> Date? {
        guard !str.isEmpty else { return nil }
        if let d = isoFormatter.date(from: str) { return d }
        if let d = isoFormatterNoFrac.date(from: str) { return d }
        return nil
    }
    
    func fetchQuota() async -> LiveQuotaResult? {
        // 1. 优先使用缓存的协议、端口和 CSRF Token（0ms 级直接网络请求）
        if let scheme = cachedScheme, let port = cachedPort, let token = cachedCsrfToken {
            if let result = await queryEndpoint(scheme: scheme, port: port, csrfToken: token) {
                return result
            }
            // 缓存失效，清空
            self.cachedScheme = nil
            self.cachedPort = nil
            self.cachedCsrfToken = nil
        }
        
        // 2. 发现本地语言服务（优先读取 Antigravity 2.35+ daemon JSON 发现文件，兼容旧版进程参数扫描）
        let servers = self.discoverLanguageServers()
        guard !servers.isEmpty else {
            return nil
        }
        
        // 3. 按优先级轮询已发现的监听端点
        for server in servers {
            for endpoint in server.endpoints {
                if let result = await queryEndpoint(scheme: endpoint.scheme, port: endpoint.port, csrfToken: server.csrfToken) {
                    self.cachedScheme = endpoint.scheme
                    self.cachedPort = endpoint.port
                    self.cachedCsrfToken = server.csrfToken
                    return result
                }
            }
        }
        
        return nil
    }
    
    private func queryEndpoint(scheme: String, port: Int, csrfToken: String) async -> LiveQuotaResult? {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") else {
            return nil
        }
        
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        req.httpBody = "{}".data(using: .utf8)
        
        do {
            let (data, response) = try await session.data(for: req)
            guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
                return nil
            }
            
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let resp = json["response"] as? [String: Any],
                  let groupsArr = resp["groups"] as? [[String: Any]] else {
                return nil
            }
            
            var groups: [LiveQuotaGroup] = []
            let now = Date()
            
            for g in groupsArr {
                let displayName = g["displayName"] as? String ?? ""
                let gDesc = g["description"] as? String ?? ""
                let bucketsArr = g["buckets"] as? [[String: Any]] ?? []
                
                var buckets: [LiveQuotaBucket] = []
                for b in bucketsArr {
                    let bucketId = b["bucketId"] as? String ?? ""
                    let bDisplayName = b["displayName"] as? String ?? ""
                    let bDesc = b["description"] as? String ?? ""
                    let window = b["window"] as? String ?? ""
                    let isDisabled = (b["disabled"] as? Bool) ?? false
                    let fraction = (b["remainingFraction"] as? NSNumber)?.doubleValue ?? 0.0
                    let pct = isDisabled ? 0 : max(0, min(100, Int(round(fraction * 100))))
                    let resetTimeRaw = b["resetTime"] as? String ?? ""
                    let resetDate = parseISODate(resetTimeRaw)
                    
                    let locDesc = formatLocalizedDescription(
                        groupDisplayName: displayName,
                        window: window,
                        pct: pct,
                        isDisabled: isDisabled,
                        resetDate: resetDate,
                        fallbackDesc: bDesc,
                        now: now
                    )
                    
                    buckets.append(LiveQuotaBucket(
                        bucketId: bucketId,
                        displayName: bDisplayName,
                        description: bDesc,
                        window: window,
                        remainingFraction: fraction,
                        percentage: pct,
                        isDisabled: isDisabled,
                        resetTime: resetDate,
                        resetTimeRaw: resetTimeRaw,
                        localizedDescription: locDesc
                    ))
                }
                
                groups.append(LiveQuotaGroup(displayName: displayName, description: gDesc, buckets: buckets))
            }
            
            let (uEmail, uTier) = await fetchUserInfo(scheme: scheme, port: port, csrfToken: csrfToken)
            self.cachedUserEmail = uEmail
            self.cachedUserTier = uTier
            return LiveQuotaResult(groups: groups, port: port, csrfToken: csrfToken, userEmail: uEmail, userTier: uTier)
        } catch {
            return nil
        }
    }
    
    private func fetchUserInfo(scheme: String, port: Int, csrfToken: String) async -> (String?, String?) {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/GetUserStatus") else {
            return (nil, nil)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        req.httpBody = "{}".data(using: .utf8)
        
        do {
            let (data, response) = try await session.data(for: req)
            guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else { return (nil, nil) }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let uStatus = json["userStatus"] as? [String: Any] else { return (nil, nil) }
            let email = uStatus["email"] as? String
            let tier = (uStatus["userTier"] as? [String: Any])?["name"] as? String
            return (email, tier)
        } catch {
            return (nil, nil)
        }
    }
    
    private func formatLocalizedDescription(
        groupDisplayName: String,
        window: String,
        pct: Int,
        isDisabled: Bool,
        resetDate: Date?,
        fallbackDesc: String,
        now: Date
    ) -> String {
        let gNameLower = groupDisplayName.lowercased()
        let isArgon = gNameLower.contains("argon")
        let isClaudeGroup = gNameLower.contains("claude") || gNameLower.contains("gpt") || gNameLower.contains("3p")
        let isWeekly = window.lowercased().contains("week")
        
        let hitWeekly = fallbackDesc.lowercased().contains("hit your weekly limit")
        let hit5h = fallbackDesc.lowercased().contains("hit your 5-hour limit")
        
        // 无 resetTime 时的兜底文案（例如 100% 未使用时官方不返回 resetTime 和 description）
        guard let resetDate = resetDate else {
            if isDisabled {
                return fallbackDesc.isEmpty ? "当前限额暂不适用。" : fallbackDesc
            }
            if !fallbackDesc.isEmpty {
                return fallbackDesc
            }
            if pct >= 100 {
                if isArgon {
                    return "Argon 周额度满额（100% 可用），开始使用后将开启刷新周期。"
                }
                return isWeekly
                    ? "周额度满额（100% 可用），开始使用后将开启刷新周期。"
                    : "5 小时限额满额（100% 可用），开始使用后将开启刷新周期。"
            }
            if pct <= 0 {
                return isWeekly ? "您已用尽周额度，正在等待周期刷新。" : "您已达到 5 小时限额，正在等待周期刷新。"
            }
            return isWeekly ? "已使用部分周额度，剩余 \(pct)%。" : "已使用部分 5 小时额度，剩余 \(pct)%。"
        }
        
        let diff = max(0, resetDate.timeIntervalSince(now))
        let days = Int(diff) / 86400
        let hours = (Int(diff) % 86400) / 3600
        let mins = (Int(diff) % 3600) / 60
        
        if isDisabled {
            // 当该限额被禁用（例如周额度用尽时，官方返回 disabled: true，表示5小时限额当前不适用）
            if hitWeekly {
                let timeStr = days > 0 ? "\(days) 天, \(hours) 小时" : "\(hours) 小时"
                return "You have hit your weekly limit, the 5-hour limit does not currently apply. Your weekly limit will fully refresh in \(timeStr)."
            }
            return fallbackDesc.isEmpty ? "当前限额暂不适用。" : fallbackDesc
        }
        
        if isArgon {
            let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时"
            if hitWeekly || pct <= 0 {
                return "您已用尽 Argon 周额度，将在 \(timeStr) 后完全刷新。支持的付费方案可使用 AI 积分。"
            } else if pct >= 100 {
                return "Argon 周额度满额（100% 可用），当前周期将在 \(timeStr) 后重置。"
            } else {
                return "您已使用部分 Argon 周额度，将在 \(timeStr) 后完全刷新。"
            }
        }
        
        if isClaudeGroup {
            if isWeekly {
                if hitWeekly || pct <= 0 {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时"
                    return "You have hit your weekly limit, it \(timeStr). If on a supported paid plan you can use AI credits in the interim or upgrade to a higher tier.后刷新"
                } else if hit5h {
                    return "You have hit your 5-hour limit, so the weekly limit does not currently apply. Your 5-hour limit will refresh in \(hours) 小时, \(mins) 分钟."
                } else if pct >= 100 {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "周额度满额（100% 可用），当前周期将在 \(timeStr) 后重置。"
                } else {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "您已使用部分周额度，将在 \(timeStr) 后完全刷新。"
                }
            } else {
                // Claude 5-hour
                if hit5h || pct <= 0 {
                    return "You have hit your 5-hour limit, it will refresh in \(hours) 小时, \(mins) 分钟. If on a supported paid plan, you can use AI credits in the interim."
                } else if pct >= 100 {
                    return "5 小时限额满额（100% 可用），当前周期将在 \(hours) 小时 \(mins) 分钟后重置。"
                } else {
                    return "您已使用部分 5 小时额度，将在 \(hours) 小时 \(mins) 分钟后完全刷新。"
                }
            }
        } else {
            // Gemini 模型
            if isWeekly {
                if pct <= 0 {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时"
                    return "您已用尽周额度，将在 \(timeStr) 后完全刷新。"
                } else if pct >= 100 {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "周额度满额（100% 可用），当前周期将在 \(timeStr) 后重置。"
                } else {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "您已使用部分周额度，将在 \(timeStr) 后完全刷新。"
                }
            } else {
                if pct <= 0 {
                    return "您已达到 5 小时限额，将在 \(hours) 小时 \(mins) 分钟后完全刷新。"
                } else if pct >= 100 {
                    return "5 小时限额满额（100% 可用），当前周期将在 \(hours) 小时 \(mins) 分钟后重置。"
                } else {
                    return "您已使用部分 5 小时额度，将在 \(hours) 小时 \(mins) 分钟后完全刷新。"
                }
            }
        }
    }
    
    private struct ServerEndpoint {
        let scheme: String
        let port: Int
    }
    
    private struct DiscoveredServer {
        let pid: Int
        let csrfToken: String
        let endpoints: [ServerEndpoint]
    }
    
    private func isProcessAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid_t(pid), 0) == 0 {
            return true
        }
        return errno == EPERM
    }
    
    /// 综合发现本地 Antigravity 语言服务：
    /// 1) 优先读取 ~/.gemini/antigravity/daemon/*.json（Antigravity 2.35+ 官方发现文件）
    /// 2) 兼容回退到进程命令行 --csrf_token 扫描（Antigravity 2.32 及旧版）
    private func discoverLanguageServers() -> [DiscoveredServer] {
        var results: [DiscoveredServer] = []
        
        // 1. 读取 ~/.gemini/antigravity/daemon/*.json
        let daemonDir = URL(fileURLWithPath: "\(NSHomeDirectory())/.gemini/antigravity/daemon", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(
            at: daemonDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let jsonFiles = files
                .filter { $0.pathExtension.lowercased() == "json" }
                .sorted { a, b in
                    let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return da > db
                }
            
            for file in jsonFiles {
                guard let data = try? Data(contentsOf: file),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let token = obj["csrfToken"] as? String, !token.isEmpty else {
                    continue
                }
                let pid = (obj["pid"] as? NSNumber)?.intValue ?? 0
                guard isProcessAlive(pid) else { continue }
                
                var endpoints: [ServerEndpoint] = []
                if let httpsPort = (obj["httpsPort"] as? NSNumber)?.intValue, httpsPort > 0 {
                    endpoints.append(ServerEndpoint(scheme: "https", port: httpsPort))
                }
                if let httpPort = (obj["httpPort"] as? NSNumber)?.intValue, httpPort > 0 {
                    endpoints.append(ServerEndpoint(scheme: "http", port: httpPort))
                }
                if endpoints.isEmpty {
                    let ports = findPorts(for: pid)
                    endpoints = ports.map { ServerEndpoint(scheme: "https", port: $0) }
                }
                if !endpoints.isEmpty {
                    results.append(DiscoveredServer(pid: pid, csrfToken: token, endpoints: endpoints))
                }
            }
        }
        
        // 2. 回退：扫描旧版进程参数中的 --csrf_token
        if results.isEmpty, let legacy = discoverFromProcessArgs() {
            results.append(legacy)
        }
        
        return results
    }
    
    // 安全、非阻塞、无死锁的旧版进程发现（兼容 Antigravity <= 2.32）
    private func discoverFromProcessArgs() -> DiscoveredServer? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "ps -axo pid,command | grep language_server | grep -v grep"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        
        do {
            try proc.run()
            // 关键：必须先读取管道数据，释放缓冲区，再等待进程退出，彻底防止死锁！
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            
            guard let output = String(data: data, encoding: .utf8), !output.isEmpty else { return nil }
            
            for line in output.components(separatedBy: "\n") {
                if line.contains("language_server") && line.contains("--csrf_token") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    let components = trimmed.components(separatedBy: .whitespaces)
                    guard let first = components.first, let pid = Int(first) else { continue }
                    
                    guard let csrfRange = line.range(of: "--csrf_token") else { continue }
                    let sub = String(line[csrfRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    let tokenParts = sub.components(separatedBy: .whitespaces)
                    guard let token = tokenParts.first, !token.isEmpty else { continue }
                    
                    let ports = findPorts(for: pid)
                    let finalPorts = ports.isEmpty ? [52589, 52590, 52591] : ports
                    return DiscoveredServer(
                        pid: pid,
                        csrfToken: token,
                        endpoints: finalPorts.map { ServerEndpoint(scheme: "https", port: $0) }
                    )
                }
            }
        } catch {
            return nil
        }
        
        return nil
    }
    
    private func findPorts(for pid: Int) -> [Int] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-Pan", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        
        do {
            try proc.run()
            // 关键：先读出数据再等待退出
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            
            guard let output = String(data: data, encoding: .utf8) else { return [] }
            
            var ports: [Int] = []
            for line in output.components(separatedBy: "\n") {
                if let range = line.range(of: "127.0.0.1:") {
                    let sub = String(line[range.upperBound...])
                    let portStr = sub.prefix(while: { $0.isNumber })
                    if let port = Int(portStr), !ports.contains(port) {
                        ports.append(port)
                    }
                }
            }
            return ports
        } catch {
            return []
        }
    }
}
