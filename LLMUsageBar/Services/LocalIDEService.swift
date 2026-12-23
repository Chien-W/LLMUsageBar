import Foundation
import CommonCrypto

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
    var sourceLabel: String = "IDE 实时直连"
    var t3DisplayName: String? = nil
    var t3ProfilePath: String? = nil
}

private struct T3AntigravityProfile {
    let instanceId: String
    let displayName: String
    let profilePath: String
    let cachedEmail: String?
    let customEnv: [String: String]
}

final class LocalIDEService: @unchecked Sendable {
    static let shared = LocalIDEService()
    
    private(set) var cachedUserEmail: String?
    private(set) var cachedUserTier: String?
    private var cachedScheme: String?
    private var cachedPort: Int?
    private var cachedCsrfToken: String?
    private let profileEmailCacheKey = "kLLM_T3ProfileEmailMap_V1"
    
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 6
        return URLSession(configuration: config, delegate: InsecureSessionDelegate(), delegateQueue: nil)
    }()
    
    private lazy var probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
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
    
    /// 兼容旧调用：返回主桌面 IDE（或任意可用 Antigravity 实例）的最新配额
    func fetchQuota() async -> LiveQuotaResult? {
        if let desktop = await fetchDesktopIDEQuota() {
            return desktop
        }
        let all = await fetchAllQuotas()
        return all.first
    }
    
    /// 并发拉取所有本机 Antigravity 账号配额：
    /// 1) 桌面端 Antigravity IDE (~/.gemini/antigravity/daemon/*.json & 旧版进程回退)
    /// 2) T3 Code 正在运行的 antigravity acp 子进程 (直连其本地 gRPC/HTTP 端口，零启动开销)
    /// 3) T3 Code 已配置但当前空闲的 Antigravity 实例 (~/.t3/userdata/settings.json -> 按需轻量 ACP 探针)
    func fetchAllQuotas() async -> [LiveQuotaResult] {
        var collected: [LiveQuotaResult] = []
        var queriedProfiles = Set<String>()
        var emailToIndex: [String: Int] = [:]
        
        // 1. 桌面 IDE（优先使用缓存端点或 daemon JSON）
        if let ideRes = await fetchDesktopIDEQuota(),
           let email = ideRes.userEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !email.isEmpty {
            collected.append(ideRes)
            emailToIndex[email.lowercased()] = 0
        }
        
        // 2. 扫描已运行的 T3 antigravity acp 进程（直接查询，不重复启动）
        let t3Profiles = discoverT3AntigravityProfiles()
        let profileDisplayByPath = Dictionary(
            uniqueKeysWithValues: t3Profiles.map { (canonicalPath($0.profilePath), $0.displayName) }
        )
        
        let runningACPs = discoverRunningACPServers()
        for server in runningACPs {
            let normPath = server.profilePath.map { canonicalPath($0) }
            let t3Name = normPath.flatMap { profileDisplayByPath[$0] }
            for endpoint in server.endpoints {
                if var res = await queryEndpoint(scheme: endpoint.scheme, port: endpoint.port, csrfToken: endpoint.csrfToken) {
                    res.t3ProfilePath = normPath
                    res.t3DisplayName = t3Name
                    res.sourceLabel = t3Name.map { "T3 · \($0)" } ?? "T3 ACP 直连"
                    if (res.userEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let p = normPath,
                       let fallbackEmail = loadCachedEmail(forProfilePath: p) {
                        res = LiveQuotaResult(
                            groups: res.groups,
                            port: res.port,
                            csrfToken: res.csrfToken,
                            userEmail: fallbackEmail,
                            userTier: res.userTier,
                            sourceLabel: res.sourceLabel,
                            t3DisplayName: res.t3DisplayName,
                            t3ProfilePath: res.t3ProfilePath
                        )
                    }
                    guard let resolvedEmail = res.userEmail, !resolvedEmail.isEmpty else {
                        continue
                    }
                    if let p = normPath {
                        queriedProfiles.insert(p)
                        saveCachedEmail(resolvedEmail, forProfilePath: p)
                    }
                    mergeQuotaResult(res, into: &collected, emailToIndex: &emailToIndex)
                    break
                }
            }
        }
        
        // 3. 补全未在运行中的 T3 Code Antigravity 账号（例如 agy副号 / 空闲中的 agy主号）
        var profilesToProbe: [T3AntigravityProfile] = []
        for prof in t3Profiles {
            let normPath = canonicalPath(prof.profilePath)
            if queriedProfiles.contains(normPath) {
                continue
            }
            // 若已知该 profile 的邮箱且步骤 1 (桌面 IDE) 刚拉取了同一邮箱的实时数据，则直接复用并合并标签，避免重复拉起子进程
            if let knownEmail = prof.cachedEmail?.lowercased(),
               let existingIdx = emailToIndex[knownEmail] {
                var merged = collected[existingIdx]
                merged.t3ProfilePath = normPath
                merged.t3DisplayName = prof.displayName
                if merged.sourceLabel.contains("IDE") {
                    merged.sourceLabel = "IDE + \(prof.displayName)"
                } else {
                    merged.sourceLabel = "T3 · \(prof.displayName)"
                }
                collected[existingIdx] = merged
                queriedProfiles.insert(normPath)
                continue
            }
            profilesToProbe.append(prof)
        }
        
        if !profilesToProbe.isEmpty, let agyExecutable = findT3AntigravityExecutable() {
            let probedResults = await withTaskGroup(of: LiveQuotaResult?.self, returning: [LiveQuotaResult].self) { group in
                for prof in profilesToProbe {
                    group.addTask {
                        return await self.probeT3ACPQuota(
                            executablePath: agyExecutable,
                            profile: prof
                        )
                    }
                }
                var out: [LiveQuotaResult] = []
                for await item in group {
                    if let item = item {
                        out.append(item)
                    }
                }
                return out
            }
            
            for res in probedResults {
                if let p = res.t3ProfilePath, let e = res.userEmail, !e.isEmpty {
                    saveCachedEmail(e, forProfilePath: p)
                }
                mergeQuotaResult(res, into: &collected, emailToIndex: &emailToIndex)
            }
        }
        
        if let first = collected.first {
            self.cachedUserEmail = first.userEmail
            self.cachedUserTier = first.userTier
        }
        return collected
    }
    
    private func mergeQuotaResult(
        _ incoming: LiveQuotaResult,
        into collected: inout [LiveQuotaResult],
        emailToIndex: inout [String: Int]
    ) {
        if let email = incoming.userEmail?.lowercased(), !email.isEmpty,
           let idx = emailToIndex[email] {
            var existing = collected[idx]
            if existing.t3DisplayName == nil, let t3Name = incoming.t3DisplayName {
                existing.t3DisplayName = t3Name
            }
            if existing.t3ProfilePath == nil, let p = incoming.t3ProfilePath {
                existing.t3ProfilePath = p
            }
            if existing.sourceLabel.contains("IDE"), let t3Name = existing.t3DisplayName {
                existing.sourceLabel = "IDE + \(t3Name)"
            }
            // 若新结果分组更全则替换组数据
            if incoming.groups.count > existing.groups.count {
                collected[idx] = LiveQuotaResult(
                    groups: incoming.groups,
                    port: incoming.port,
                    csrfToken: incoming.csrfToken,
                    userEmail: incoming.userEmail ?? existing.userEmail,
                    userTier: incoming.userTier ?? existing.userTier,
                    sourceLabel: existing.sourceLabel,
                    t3DisplayName: existing.t3DisplayName,
                    t3ProfilePath: existing.t3ProfilePath
                )
            } else {
                collected[idx] = existing
            }
            return
        }
        
        let newIdx = collected.count
        collected.append(incoming)
        if let email = incoming.userEmail?.lowercased(), !email.isEmpty {
            emailToIndex[email] = newIdx
        }
    }
    
    private func fetchDesktopIDEQuota() async -> LiveQuotaResult? {
        // 1. 优先使用缓存的协议、端口和 CSRF Token（0ms 级直接网络请求）
        if let scheme = cachedScheme, let port = cachedPort, let token = cachedCsrfToken {
            if var result = await queryEndpoint(scheme: scheme, port: port, csrfToken: token),
               !(result.userEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.sourceLabel = "IDE 实时直连"
                return result
            }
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
                if var result = await queryEndpoint(scheme: endpoint.scheme, port: endpoint.port, csrfToken: server.csrfToken),
                   !(result.userEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.cachedScheme = endpoint.scheme
                    self.cachedPort = endpoint.port
                    self.cachedCsrfToken = server.csrfToken
                    result.sourceLabel = "IDE 实时直连"
                    return result
                }
            }
        }
        
        return nil
    }
    
    private func queryEndpoint(scheme: String, port: Int, csrfToken: String, useProbeSession: Bool = false) async -> LiveQuotaResult? {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") else {
            return nil
        }
        
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !csrfToken.isEmpty {
            req.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        }
        req.httpBody = "{}".data(using: .utf8)
        let activeSession = useProbeSession ? probeSession : session
        
        do {
            let (data, response) = try await activeSession.data(for: req)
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
            
            var (uEmail, uTier) = await fetchUserInfo(scheme: scheme, port: port, csrfToken: csrfToken, useProbeSession: useProbeSession)
            if (uEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !useProbeSession {
                (uEmail, uTier) = await fetchUserInfo(scheme: scheme, port: port, csrfToken: csrfToken, useProbeSession: true)
            }
            return LiveQuotaResult(groups: groups, port: port, csrfToken: csrfToken, userEmail: uEmail, userTier: uTier)
        } catch {
            return nil
        }
    }
    
    private func fetchUserInfo(scheme: String, port: Int, csrfToken: String, useProbeSession: Bool = false) async -> (String?, String?) {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/GetUserStatus") else {
            return (nil, nil)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !csrfToken.isEmpty {
            req.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        }
        req.httpBody = "{}".data(using: .utf8)
        let activeSession = useProbeSession ? probeSession : session
        
        do {
            let (data, response) = try await activeSession.data(for: req)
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
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "您已用尽周额度，将在 \(timeStr) 后完全刷新。支持的付费方案可使用 AI 积分。"
                } else if hit5h {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "5 小时限额已用尽（暂停中）；当前周额度剩余 \(pct)%，周周期将在 \(timeStr) 后重置。"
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
                    return "5 小时限额已用尽，将在 \(hours) 小时 \(mins) 分钟后完全刷新。支持的付费方案可在此期间使用 AI 积分。"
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
                } else if hit5h {
                    let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
                    return "5 小时限额已用尽（暂停中）；当前周额度剩余 \(pct)%，周周期将在 \(timeStr) 后重置。"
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
        var csrfToken: String = ""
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
    
    /// 读取指定 daemon 目录下的发现 JSON（支持 Antigravity IDE 2.35+ 与 ACP 1.6.1+ 的 httpPort/httpsPort + csrfToken）
    private func discoverDaemons(in daemonDir: URL, requireAlivePid: Bool = true, minMtime: Date? = nil) -> [DiscoveredServer] {
        var results: [DiscoveredServer] = []
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: daemonDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return results
        }
        
        let jsonFiles = files
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
        
        for file in jsonFiles {
            if let minMtime = minMtime {
                let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mtime < minMtime { continue }
            }
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let pid = (obj["pid"] as? NSNumber)?.intValue ?? 0
            if requireAlivePid && !isProcessAlive(pid) {
                continue
            }
            let token = obj["csrfToken"] as? String ?? ""
            var endpoints: [ServerEndpoint] = []
            if let httpsPort = (obj["httpsPort"] as? NSNumber)?.intValue, httpsPort > 0 {
                endpoints.append(ServerEndpoint(scheme: "https", port: httpsPort, csrfToken: token))
            }
            if let httpPort = (obj["httpPort"] as? NSNumber)?.intValue, httpPort > 0 {
                endpoints.append(ServerEndpoint(scheme: "http", port: httpPort, csrfToken: token))
            }
            if endpoints.isEmpty && pid > 0 {
                let ports = findPorts(for: pid)
                for port in ports {
                    endpoints.append(ServerEndpoint(scheme: "http", port: port, csrfToken: token))
                    endpoints.append(ServerEndpoint(scheme: "https", port: port, csrfToken: token))
                }
            }
            if !endpoints.isEmpty {
                results.append(DiscoveredServer(pid: pid, csrfToken: token, endpoints: endpoints))
            }
        }
        return results
    }
    
    /// 综合发现本地 Antigravity 语言服务：
    /// 1) 优先读取 ~/.gemini/antigravity/daemon/*.json（Antigravity 2.35+ 官方发现文件）
    /// 2) 兼容回退到进程命令行 --csrf_token 扫描（Antigravity 2.32 及旧版）
    private func discoverLanguageServers() -> [DiscoveredServer] {
        let daemonDir = URL(fileURLWithPath: "\(NSHomeDirectory())/.gemini/antigravity/daemon", isDirectory: true)
        var results = discoverDaemons(in: daemonDir).filter { !$0.csrfToken.isEmpty }
        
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
    
    // MARK: - T3 Code Multi-Account Antigravity Discovery & ACP Probe
    
    private struct RunningACPServer {
        let pid: Int
        let profilePath: String?
        let endpoints: [ServerEndpoint]
    }
    
    private func canonicalPath(_ path: String) -> String {
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
    
    private func sha256Hex(_ str: String) -> String {
        let data = Data(str.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in
            _ = CC_SHA256(bytes.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
    
    private func hasACPAuthArtifacts(atProfilePath profilePath: String) -> Bool {
        let fm = FileManager.default
        let authStatePath = "\(profilePath)/antigravity-acp/cache/acp-auth-state.json"
        let tokenPath = "\(profilePath)/antigravity-acp/antigravity-oauth-token"
        let unifiedTokenPath = "\(profilePath)/antigravity-acp/antigravity-oauth-token-unified"
        return fm.fileExists(atPath: authStatePath)
            || fm.fileExists(atPath: tokenPath)
            || fm.fileExists(atPath: unifiedTokenPath)
    }
    
    private func hasACPOAuthTokenFile(atProfilePath profilePath: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "\(profilePath)/antigravity-acp/antigravity-oauth-token")
            || fm.fileExists(atPath: "\(profilePath)/antigravity-acp/antigravity-oauth-token-unified")
    }
    
    private func loadCachedEmail(forProfilePath path: String) -> String? {
        // 1. 若磁盘存在 antigravity-oauth-token(-unified)，优先读取其中最新的 id_token_email
        let tokenURLs = [
            URL(fileURLWithPath: path).appendingPathComponent("antigravity-acp/antigravity-oauth-token-unified"),
            URL(fileURLWithPath: path).appendingPathComponent("antigravity-acp/antigravity-oauth-token")
        ]
        let sortedTokens = tokenURLs.compactMap { url -> (URL, Date)? in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, d)
        }.sorted { $0.1 > $1.1 }
        
        for (tokenFile, _) in sortedTokens {
            if let data = try? Data(contentsOf: tokenFile),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let email = json["id_token_email"] as? String, !email.isEmpty {
                return email
            }
        }
        // 2. 否则从 UserDefaults 缓存读取，并结合 acp-auth-state.json 验证是否失效
        guard let map = UserDefaults.standard.dictionary(forKey: profileEmailCacheKey) as? [String: [String: Any]],
              let entry = map[canonicalPath(path)],
              let email = entry["email"] as? String, !email.isEmpty else {
            return nil
        }
        let authStateURL = URL(fileURLWithPath: path).appendingPathComponent("antigravity-acp/cache/acp-auth-state.json")
        let currentMtime = ((try? authStateURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970) ?? 0
        let cachedMtime = (entry["authMtime"] as? Double) ?? 0
        if abs(currentMtime - cachedMtime) > 1.0 {
            return nil
        }
        return email
    }
    
    private func saveCachedEmail(_ email: String, forProfilePath path: String) {
        let norm = canonicalPath(path)
        let authStateURL = URL(fileURLWithPath: norm).appendingPathComponent("antigravity-acp/cache/acp-auth-state.json")
        let currentMtime = ((try? authStateURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970) ?? 0
        var map = (UserDefaults.standard.dictionary(forKey: profileEmailCacheKey) as? [String: [String: Any]]) ?? [:]
        map[norm] = [
            "email": email,
            "authMtime": currentMtime
        ]
        UserDefaults.standard.set(map, forKey: profileEmailCacheKey)
    }
    
    private func discoverT3AntigravityProfiles() -> [T3AntigravityProfile] {
        let t3Userdata = "\(NSHomeDirectory())/.t3/userdata"
        let providersRoot = "\(t3Userdata)/providers/antigravity"
        var profiles: [T3AntigravityProfile] = []
        var seenPaths = Set<String>()
        
        // 1. 从 ~/.t3/userdata/settings.json 读取配置的 providerInstances
        let settingsURL = URL(fileURLWithPath: "\(t3Userdata)/settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let instances = json["providerInstances"] as? [String: [String: Any]] {
            // 让默认 "antigravity" 排在前面，其次按 displayName/key 排序
            let sortedKeys = instances.keys.sorted { a, b in
                if a == "antigravity" { return true }
                if b == "antigravity" { return false }
                return a < b
            }
            for instanceId in sortedKeys {
                guard let cfg = instances[instanceId],
                      (cfg["driver"] as? String) == "antigravity" else {
                    continue
                }
                let hash = sha256Hex(instanceId)
                let profilePath = "\(providersRoot)/\(hash)"
                let norm = canonicalPath(profilePath)
                seenPaths.insert(norm)
                
                guard (cfg["enabled"] as? Bool ?? true) else {
                    continue
                }
                guard hasACPAuthArtifacts(atProfilePath: norm) else {
                    continue
                }
                let displayName = (cfg["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveName = (displayName?.isEmpty == false) ? displayName! : instanceId
                var customEnv: [String: String] = [:]
                if let envArr = cfg["environment"] as? [[String: Any]] {
                    for entry in envArr {
                        if let k = entry["name"] as? String, let v = entry["value"] as? String, !k.isEmpty {
                            customEnv[k] = v
                        }
                    }
                }
                profiles.append(T3AntigravityProfile(
                    instanceId: instanceId,
                    displayName: effectiveName,
                    profilePath: norm,
                    cachedEmail: loadCachedEmail(forProfilePath: norm),
                    customEnv: customEnv
                ))
            }
        }
        
        // 2. 兜底扫描 ~/.t3/userdata/providers/antigravity/* 下未登记在 settings.json 的已登录目录
        if let dirs = try? FileManager.default.contentsOfDirectory(atPath: providersRoot) {
            for dir in dirs.sorted() {
                let full = canonicalPath("\(providersRoot)/\(dir)")
                if seenPaths.contains(full) { continue }
                guard hasACPAuthArtifacts(atProfilePath: full) else {
                    continue
                }
                profiles.append(T3AntigravityProfile(
                    instanceId: dir,
                    displayName: "T3 Antigravity",
                    profilePath: full,
                    cachedEmail: loadCachedEmail(forProfilePath: full),
                    customEnv: [:]
                ))
            }
        }
        
        return profiles
    }
    
    private func discoverRunningACPServers() -> [RunningACPServer] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-axo", "pid,command"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard let output = String(data: data, encoding: .utf8), !output.isEmpty else { return [] }
            
            var servers: [RunningACPServer] = []
            for line in output.components(separatedBy: "\n") {
                guard line.contains("antigravity") && line.contains(" acp ") && line.contains("--gemini-dir") else {
                    continue
                }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let components = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                guard let first = components.first, let pid = Int(first) else { continue }
                
                var geminiDir: String? = nil
                if let range = line.range(of: "--gemini-dir ") {
                    let after = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if let nextFlagRange = after.range(of: " --") {
                        geminiDir = String(after[..<nextFlagRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    } else {
                        geminiDir = after.components(separatedBy: .whitespaces).first
                    }
                }
                
                let normProfile = geminiDir.map { canonicalPath($0) }
                var endpoints: [ServerEndpoint] = []
                
                // 优先读取 Antigravity ACP 1.6.1+ 写入的 daemon/*.json（含 httpPort/httpsPort 与 csrfToken）
                if let p = normProfile {
                    let daemonDir = URL(fileURLWithPath: "\(p)/antigravity-acp/daemon", isDirectory: true)
                    let daemons = discoverDaemons(in: daemonDir)
                    if let exact = daemons.first(where: { $0.pid == pid }) {
                        endpoints.append(contentsOf: exact.endpoints)
                    } else {
                        for d in daemons {
                            endpoints.append(contentsOf: d.endpoints)
                        }
                    }
                }
                
                if endpoints.isEmpty {
                    let ports = findPorts(for: pid)
                    for port in ports {
                        endpoints.append(ServerEndpoint(scheme: "https", port: port, csrfToken: ""))
                        endpoints.append(ServerEndpoint(scheme: "http", port: port, csrfToken: ""))
                    }
                }
                
                if !endpoints.isEmpty {
                    servers.append(RunningACPServer(
                        pid: pid,
                        profilePath: normProfile,
                        endpoints: endpoints
                    ))
                }
            }
            return servers
        } catch {
            return []
        }
    }
    
    private func findT3AntigravityExecutable() -> String? {
        let versionsRoot = URL(fileURLWithPath: "\(NSHomeDirectory())/.t3/tools/antigravity-acp", isDirectory: true)
        guard let archDirs = try? FileManager.default.contentsOfDirectory(at: versionsRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        var candidates: [(url: URL, mtime: Date)] = []
        for archDir in archDirs {
            let vDir = archDir.appendingPathComponent("versions", isDirectory: true)
            guard let versions = try? FileManager.default.contentsOfDirectory(at: vDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for ver in versions {
                let exe = ver.appendingPathComponent("antigravity")
                if FileManager.default.isExecutableFile(atPath: exe.path) {
                    let mtime = (try? exe.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    candidates.append((exe, mtime))
                }
            }
        }
        return candidates.sorted { $0.mtime > $1.mtime }.first?.url.path
    }
    
    /// 为空闲中的 T3 Code Antigravity 配置（如 agy副号 / agy主号）拉起一次性轻量 ACP 探针，读取完配额后立即清理进程
    private func probeT3ACPQuota(executablePath: String, profile: T3AntigravityProfile) async -> LiveQuotaResult? {
        let profilePath = profile.profilePath
        let displayName = profile.displayName
        // 若配置强制文件存储令牌但磁盘无任何 oauth token 文件，说明当前在 T3 中尚未登录，无需启动子进程
        if profile.customEnv["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1" && !hasACPOAuthTokenFile(atProfilePath: profilePath) {
            return nil
        }
        let spawnStartedAt = Date()
        
        let spawnInfo: (pid: Int32, proc: Process, inPipe: Pipe, outPipe: Pipe)? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = [
                    "acp",
                    "--gemini-dir", profilePath,
                    "--app-data-dir", "antigravity-acp",
                    "--log-file", "/dev/null"
                ]
                var env = ProcessInfo.processInfo.environment
                env["GEMINI_HOME"] = profilePath
                env["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
                env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                env["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 0"
                for (k, v) in profile.customEnv {
                    env[k] = v
                }
                proc.environment = env
                
                let inPipe = Pipe()
                let outPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = FileHandle.nullDevice
                
                let lock = NSLock()
                var buffer = Data()
                var authDone = false
                let sem = DispatchSemaphore(value: 0)
                
                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        sem.signal()
                        return
                    }
                    lock.lock()
                    buffer.append(chunk)
                    let text = String(data: buffer, encoding: .utf8) ?? ""
                    let isReady = text.components(separatedBy: "\n").contains { line in
                        guard let d = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                              let id = obj["id"] as? Int else {
                            return false
                        }
                        return id == 2
                    }
                    if isReady && !authDone {
                        authDone = true
                        sem.signal()
                    }
                    lock.unlock()
                }
                
                do {
                    try proc.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(returning: nil)
                    return
                }
                
                let initReq = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}\n"
                let authReq = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"authenticate\",\"params\":{\"methodId\":\"oauth-personal\"}}\n"
                inPipe.fileHandleForWriting.write(initReq.data(using: .utf8) ?? Data())
                inPipe.fileHandleForWriting.write(authReq.data(using: .utf8) ?? Data())
                
                _ = sem.wait(timeout: .now() + 8.0)
                outPipe.fileHandleForReading.readabilityHandler = nil
                
                lock.lock()
                let ready = authDone
                lock.unlock()
                
                if !ready {
                    try? inPipe.fileHandleForWriting.close()
                    try? outPipe.fileHandleForReading.close()
                    proc.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                        if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
                    }
                    continuation.resume(returning: nil)
                    return
                }
                
                continuation.resume(returning: (proc.processIdentifier, proc, inPipe, outPipe))
            }
        }
        
        guard let sessionInfo = spawnInfo else { return nil }
        
        defer {
            try? sessionInfo.inPipe.fileHandleForWriting.close()
            try? sessionInfo.outPipe.fileHandleForReading.close()
            sessionInfo.proc.terminate()
            let pid = sessionInfo.pid
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                if sessionInfo.proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
        
        let daemonDir = URL(fileURLWithPath: "\(profilePath)/antigravity-acp/daemon", isDirectory: true)
        for attempt in 0..<8 {
            var candidateEndpoints: [ServerEndpoint] = []
            // 1. 优先读取本次探测进程刚刚写入的 daemon JSON（含最新 httpPort + csrfToken）
            let daemons = discoverDaemons(
                in: daemonDir,
                requireAlivePid: true,
                minMtime: spawnStartedAt.addingTimeInterval(-1.5)
            )
            if let exact = daemons.first(where: { $0.pid == Int(sessionInfo.pid) }) {
                candidateEndpoints.append(contentsOf: exact.endpoints)
            }
            for d in daemons where d.pid != Int(sessionInfo.pid) {
                candidateEndpoints.append(contentsOf: d.endpoints)
            }
            // 2. 兼容旧版未写 daemon JSON 的 ACP 进程：回退扫描 lsof 监听端口
            if candidateEndpoints.isEmpty {
                let ports = findPorts(for: Int(sessionInfo.pid))
                for port in ports {
                    candidateEndpoints.append(ServerEndpoint(scheme: "http", port: port, csrfToken: ""))
                    candidateEndpoints.append(ServerEndpoint(scheme: "https", port: port, csrfToken: ""))
                }
            }
            
            for ep in candidateEndpoints {
                if var res = await queryEndpoint(scheme: ep.scheme, port: ep.port, csrfToken: ep.csrfToken, useProbeSession: true) {
                    if let email = res.userEmail, !email.isEmpty {
                        res.t3ProfilePath = canonicalPath(profilePath)
                        res.t3DisplayName = displayName
                        res.sourceLabel = "T3 · \(displayName)"
                        return res
                    }
                }
            }
            if attempt < 7 {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        
        return nil
    }
}
