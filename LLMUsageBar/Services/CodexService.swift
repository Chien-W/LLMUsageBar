import Foundation

struct CodexQuotaResult {
    let email: String
    let planType: String
    let accountId: String?
    let ordinaryUsageAllowed: Bool
    let primaryRemainingPct: Int
    let primaryUsedPct: Int
    let primaryResetDate: Date?
    let primaryDurationMins: Int?
    let secondaryRemainingPct: Int?
    let secondaryUsedPct: Int?
    let secondaryResetDate: Date?
    let secondaryDurationMins: Int?
    let lifetimeTokens: Int?
    let currentStreakDays: Int?
    let availableResetCredits: Int
    let isConnected: Bool
    let message: String
    var codexHomePath: String = ""
    var t3DisplayName: String? = nil
    var sourceLabel: String = "Codex 本地直连"
}

private struct CodexProfile {
    let instanceId: String
    let displayName: String?
    let codexHomePath: String
    let customEnv: [String: String]
    let isDefault: Bool
}

final class CodexService: @unchecked Sendable {
    static let shared = CodexService()
    
    func findCodexExecutable() -> String? {
        let candidates = [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "/usr/local/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex",
            "\(NSHomeDirectory())/.local/bin/codex"
        ]
        for c in candidates {
            if FileManager.default.isExecutableFile(atPath: c) {
                return c
            }
        }
        
        // 尝试通过 which 寻找
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        proc.arguments = ["codex"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
                if FileManager.default.isExecutableFile(atPath: path) {
                    return path
                }
            }
        } catch {}
        
        return nil
    }
    
    func isInstalled() -> Bool {
        if findCodexExecutable() != nil { return true }
        let authPath = "\(NSHomeDirectory())/.codex/auth.json"
        return FileManager.default.fileExists(atPath: authPath)
    }
    
    /// 从指定 CODEX_HOME 的 auth.json 快速读取缓存的邮箱与账号 ID
    func readAuthJsonInfo(codexHome: String? = nil) -> (email: String?, accountId: String?) {
        let baseDir = codexHome ?? "\(NSHomeDirectory())/.codex"
        let authPath = "\(baseDir)/auth.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: authPath)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any] else {
            return (nil, nil)
        }
        
        let accountId = tokens["account_id"] as? String
        var email: String? = nil
        
        if let idToken = tokens["id_token"] as? String {
            let parts = idToken.components(separatedBy: ".")
            if parts.count > 1 {
                var payloadBase64 = parts[1]
                let rem = payloadBase64.count % 4
                if rem > 0 {
                    payloadBase64.append(String(repeating: "=", count: 4 - rem))
                }
                payloadBase64 = payloadBase64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                if let payloadData = Data(base64Encoded: payloadBase64),
                   let payloadJson = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] {
                    email = payloadJson["email"] as? String
                }
            }
        }
        
        return (email, accountId)
    }
    
    private func canonicalPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
    }
    
    /// 发现本机默认 ~/.codex 及 ~/.t3/userdata/settings.json 中纳管的全部 Codex 实例（如 Codex Team）
    private func discoverCodexProfiles() -> [CodexProfile] {
        var profiles: [CodexProfile] = []
        var pathToIndex: [String: Int] = [:]
        
        let defaultHome = canonicalPath("\(NSHomeDirectory())/.codex")
        if FileManager.default.fileExists(atPath: "\(defaultHome)/auth.json") {
            pathToIndex[defaultHome] = 0
            profiles.append(CodexProfile(
                instanceId: "codex",
                displayName: nil,
                codexHomePath: defaultHome,
                customEnv: [:],
                isDefault: true
            ))
        }
        
        let t3Userdata = "\(NSHomeDirectory())/.t3/userdata"
        let settingsURL = URL(fileURLWithPath: "\(t3Userdata)/settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let instances = json["providerInstances"] as? [String: [String: Any]] {
            let sortedKeys = instances.keys.sorted { a, b in
                if a == "codex" { return true }
                if b == "codex" { return false }
                return a < b
            }
            for instanceId in sortedKeys {
                guard let cfg = instances[instanceId],
                      (cfg["driver"] as? String) == "codex",
                      (cfg["enabled"] as? Bool ?? true) else {
                    continue
                }
                var customEnv: [String: String] = [:]
                if let envArr = cfg["environment"] as? [[String: Any]] {
                    for entry in envArr {
                        if let k = entry["name"] as? String, let v = entry["value"] as? String, !k.isEmpty {
                            customEnv[k] = v
                        }
                    }
                }
                let rawHomePath = (cfg["config"] as? [String: Any])?["homePath"] as? String
                    ?? customEnv["CODEX_HOME"]
                let homePath = rawHomePath.map { canonicalPath($0) } ?? defaultHome
                guard FileManager.default.fileExists(atPath: "\(homePath)/auth.json") else {
                    continue
                }
                let rawName = (cfg["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = (rawName?.isEmpty == false) ? rawName : nil
                
                if let existingIdx = pathToIndex[homePath] {
                    let old = profiles[existingIdx]
                    var mergedEnv = old.customEnv
                    for (k, v) in customEnv { mergedEnv[k] = v }
                    profiles[existingIdx] = CodexProfile(
                        instanceId: old.instanceId,
                        displayName: old.displayName ?? displayName,
                        codexHomePath: homePath,
                        customEnv: mergedEnv,
                        isDefault: old.isDefault
                    )
                } else {
                    pathToIndex[homePath] = profiles.count
                    profiles.append(CodexProfile(
                        instanceId: instanceId,
                        displayName: displayName,
                        codexHomePath: homePath,
                        customEnv: customEnv,
                        isDefault: false
                    ))
                }
            }
        }
        
        return profiles
    }
    
    /// 并发拉取本机及 T3 中所有已登录 Codex 账号的实时配额
    func fetchAllQuotas() async -> [CodexQuotaResult] {
        guard let exe = findCodexExecutable() else {
            return []
        }
        let profiles = discoverCodexProfiles()
        if profiles.isEmpty {
            if let single = await fetchQuota(executablePath: exe, profile: nil) {
                return [single]
            }
            return []
        }
        
        return await withTaskGroup(of: (Int, CodexQuotaResult?).self, returning: [CodexQuotaResult].self) { group in
            for (idx, prof) in profiles.enumerated() {
                group.addTask {
                    let res = await self.fetchQuota(executablePath: exe, profile: prof)
                    return (idx, res)
                }
            }
            var indexed: [(Int, CodexQuotaResult)] = []
            for await (idx, item) in group {
                if let item = item {
                    indexed.append((idx, item))
                }
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
    
    /// 兼容旧调用：拉取默认 Codex 配额
    func fetchQuota() async -> CodexQuotaResult? {
        guard let exe = findCodexExecutable() else { return nil }
        return await fetchQuota(executablePath: exe, profile: nil)
    }
    
    /// 与本地 codex app-server 建立 stdio JSON-RPC 通信，拉取指定 CODEX_HOME 的真实额度
    private func fetchQuota(executablePath exe: String, profile: CodexProfile?) async -> CodexQuotaResult? {
        let codexHome = profile?.codexHomePath ?? canonicalPath("\(NSHomeDirectory())/.codex")
        let displayName = profile?.displayName
        let sourceLabel: String = {
            if let dn = displayName, !dn.isEmpty {
                return (profile?.isDefault ?? true) ? "Codex · \(dn)" : "T3 · \(dn)"
            }
            return "Codex 本地直连"
        }()
        
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: exe)
                proc.arguments = ["app-server", "--stdio"]
                
                // 关键：补全 PATH，并隔离 CODEX_HOME 以精准查询对应 T3 实例账号
                var env = ProcessInfo.processInfo.environment
                let customPaths = [
                    "/usr/local/bin",
                    "/usr/local/sbin",
                    "/opt/homebrew/bin",
                    "/opt/homebrew/sbin",
                    "\(NSHomeDirectory())/.local/bin",
                    "/usr/bin",
                    "/bin",
                    "/usr/sbin",
                    "/sbin"
                ]
                let existingPath = env["PATH"] ?? ""
                env["PATH"] = (customPaths + [existingPath]).filter { !$0.isEmpty }.joined(separator: ":")
                if let profile = profile {
                    for (k, v) in profile.customEnv {
                        env[k] = v
                    }
                    env["CODEX_HOME"] = codexHome
                }
                proc.environment = env
                
                let inPipe = Pipe()
                let outPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = FileHandle.nullDevice
                
                let lock = NSLock()
                var buffer = Data()
                var rateLimitsResult: [String: Any]? = nil
                var rateLimitsErrored = false
                var accountResult: [String: Any]? = nil
                var usageResult: [String: Any]? = nil
                var allReady = false
                let coreSem = DispatchSemaphore(value: 0)
                let allSem = DispatchSemaphore(value: 0)
                
                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        coreSem.signal()
                        allSem.signal()
                        return
                    }
                    lock.lock()
                    buffer.append(chunk)
                    if let text = String(data: buffer, encoding: .utf8) {
                        for line in text.components(separatedBy: "\n") {
                            guard !line.isEmpty, let lineData = line.data(using: .utf8),
                                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                                  let id = json["id"] as? Int else {
                                continue
                            }
                            if id == 2 {
                                accountResult = json["result"] as? [String: Any]
                            } else if id == 3 {
                                if let res = json["result"] as? [String: Any] {
                                    rateLimitsResult = res
                                } else if json["error"] != nil {
                                    rateLimitsErrored = true
                                }
                            } else if id == 4 {
                                usageResult = json["result"] as? [String: Any]
                            }
                        }
                    }
                    if (rateLimitsResult != nil || rateLimitsErrored) && accountResult != nil {
                        coreSem.signal()
                        if usageResult != nil && !allReady {
                            allReady = true
                            allSem.signal()
                        }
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
                
                // 1. 初始化 & 读取账号、实时配额与历史用量统计
                let initJson = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"LLMUsageBar\",\"version\":\"1.0\"},\"protocolVersion\":\"2024-11-05\",\"capabilities\":{}}}\n"
                let accountJson = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/read\",\"params\":{}}\n"
                let rateLimitJson = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"account/rateLimits/read\",\"params\":null}\n"
                let usageJson = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"account/usage/read\",\"params\":null}\n"
                inPipe.fileHandleForWriting.write(initJson.data(using: .utf8) ?? Data())
                inPipe.fileHandleForWriting.write(accountJson.data(using: .utf8) ?? Data())
                inPipe.fileHandleForWriting.write(rateLimitJson.data(using: .utf8) ?? Data())
                inPipe.fileHandleForWriting.write(usageJson.data(using: .utf8) ?? Data())
                
                // 非阻塞限时等待，绝不让 availableData 卡死子进程
                _ = coreSem.wait(timeout: .now() + 9.0)
                lock.lock()
                let hasCore = (rateLimitsResult != nil && accountResult != nil)
                let alreadyAll = allReady
                lock.unlock()
                if hasCore && !alreadyAll {
                    _ = allSem.wait(timeout: .now() + 0.8)
                }
                
                outPipe.fileHandleForReading.readabilityHandler = nil
                try? inPipe.fileHandleForWriting.close()
                try? outPipe.fileHandleForReading.close()
                let pid = proc.processIdentifier
                proc.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    if proc.isRunning {
                        kill(pid, SIGKILL)
                    }
                }
                
                lock.lock()
                let finalAccount = accountResult
                let finalRateLimits = rateLimitsResult
                let finalUsage = usageResult
                lock.unlock()
                
                // 必须真实拿到 rateLimits，禁止在仅拿到 account/read 时兜底伪造 100% 满额！
                guard let rl = finalRateLimits,
                      let rates = rl["rateLimits"] as? [String: Any] else {
                    continuation.resume(returning: nil)
                    return
                }
                
                // 解析各模块数据
                var email = ""
                var planType = "free"
                if let acc = finalAccount, let aObj = acc["account"] as? [String: Any] {
                    email = aObj["email"] as? String ?? ""
                    planType = aObj["planType"] as? String ?? "free"
                }
                if email.isEmpty {
                    let cached = self.readAuthJsonInfo(codexHome: codexHome)
                    email = cached.email ?? ""
                }
                let accountId = (rl["accountId"] as? String) ?? self.readAuthJsonInfo(codexHome: codexHome).accountId
                
                let ordinaryAllowed = (rl["ordinaryUsageAllowed"] as? Bool) ?? true
                var primaryUsed = 0
                var primaryRemaining = 100
                var primaryResetDate: Date? = nil
                var primaryDurationMins: Int? = nil
                
                var secUsed: Int? = nil
                var secRemaining: Int? = nil
                var secResetDate: Date? = nil
                var secDurationMins: Int? = nil
                var availableResetCredits = 0
                
                if let resetObj = rl["rateLimitResetCredits"] as? [String: Any],
                   let count = (resetObj["availableCount"] as? NSNumber)?.intValue {
                    availableResetCredits = count
                }
                
                let limitReachedType = rates["rateLimitReachedType"] as? String
                let primaryObj = rates["primary"] as? [String: Any]
                if primaryObj == nil && ordinaryAllowed && limitReachedType != "rate_limit_reached" {
                    continuation.resume(returning: nil)
                    return
                }
                
                if let p = primaryObj {
                    primaryUsed = (p["usedPercent"] as? NSNumber)?.intValue ?? 0
                    primaryRemaining = max(0, min(100, 100 - primaryUsed))
                    primaryDurationMins = (p["windowDurationMins"] as? NSNumber)?.intValue
                    if let resetsAt = (p["resetsAt"] as? NSNumber)?.doubleValue {
                        primaryResetDate = Date(timeIntervalSince1970: resetsAt)
                    }
                }
                // 如果后端标记达到限额或禁止普通调用，剩余额度即为 0%
                if limitReachedType == "rate_limit_reached" || !ordinaryAllowed {
                    primaryRemaining = 0
                }
                if let s = rates["secondary"] as? [String: Any] {
                    let sUsed = (s["usedPercent"] as? NSNumber)?.intValue ?? 0
                    secUsed = sUsed
                    secRemaining = max(0, min(100, 100 - sUsed))
                    secDurationMins = (s["windowDurationMins"] as? NSNumber)?.intValue
                    if let sResetsAt = (s["resetsAt"] as? NSNumber)?.doubleValue {
                        secResetDate = Date(timeIntervalSince1970: sResetsAt)
                    }
                }
                
                var lifetimeTokens: Int? = nil
                var streakDays: Int? = nil
                if let u = finalUsage, let sum = u["summary"] as? [String: Any] {
                    lifetimeTokens = (sum["lifetimeTokens"] as? NSNumber)?.intValue
                    streakDays = (sum["currentStreakDays"] as? NSNumber)?.intValue
                }
                
                let result = CodexQuotaResult(
                    email: email,
                    planType: planType,
                    accountId: accountId,
                    ordinaryUsageAllowed: ordinaryAllowed,
                    primaryRemainingPct: primaryRemaining,
                    primaryUsedPct: primaryUsed,
                    primaryResetDate: primaryResetDate,
                    primaryDurationMins: primaryDurationMins,
                    secondaryRemainingPct: secRemaining,
                    secondaryUsedPct: secUsed,
                    secondaryResetDate: secResetDate,
                    secondaryDurationMins: secDurationMins,
                    lifetimeTokens: lifetimeTokens,
                    currentStreakDays: streakDays,
                    availableResetCredits: availableResetCredits,
                    isConnected: true,
                    message: sourceLabel,
                    codexHomePath: codexHome,
                    t3DisplayName: displayName,
                    sourceLabel: sourceLabel
                )
                continuation.resume(returning: result)
            }
        }
    }
    
    /// 构建适合展示的模型组配额列表（自动识别 primary/secondary 窗口时长，Team 套餐 primary=5h、secondary=周）
    func buildModelGroups(from res: CodexQuotaResult, now: Date) -> [ModelGroupQuota] {
        let pDur = res.primaryDurationMins ?? 10080
        let sDur = res.secondaryDurationMins
        // 当存在两个窗口且 primary 短于 secondary（例如 Team 账号：primary=300m 5h，secondary=10080m 周）时，映射为周在上、5h在下
        let swapped = (sDur != nil && pDur < sDur!)
        
        let weeklyRemaining = swapped ? (res.secondaryRemainingPct ?? res.primaryRemainingPct) : res.primaryRemainingPct
        let weeklyUsed = swapped ? (res.secondaryUsedPct ?? res.primaryUsedPct) : res.primaryUsedPct
        let weeklyTarget = (swapped ? res.secondaryResetDate : res.primaryResetDate) ?? now.addingTimeInterval(7 * 86400)
        let weeklyDurMins = swapped ? sDur : res.primaryDurationMins
        let effectiveWeeklyRemaining = (!res.ordinaryUsageAllowed) ? min(weeklyRemaining, swapped ? weeklyRemaining : 0) : weeklyRemaining
        
        let diff = max(0, weeklyTarget.timeIntervalSince(now))
        let days = Int(diff) / 86400
        let hours = (Int(diff) % 86400) / 3600
        let mins = (Int(diff) % 3600) / 60
        let timeStr = days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(mins) 分钟"
        
        var weeklyDesc = ""
        if effectiveWeeklyRemaining <= 0 || weeklyUsed >= 100 {
            if res.availableResetCredits > 0 {
                weeklyDesc = "周期配额已用尽（剩余 0%），将在 \(timeStr) 后完全刷新。检测到 \(res.availableResetCredits) 次快速重置可用。"
            } else {
                weeklyDesc = "周期配额已用尽（剩余 0%），将在 \(timeStr) 后完全刷新。"
            }
        } else {
            weeklyDesc = "已使用 \(weeklyUsed)% 周期配额，将在 \(timeStr) 后完全刷新。"
        }
        
        var fiveHourDesc = ""
        var fiveHourPct = 100
        var fiveHourDisabled = true
        var fiveHourTarget = now
        
        if let _ = res.secondaryRemainingPct, let _ = res.secondaryUsedPct {
            let shortRemaining = swapped ? res.primaryRemainingPct : res.secondaryRemainingPct!
            let shortUsed = swapped ? res.primaryUsedPct : res.secondaryUsedPct!
            fiveHourPct = (!res.ordinaryUsageAllowed && swapped) ? 0 : shortRemaining
            fiveHourDisabled = false
            fiveHourTarget = (swapped ? res.primaryResetDate : res.secondaryResetDate) ?? now.addingTimeInterval(5 * 3600)
            let sDiff = max(0, fiveHourTarget.timeIntervalSince(now))
            let sHours = Int(sDiff) / 3600
            let sMins = (Int(sDiff) % 3600) / 60
            if fiveHourPct <= 0 {
                fiveHourDesc = "5 小时限额已用尽，将在 \(sHours) 小时 \(sMins) 分钟后完全刷新。"
            } else {
                fiveHourDesc = "已使用 \(shortUsed)% 5 小时额度，将在 \(sHours) 小时 \(sMins) 分钟后完全刷新。"
            }
        } else {
            // Free / Pro Lite / 单周限额：展示 Token 统计与当前可用状态
            var parts: [String] = []
            if !res.ordinaryUsageAllowed || effectiveWeeklyRemaining <= 0 {
                parts.append("当前调用已达限额暂停")
            } else {
                parts.append("调用权限正常")
            }
            if let tokens = res.lifetimeTokens {
                let formatted = NumberFormatter.localizedString(from: NSNumber(value: tokens), number: .decimal)
                parts.append("累计消耗 \(formatted) Tokens")
            }
            if !res.ordinaryUsageAllowed || effectiveWeeklyRemaining <= 0 {
                parts.append(res.availableResetCredits > 0 ? "支持在终端执行快速重置" : "正在等待周期刷新")
            } else if res.availableResetCredits > 0 {
                parts.append("含 \(res.availableResetCredits) 次免费重置机会")
            } else {
                parts.append("暂无短周期并发限制")
            }
            fiveHourDesc = parts.joined(separator: " · ")
        }
        
        let weeklyTitle = (weeklyDurMins == 10080) ? "剩余周额度" : "剩余周期限额"
        
        return [
            ModelGroupQuota(
                id: "codex_quota",
                name: "Codex 模型用量",
                weeklyPct: effectiveWeeklyRemaining,
                fiveHourPct: fiveHourPct,
                weeklyDisabled: false,
                fiveHourDisabled: fiveHourDisabled,
                weeklyResetTarget: weeklyTarget,
                fiveHourResetTarget: fiveHourTarget,
                weeklyDescription: weeklyDesc,
                fiveHourDescription: fiveHourDesc,
                weeklyTitle: weeklyTitle,
                fiveHourTitle: fiveHourDisabled ? "调用权限与用量" : "剩余 5 小时限额",
                hasFiveHourQuota: true
            )
        ]
    }
    
    /// 验证 OpenAI API Key
    func checkOpenAIKey(apiKey: String) async -> (isConnected: Bool, message: String) {
        guard let url = URL(string: "https://api.openai.com/v1/models") else {
            return (false, "无效的 API 地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 6
        
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return (false, "网络响应无效")
            }
            if http.statusCode == 200 {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let list = json["data"] as? [[String: Any]] {
                    return (true, "连接成功！检测到 \(list.count) 个可用模型")
                }
                return (true, "API Key 验证通过")
            } else {
                return (false, "HTTP \(http.statusCode) 认证失败")
            }
        } catch {
            return (false, "请求超时或网络不可达: \(error.localizedDescription)")
        }
    }
}
