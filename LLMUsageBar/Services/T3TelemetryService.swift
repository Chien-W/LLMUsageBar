import Foundation
import SQLite3

struct T3TurnTelemetry: Identifiable {
    let id: String
    let provider: String
    let instanceId: String
    let instanceDisplayName: String
    let model: String
    let status: String // "running", "completed", "failed", etc.
    let startedAt: Date
    let completedAt: Date?
    let durationSec: Double
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningTokens: Int
    let isEstimated: Bool
    let liveInputTokPerSec: Double?
    let liveOutputTokPerSec: Double?
    
    var isRunning: Bool { status == "running" }
    
    var uncachedInputTokens: Int {
        max(0, inputTokens - cachedInputTokens)
    }
    
    var cacheHitPct: Int {
        guard inputTokens > 0 else { return 0 }
        return max(0, min(100, Int(round(Double(cachedInputTokens) * 100.0 / Double(inputTokens)))))
    }
    
    var avgInputTokPerSec: Double {
        guard durationSec > 0 else { return 0 }
        return Double(inputTokens) / durationSec
    }
    
    var avgOutputTokPerSec: Double {
        guard durationSec > 0 else { return 0 }
        return Double(outputTokens) / durationSec
    }
    
    /// 优先返回进行中的实时瞬时速率，否则返回本轮平均速率
    var effectiveInputTokPerSec: Double {
        if isRunning, let live = liveInputTokPerSec, live > 0 { return live }
        return avgInputTokPerSec
    }
    
    var effectiveOutputTokPerSec: Double {
        if isRunning, let live = liveOutputTokPerSec, live > 0 { return live }
        return avgOutputTokPerSec
    }
}

struct T3InstanceThroughputSummary: Identifiable {
    let id: String
    let displayName: String
    let provider: String
    let turnCount: Int
    let totalInputTokens: Int
    let totalOutputTokens: Int
    let totalDurationSec: Double
    let latestModel: String
    let latestOutputTokPerSec: Double
    let latestInputTokPerSec: Double
    let hasRunningTurn: Bool
    
    var avgInputTokPerSec: Double {
        guard totalDurationSec > 0 else { return 0 }
        return Double(totalInputTokens) / totalDurationSec
    }
    
    var avgOutputTokPerSec: Double {
        guard totalDurationSec > 0 else { return 0 }
        return Double(totalOutputTokens) / totalDurationSec
    }
}

struct T3TelemetrySnapshot {
    let isInstalled: Bool
    let activeTurns: [T3TurnTelemetry]
    let recentTurns: [T3TurnTelemetry]
    let instanceSummaries24h: [T3InstanceThroughputSummary]
    let totalTurns24h: Int
    let avgInputTokPerSec24h: Double
    let avgOutputTokPerSec24h: Double
    let updatedAt: Date
    
    var primaryDisplayTurn: T3TurnTelemetry? {
        activeTurns.first ?? recentTurns.first
    }
}

final class T3TelemetryService: @unchecked Sendable {
    static let shared = T3TelemetryService()
    
    private struct LiveSample {
        let timestamp: Date
        let inputTokens: Int
        let outputTokens: Int
        let inputRate: Double
        let outputRate: Double
    }
    
    private let lock = NSLock()
    private var liveSamples: [String: LiveSample] = [:]
    
    private let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    
    private let isoNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    
    private func parseISO(_ str: String?) -> Date? {
        guard let str = str, !str.isEmpty else { return nil }
        return isoFrac.date(from: str) ?? isoNoFrac.date(from: str)
    }
    
    static func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 {
            return String(format: "%.2fM", Double(n) / 1_000_000.0)
        }
        if n >= 10_000 {
            return String(format: "%.1fk", Double(n) / 1_000.0)
        }
        if n >= 1_000 {
            return String(format: "%.2fk", Double(n) / 1_000.0)
        }
        return "\(n)"
    }
    
    static func formatRate(_ rate: Double) -> String {
        if rate >= 10_000 {
            return String(format: "%.1fk", rate / 1_000.0)
        }
        if rate >= 1_000 {
            return String(format: "%.2fk", rate / 1_000.0)
        }
        if rate >= 100 {
            return String(format: "%.0f", rate)
        }
        if rate >= 10 {
            return String(format: "%.1f", rate)
        }
        if rate > 0 {
            return String(format: "%.1f", rate)
        }
        return "0"
    }
    
    static func formatDuration(_ sec: Double) -> String {
        if sec >= 60 {
            let m = Int(sec) / 60
            let s = Int(sec) % 60
            return "\(m)m\(s)s"
        }
        return String(format: "%.1fs", sec)
    }
    
    private func loadInstanceDisplayNames() -> [String: String] {
        var names: [String: String] = [
            "codex": "Codex",
            "antigravity": "Antigravity"
        ]
        let settingsPath = "\(NSHomeDirectory())/.t3/userdata/settings.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = json["providerInstances"] as? [String: [String: Any]] else {
            return names
        }
        for (key, cfg) in instances {
            if let dn = (cfg["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !dn.isEmpty {
                names[key] = dn
            }
        }
        return names
    }
    
    func fetchTelemetry() -> T3TelemetrySnapshot {
        let dbPath = "\(NSHomeDirectory())/.t3/userdata/statev2.sqlite"
        let now = Date()
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return T3TelemetrySnapshot(
                isInstalled: false,
                activeTurns: [],
                recentTurns: [],
                instanceSummaries24h: [],
                totalTurns24h: 0,
                avgInputTokPerSec24h: 0,
                avgOutputTokPerSec24h: 0,
                updatedAt: now
            )
        }
        
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db = db else {
            return T3TelemetrySnapshot(
                isInstalled: true,
                activeTurns: [],
                recentTurns: [],
                instanceSummaries24h: [],
                totalTurns24h: 0,
                avgInputTokPerSec24h: 0,
                avgOutputTokPerSec24h: 0,
                updatedAt: now
            )
        }
        defer { sqlite3_close(db) }
        
        sqlite3_busy_timeout(db, 200)
        
        let displayNames = loadInstanceDisplayNames()
        var turns: [T3TurnTelemetry] = []
        
        let sql = """
        SELECT pt.provider_turn_id, r.provider, r.provider_instance_id, r.payload_json,
               pt.status, pt.started_at, pt.completed_at, pt.payload_json, r.run_id
        FROM orchestration_v2_projection_provider_turns pt
        JOIN orchestration_v2_projection_run_attempts ra ON ra.attempt_id = pt.run_attempt_id
        JOIN orchestration_v2_projection_runs r ON r.run_id = ra.run_id
        ORDER BY pt.started_at DESC
        LIMIT 50
        """
        
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let turnId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? UUID().uuidString
                let provider = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let instanceId = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? provider
                let runPayloadStr = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "{}"
                let status = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                let startedStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let completedStr = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
                let turnPayloadStr = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? "{}"
                let runId = sqlite3_column_text(stmt, 8).map { String(cString: $0) } ?? ""
                
                guard let startedAt = parseISO(startedStr) else { continue }
                let completedAt = parseISO(completedStr)
                let endTime = completedAt ?? now
                let durationSec = max(0.5, endTime.timeIntervalSince(startedAt))
                
                let runPayload = (try? JSONSerialization.jsonObject(with: Data(runPayloadStr.utf8)) as? [String: Any]) ?? [:]
                let turnPayload = (try? JSONSerialization.jsonObject(with: Data(turnPayloadStr.utf8)) as? [String: Any]) ?? [:]
                
                let modelSel = runPayload["modelSelection"] as? [String: Any]
                var model = (modelSel?["model"] as? String) ?? ""
                
                var inputTokens = 0
                var cachedInputTokens = 0
                var outputTokens = 0
                var reasoningTokens = 0
                var isEstimated = false
                var liveInRate: Double? = nil
                var liveOutRate: Double? = nil
                
                if let turnUsage = turnPayload["turnTokenUsage"] as? [String: Any] {
                    inputTokens = (turnUsage["inputTokens"] as? NSNumber)?.intValue ?? 0
                    cachedInputTokens = (turnUsage["cachedInputTokens"] as? NSNumber)?.intValue ?? 0
                    outputTokens = (turnUsage["outputTokens"] as? NSNumber)?.intValue ?? 0
                    reasoningTokens = (turnUsage["reasoningTokens"] as? NSNumber)?.intValue ?? 0
                    if let models = turnUsage["models"] as? [String], let firstM = models.first, !firstM.isEmpty {
                        model = firstM
                    }
                } else if let tokUsage = turnPayload["tokenUsage"] as? [String: Any] {
                    inputTokens = (tokUsage["inputTokens"] as? NSNumber)?.intValue ?? 0
                    cachedInputTokens = (tokUsage["cachedInputTokens"] as? NSNumber)?.intValue ?? 0
                    outputTokens = (tokUsage["outputTokens"] as? NSNumber)?.intValue ?? 0
                    reasoningTokens = (tokUsage["reasoningOutputTokens"] as? NSNumber)?.intValue ?? 0
                    let sampleTime = parseISO(tokUsage["updatedAt"] as? String) ?? now
                    if status == "running" {
                        let rates = computeLiveDeltaRates(turnId: turnId, timestamp: sampleTime, inputTokens: inputTokens, outputTokens: outputTokens, now: now)
                        liveInRate = rates.inRate
                        liveOutRate = rates.outRate
                    }
                } else if status == "running", !runId.isEmpty {
                    // 对于运行中尚未写入 turnTokenUsage 的引擎（如 Antigravity），按实时流式文本字符数估算下行速率
                    let estChars = fetchStreamingAssistantCharCount(db: db, runId: runId)
                    if estChars > 0 {
                        outputTokens = max(1, estChars / 4)
                        isEstimated = true
                        let rates = computeLiveDeltaRates(turnId: turnId, timestamp: now, inputTokens: 0, outputTokens: outputTokens, now: now)
                        liveOutRate = rates.outRate
                    }
                }
                
                // 跳过完全没有 token 数据且已结束的空/失败轮次
                if status != "running" && inputTokens == 0 && outputTokens == 0 {
                    continue
                }
                
                let instName = displayNames[instanceId] ?? (instanceId.isEmpty ? provider : instanceId)
                turns.append(T3TurnTelemetry(
                    id: turnId,
                    provider: provider,
                    instanceId: instanceId,
                    instanceDisplayName: instName,
                    model: model.isEmpty ? provider : model,
                    status: status,
                    startedAt: startedAt,
                    completedAt: completedAt,
                    durationSec: durationSec,
                    inputTokens: inputTokens,
                    cachedInputTokens: cachedInputTokens,
                    outputTokens: outputTokens,
                    reasoningTokens: reasoningTokens,
                    isEstimated: isEstimated,
                    liveInputTokPerSec: liveInRate,
                    liveOutputTokPerSec: liveOutRate
                ))
            }
        }
        
        let activeTurns = turns.filter { $0.isRunning }
        let recentTurns = turns.filter { !$0.isRunning }
        
        // 清理已结束轮次的瞬时采样缓存
        let activeIds = Set(activeTurns.map(\.id))
        lock.lock()
        liveSamples = liveSamples.filter { activeIds.contains($0.key) }
        lock.unlock()
        
        // 统计最近 24 小时各引擎吞吐汇总
        let cutoff = now.addingTimeInterval(-86400)
        let turns24h = turns.filter { $0.startedAt >= cutoff && ($0.inputTokens > 0 || $0.outputTokens > 0) }
        
        var grouped: [String: [T3TurnTelemetry]] = [:]
        var instanceOrder: [String] = []
        for t in turns24h {
            if grouped[t.instanceId] == nil {
                instanceOrder.append(t.instanceId)
            }
            grouped[t.instanceId, default: []].append(t)
        }
        
        var summaries: [T3InstanceThroughputSummary] = []
        for instId in instanceOrder {
            guard let list = grouped[instId], let first = list.first else { continue }
            let sumIn = list.reduce(0) { $0 + $1.inputTokens }
            let sumOut = list.reduce(0) { $0 + $1.outputTokens }
            let sumDur = list.reduce(0.0) { $0 + $1.durationSec }
            let runningNow = list.contains { $0.isRunning }
            summaries.append(T3InstanceThroughputSummary(
                id: instId,
                displayName: first.instanceDisplayName,
                provider: first.provider,
                turnCount: list.count,
                totalInputTokens: sumIn,
                totalOutputTokens: sumOut,
                totalDurationSec: sumDur,
                latestModel: first.model,
                latestOutputTokPerSec: first.effectiveOutputTokPerSec,
                latestInputTokPerSec: first.effectiveInputTokPerSec,
                hasRunningTurn: runningNow
            ))
        }
        
        let allIn24h = turns24h.reduce(0) { $0 + $1.inputTokens }
        let allOut24h = turns24h.reduce(0) { $0 + $1.outputTokens }
        let allDur24h = turns24h.reduce(0.0) { $0 + $1.durationSec }
        
        return T3TelemetrySnapshot(
            isInstalled: true,
            activeTurns: activeTurns,
            recentTurns: Array(recentTurns.prefix(15)),
            instanceSummaries24h: summaries,
            totalTurns24h: turns24h.count,
            avgInputTokPerSec24h: allDur24h > 0 ? Double(allIn24h) / allDur24h : 0,
            avgOutputTokPerSec24h: allDur24h > 0 ? Double(allOut24h) / allDur24h : 0,
            updatedAt: now
        )
    }
    
    private func computeLiveDeltaRates(turnId: String, timestamp: Date, inputTokens: Int, outputTokens: Int, now: Date) -> (inRate: Double?, outRate: Double?) {
        lock.lock()
        defer { lock.unlock() }
        
        if let prev = liveSamples[turnId] {
            let dt = timestamp.timeIntervalSince(prev.timestamp)
            let dIn = inputTokens - prev.inputTokens
            let dOut = outputTokens - prev.outputTokens
            if dt >= 0.4 && (dIn > 0 || dOut > 0) {
                let inR = dIn > 0 ? Double(dIn) / dt : prev.inputRate
                let outR = dOut > 0 ? Double(dOut) / dt : prev.outputRate
                liveSamples[turnId] = LiveSample(timestamp: timestamp, inputTokens: inputTokens, outputTokens: outputTokens, inputRate: inR, outputRate: outR)
                return (inR > 0 ? inR : nil, outR > 0 ? outR : nil)
            }
            // 若 10 秒内有过增量更新，保留最近瞬时速率
            if now.timeIntervalSince(prev.timestamp) <= 10.0 {
                return (prev.inputRate > 0 ? prev.inputRate : nil, prev.outputRate > 0 ? prev.outputRate : nil)
            }
            return (nil, nil)
        } else {
            liveSamples[turnId] = LiveSample(timestamp: timestamp, inputTokens: inputTokens, outputTokens: outputTokens, inputRate: 0, outputRate: 0)
            return (nil, nil)
        }
    }
    
    private func fetchStreamingAssistantCharCount(db: OpaquePointer, runId: String) -> Int {
        let sql = "SELECT payload_json FROM orchestration_v2_projection_messages WHERE run_id = ? AND role = 'assistant'"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (runId as NSString).utf8String, -1, nil)
        var chars = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                let raw = String(cString: cStr)
                if let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                   let text = obj["text"] as? String {
                    chars += text.count
                }
            }
        }
        return chars
    }
}
