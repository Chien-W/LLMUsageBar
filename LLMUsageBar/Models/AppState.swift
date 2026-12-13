import SwiftUI
import Combine

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()
    
    @Published var accounts: [Account] = []
    @Published var statuses: [UUID: AccountRuntimeStatus] = [:]
    @Published var isRefreshing = false
    @Published var selectedTab: TabItem = .overview
    @Published var ideConnectionStatusText: String = "正在连接本地 IDE 语言服务..."
    @Published var isIdeConnected: Bool = false
    @Published var t3Telemetry: T3TelemetrySnapshot? = nil
    @Published var networkStats: NetworkSpeedStats = .zero
    @Published var isPinned: Bool = false
    @Published var isPopoverVisible: Bool = false
    
    // 全局设置
    @Published var refreshInterval: TimeInterval = 15
    @Published var statusDisplayMode: ConfigManager.StatusDisplayMode = .dualTelemetry
    
    // 添加账号视图状态
    @Published var isAddingAccount = false
    @Published var newAccountName = ""
    @Published var newAccountEmail = ""
    @Published var newAccountApiKey = ""
    @Published var newAccountProvider: ProviderType = .google
    @Published var isShowingApiKey = false
    @Published var isTestingConnection = false
    @Published var testResultMsg: String? = nil
    
    private var timerCancellable: AnyCancellable?
    private var liveTelemetryTimer: AnyCancellable?
    private var lastRefreshTime: Date? = nil
    private var accountConnectionOverride: [UUID: (isConnected: Bool, message: String)] = [:]
    
    enum TabItem: String, CaseIterable {
        case overview = "监控概览"
        case telemetry = "实时速率"
        case accounts = "账号管理"
        case settings = "系统设置"
        
        var iconName: String {
            switch self {
            case .overview: return "gauge.with.needle.fill"
            case .telemetry: return "waveform.path.ecg"
            case .accounts: return "person.2.fill"
            case .settings: return "gearshape.fill"
            }
        }
    }
    
    init() {
        self.refreshInterval = ConfigManager.shared.refreshInterval
        self.statusDisplayMode = ConfigManager.shared.statusDisplayMode
        
        var loaded = ConfigManager.shared.accounts
        if loaded.isEmpty {
            let now = Date()
            let defaultGoogleAccount = Account(
                name: "Google AI Pro",
                email: "",
                provider: .google,
                apiKey: "",
                isEnabled: true,
                createdAt: now,
                modelGroups: [
                    ModelGroupQuota(
                        id: "gemini",
                        name: "Gemini 模型",
                        weeklyPct: 91,
                        fiveHourPct: 99,
                        weeklyResetTarget: now.addingTimeInterval(6 * 86400 + 8 * 3600),
                        fiveHourResetTarget: now.addingTimeInterval(4 * 3600 + 57 * 60),
                        weeklyDescription: "您已使用部分周额度，将在 6 天 8 小时后完全刷新。",
                        fiveHourDescription: "您已使用部分 5 小时额度，将在 4 小时 57 分钟后完全刷新。"
                    ),
                    ModelGroupQuota(
                        id: "claude_gpt",
                        name: "Claude 和 GPT 模型",
                        weeklyPct: 0,
                        fiveHourPct: 0,
                        weeklyResetTarget: now.addingTimeInterval(8 * 3600 + 10 * 60),
                        fiveHourResetTarget: now.addingTimeInterval(4 * 3600 + 54 * 60),
                        weeklyDescription: "You have hit your 5-hour limit, so the weekly limit does not currently apply. Your 5-hour limit will refresh in 8 小时, 10 分钟.",
                        fiveHourDescription: "You have hit your 5-hour limit, it will refresh in 4 小时, 54 分钟. If on a supported paid plan, you can use AI credits in the interim."
                    )
                ]
            )
            loaded = [defaultGoogleAccount]
            ConfigManager.shared.accounts = loaded
        }
        
        // 自动发现并挂载本地已配置的 OpenAI Codex
        if !loaded.contains(where: { $0.provider == .codex }) && CodexService.shared.isInstalled() {
            let authInfo = CodexService.shared.readAuthJsonInfo()
            let codexAccount = Account(
                name: "OpenAI Codex",
                email: authInfo.email ?? "",
                provider: .codex,
                apiKey: "",
                isEnabled: true,
                createdAt: Date(),
                modelGroups: [
                    ModelGroupQuota(
                        id: "codex_quota",
                        name: "Codex 模型用量",
                        weeklyPct: 0,
                        fiveHourPct: 100,
                        weeklyDisabled: false,
                        fiveHourDisabled: true,
                        weeklyResetTarget: Date().addingTimeInterval(30 * 86400),
                        fiveHourResetTarget: Date(),
                        weeklyDescription: "正在与 Codex 客户端核对...",
                        fiveHourDescription: "正在与 Codex 客户端核对...",
                        weeklyTitle: "剩余周期限额",
                        fiveHourTitle: "调用权限与用量"
                    )
                ]
            )
            loaded.append(codexAccount)
            ConfigManager.shared.accounts = loaded
        }
        
        self.accounts = loaded
        
        let now = Date()
        recalculateRealtimeCountdowns(at: now)
        
        setupRealtimeTimer()
        syncTelemetryTimerState()
        
        Task {
            await self.refreshAll()
        }
    }
    
    func setupRealtimeTimer() {
        timerCancellable?.cancel()
        // 面板固定或展开显示时，每 15 秒实时拉取一次最新配额；收起隐藏时按设置间隔后台刷新
        let interval: TimeInterval = (isPinned || isPopoverVisible) ? 15 : max(30, refreshInterval)
        timerCancellable = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { [weak self] in
                    guard let self = self, !self.isRefreshing else { return }
                    self.isRefreshing = true
                    await self.fetchRealtimeQuota()
                    self.isRefreshing = false
                }
            }
    }
    
    private var shouldRunContinuousTelemetry: Bool {
        statusDisplayMode == .dualTelemetry || statusDisplayMode == .liveSpeed
    }
    
    func syncTelemetryTimerState() {
        if isPopoverVisible || shouldRunContinuousTelemetry {
            startLiveTelemetryPolling()
        } else {
            stopLiveTelemetryPolling()
        }
    }
    
    func refreshT3Telemetry() {
        Task.detached(priority: .userInitiated) {
            let snap = T3TelemetryService.shared.fetchTelemetry()
            let net = NetworkMonitorService.shared.sample()
            await MainActor.run {
                self.t3Telemetry = snap
                self.networkStats = net
                if self.statusDisplayMode == .dualTelemetry || self.statusDisplayMode == .liveSpeed {
                    AppDelegate.shared?.updateStatusItemTitle()
                }
            }
        }
    }
    
    func startLiveTelemetryPolling() {
        refreshT3Telemetry()
        if liveTelemetryTimer != nil { return }
        liveTelemetryTimer = Timer.publish(every: 2.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.refreshT3Telemetry()
            }
    }
    
    func stopLiveTelemetryPolling() {
        if shouldRunContinuousTelemetry || isPopoverVisible { return }
        liveTelemetryTimer?.cancel()
        liveTelemetryTimer = nil
    }
    
    func refreshIfStale(minAge: TimeInterval = 10) async {
        refreshT3Telemetry()
        if isRefreshing { return }
        if let last = lastRefreshTime, Date().timeIntervalSince(last) < minAge {
            return
        }
        await refreshAll()
    }
    
    func refreshAll() async {
        isRefreshing = true
        refreshT3Telemetry()
        await fetchRealtimeQuota()
        isRefreshing = false
    }
    
    func fetchRealtimeQuota() async {
        let now = Date()
        self.lastRefreshTime = now
        
        // 1. 并发拉取所有本机 Antigravity 账号（桌面 IDE + T3 Code 多账号实例）
        let liveResults = await LocalIDEService.shared.fetchAllQuotas()
        var syncedGoogleAccountIds = Set<UUID>()
        
        if !liveResults.isEmpty {
            self.isIdeConnected = true
            if liveResults.count > 1 {
                self.ideConnectionStatusText = "🟢 已同步 \(liveResults.count) 个 Antigravity 账号"
            } else {
                self.ideConnectionStatusText = "🟢 \(liveResults[0].sourceLabel) (Port \(liveResults[0].port))"
            }
            
            for live in liveResults {
                let uEmail = (live.userEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                // 严禁匿名结果生成空邮箱 Google AI 幽灵卡片
                guard !uEmail.isEmpty else { continue }
                
                // 优先按邮箱精准匹配；若无匹配则认领尚未绑定邮箱的本地免 Key Google 占位账号；仍无则自动新增卡片
                let accIdx: Int
                if let matchIdx = accounts.firstIndex(where: { $0.provider == .google && $0.apiKey.isEmpty && $0.email.lowercased() == uEmail.lowercased() }) {
                    accIdx = matchIdx
                } else if let emptyPlaceholderIdx = accounts.firstIndex(where: { $0.provider == .google && $0.apiKey.isEmpty && $0.email.isEmpty && !syncedGoogleAccountIds.contains($0.id) }) {
                    accIdx = emptyPlaceholderIdx
                } else {
                    let newAcc = Account(
                        name: buildGoogleDisplayName(tier: live.userTier, t3DisplayName: live.t3DisplayName),
                        email: uEmail,
                        provider: .google,
                        apiKey: "",
                        isEnabled: true,
                        createdAt: now,
                        modelGroups: [],
                        sourceHint: live.sourceLabel
                    )
                    if let lastGoogleIdx = accounts.lastIndex(where: { $0.provider == .google }) {
                        accounts.insert(newAcc, at: lastGoogleIdx + 1)
                        accIdx = lastGoogleIdx + 1
                    } else {
                        accounts.insert(newAcc, at: 0)
                        accIdx = 0
                    }
                }
                
                syncedGoogleAccountIds.insert(accounts[accIdx].id)
                if !uEmail.isEmpty {
                    accounts[accIdx].email = uEmail
                }
                accounts[accIdx].sourceHint = live.sourceLabel
                
                let autoName = buildGoogleDisplayName(tier: live.userTier, t3DisplayName: live.t3DisplayName)
                if !autoName.isEmpty && isAutoManagedGoogleName(accounts[accIdx].name) {
                    accounts[accIdx].name = autoName
                }
                
                accountConnectionOverride[accounts[accIdx].id] = (true, live.sourceLabel)
                accounts[accIdx].modelGroups = buildModelGroups(from: live, now: now)
            }
            
            // 清理因历史匿名响应误绑、空邮箱或默认占位留下的失效重复幽灵卡片
            let syncedHints = Set(
                accounts
                    .filter { syncedGoogleAccountIds.contains($0.id) }
                    .compactMap { $0.sourceHint }
            )
            accounts.removeAll { acc in
                guard acc.provider == .google,
                      acc.apiKey.isEmpty,
                      !syncedGoogleAccountIds.contains(acc.id),
                      !syncedGoogleAccountIds.isEmpty else {
                    return false
                }
                let trimmedEmail = acc.email.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedEmail.isEmpty {
                    return true
                }
                if trimmedEmail.lowercased() == "javier.wu.edu@gmail.com" {
                    return true
                }
                if let hint = acc.sourceHint, !hint.isEmpty, syncedHints.contains(hint) {
                    return true
                }
                return false
            }
            
            // 标记未能同步到的本地免 Key Google 账号为离线状态
            for acc in accounts where acc.provider == .google && acc.apiKey.isEmpty && !syncedGoogleAccountIds.contains(acc.id) {
                accountConnectionOverride[acc.id] = (false, "离线 / 未连接")
            }
            
            ConfigManager.shared.accounts = accounts
        } else {
            self.isIdeConnected = false
            self.ideConnectionStatusText = "🟡 等待 IDE / T3 语言服务就绪"
            for acc in accounts where acc.provider == .google && acc.apiKey.isEmpty {
                accountConnectionOverride[acc.id] = (false, "等待 IDE / T3 启动")
            }
        }
        
        // 2. 并发拉取本机及 T3 Code 中所有 Codex 账号（~/.codex + settings.json 中纳管的 Codex Team 等）
        let codexResults = await CodexService.shared.fetchAllQuotas()
        var syncedCodexAccountIds = Set<UUID>()
        if !codexResults.isEmpty {
            for codexRes in codexResults {
                let cEmail = codexRes.email.trimmingCharacters(in: .whitespacesAndNewlines)
                let accIdx: Int
                if !cEmail.isEmpty,
                   let matchIdx = accounts.firstIndex(where: { $0.provider == .codex && $0.apiKey.isEmpty && $0.email.lowercased() == cEmail.lowercased() }) {
                    accIdx = matchIdx
                } else if let hintIdx = accounts.firstIndex(where: { $0.provider == .codex && $0.apiKey.isEmpty && $0.sourceHint == codexRes.sourceLabel && !syncedCodexAccountIds.contains($0.id) }) {
                    accIdx = hintIdx
                } else if let emptyIdx = accounts.firstIndex(where: { $0.provider == .codex && $0.apiKey.isEmpty && $0.email.isEmpty && !syncedCodexAccountIds.contains($0.id) }) {
                    accIdx = emptyIdx
                } else {
                    let newAcc = Account(
                        name: buildCodexDisplayName(planType: codexRes.planType, t3DisplayName: codexRes.t3DisplayName),
                        email: cEmail,
                        provider: .codex,
                        apiKey: "",
                        isEnabled: true,
                        createdAt: now,
                        modelGroups: [],
                        sourceHint: codexRes.sourceLabel
                    )
                    if let lastCodexIdx = accounts.lastIndex(where: { $0.provider == .codex }) {
                        accounts.insert(newAcc, at: lastCodexIdx + 1)
                        accIdx = lastCodexIdx + 1
                    } else {
                        accounts.append(newAcc)
                        accIdx = accounts.count - 1
                    }
                }
                
                syncedCodexAccountIds.insert(accounts[accIdx].id)
                if !cEmail.isEmpty {
                    accounts[accIdx].email = cEmail
                }
                accounts[accIdx].sourceHint = codexRes.sourceLabel
                let autoName = buildCodexDisplayName(planType: codexRes.planType, t3DisplayName: codexRes.t3DisplayName)
                if !autoName.isEmpty && isAutoManagedCodexName(accounts[accIdx].name) {
                    accounts[accIdx].name = autoName
                }
                accounts[accIdx].modelGroups = CodexService.shared.buildModelGroups(from: codexRes, now: now)
                accountConnectionOverride[accounts[accIdx].id] = (true, codexRes.sourceLabel)
            }
            ConfigManager.shared.accounts = accounts
        }
        for acc in accounts where acc.provider == .codex && acc.apiKey.isEmpty && !syncedCodexAccountIds.contains(acc.id) {
            accountConnectionOverride[acc.id] = (false, "Codex 未连接")
        }
        
        // 3. 对于配置了 API Key 的其他独立账号（如智谱 AI 或手动 Gemini / OpenAI Key），拉取其真实状态
        for acc in accounts {
            if acc.provider == .zhipu && !acc.apiKey.isEmpty {
                let res = await ZhipuService.shared.fetchQuotaDetail(apiKey: acc.apiKey)
                accountConnectionOverride[acc.id] = (res.isConnected, res.isConnected ? "API Key 在线" : "连接异常")
                if let idx = accounts.firstIndex(where: { $0.id == acc.id }) {
                    var groups: [ModelGroupQuota] = []
                    
                    if let f = res.fiveHourQuota, let w = res.weeklyQuota {
                        groups.append(ModelGroupQuota(
                            id: "zhipu_coding",
                            name: "智谱 Coding Plan 模型用量",
                            weeklyPct: w.remainingPct,
                            fiveHourPct: f.remainingPct,
                            weeklyResetTarget: w.resetDate ?? now.addingTimeInterval(7 * 86400),
                            fiveHourResetTarget: f.resetDate ?? now.addingTimeInterval(5 * 3600),
                            weeklyDescription: w.description,
                            fiveHourDescription: f.description,
                            weeklyTitle: "剩余周额度",
                            fiveHourTitle: "剩余 5 小时限额",
                            hasFiveHourQuota: true
                        ))
                    } else if let w = res.weeklyQuota {
                        groups.append(ModelGroupQuota(
                            id: "zhipu_coding",
                            name: "智谱 Coding Plan 模型用量",
                            weeklyPct: w.remainingPct,
                            fiveHourPct: 100,
                            weeklyResetTarget: w.resetDate ?? now.addingTimeInterval(7 * 86400),
                            fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                            weeklyDescription: w.description,
                            fiveHourDescription: "5小时限额充足",
                            weeklyTitle: "剩余周额度",
                            fiveHourTitle: "剩余 5 小时限额",
                            hasFiveHourQuota: false
                        ))
                    }
                    
                    if let m = res.mcpQuota {
                        groups.append(ModelGroupQuota(
                            id: "zhipu_mcp",
                            name: "智谱 MCP 每月额度",
                            weeklyPct: m.remainingPct,
                            fiveHourPct: m.remainingPct,
                            weeklyResetTarget: m.resetDate ?? now.addingTimeInterval(30 * 86400),
                            fiveHourResetTarget: m.resetDate ?? now.addingTimeInterval(30 * 86400),
                            weeklyDescription: m.description,
                            fiveHourDescription: "",
                            weeklyTitle: "剩余每月额度",
                            fiveHourTitle: nil,
                            hasFiveHourQuota: false
                        ))
                    }
                    
                    if !groups.isEmpty {
                        accounts[idx].modelGroups = groups
                        ConfigManager.shared.accounts = accounts
                    }
                }
            } else if acc.provider == .codex && !acc.apiKey.isEmpty {
                let check = await CodexService.shared.checkOpenAIKey(apiKey: acc.apiKey)
                accountConnectionOverride[acc.id] = (check.isConnected, check.isConnected ? "API Key 在线" : "连接失败")
                if let idx = accounts.firstIndex(where: { $0.id == acc.id }), !accounts[idx].modelGroups.isEmpty {
                    accounts[idx].modelGroups[0].weeklyDescription = check.message
                }
            } else if acc.provider == .google && !acc.apiKey.isEmpty {
                let res = await GeminiService.shared.checkConnection(apiKey: acc.apiKey)
                if let idx = accounts.firstIndex(where: { $0.id == acc.id }) {
                    let desc = res.isConnected
                        ? "检测到 \(res.modelsCount) 个可用模型 (网络延迟 \(res.latencyMs)ms)"
                        : "连接异常: \(res.message)"
                    let statusDesc = res.isConnected
                        ? "API Key 授权有效，随时可用于模型推理"
                        : "无法访问 Google API: \(res.message)"
                    
                    let grp = ModelGroupQuota(
                        id: "gemini_api_\(acc.id.uuidString.prefix(6))",
                        name: "Gemini API (Google AI Studio)",
                        weeklyPct: res.isConnected ? 100 : 0,
                        fiveHourPct: res.isConnected ? 100 : 0,
                        weeklyDisabled: false,
                        fiveHourDisabled: false,
                        weeklyResetTarget: now.addingTimeInterval(30 * 86400),
                        fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                        weeklyDescription: desc,
                        fiveHourDescription: statusDesc,
                        weeklyTitle: "模型库与网络延迟",
                        fiveHourTitle: "API 密钥调用权限",
                        hasFiveHourQuota: true
                    )
                    accounts[idx].modelGroups = [grp]
                    ConfigManager.shared.accounts = accounts
                }
            }
        }
        
        recalculateRealtimeCountdowns(at: now)
        AppDelegate.shared?.updateStatusItemTitle()
    }
    
    private func recalculateRealtimeCountdowns(at now: Date) {
        for acc in accounts {
            var groupStatuses: [ModelGroupRuntimeStatus] = []
            
            for grp in acc.modelGroups {
                let wQuota = QuotaWindowInfo(
                    title: grp.effectiveWeeklyTitle,
                    percentage: grp.weeklyPct,
                    resetDescription: grp.weeklyDescription.isEmpty ? "正在与官方接口核对..." : grp.weeklyDescription,
                    isDisabled: grp.weeklyDisabled ?? false
                )
                
                let fQuota: QuotaWindowInfo?
                if grp.hasFiveHourQuota ?? true {
                    fQuota = QuotaWindowInfo(
                        title: grp.effectiveFiveHourTitle,
                        percentage: grp.fiveHourPct,
                        resetDescription: grp.fiveHourDescription.isEmpty ? "正在与官方接口核对..." : grp.fiveHourDescription,
                        isDisabled: grp.fiveHourDisabled ?? false
                    )
                } else {
                    fQuota = nil
                }
                
                groupStatuses.append(ModelGroupRuntimeStatus(
                    id: grp.id,
                    name: grp.name,
                    weeklyQuota: wQuota,
                    fiveHourQuota: fQuota
                ))
            }
            
            let isLocalIde = acc.provider == .google && acc.apiKey.isEmpty
            let isLocalCodex = acc.provider == .codex && acc.apiKey.isEmpty
            let isConn: Bool
            let msg: String
            
            if let override = accountConnectionOverride[acc.id] {
                isConn = override.isConnected
                msg = override.message
            } else if isLocalIde {
                isConn = isIdeConnected
                msg = acc.sourceHint ?? (isIdeConnected ? "IDE 实时直连" : "等待 IDE 启动")
            } else if isLocalCodex {
                isConn = true
                msg = acc.sourceHint ?? "Codex 本地直连"
            } else if acc.provider == .google && !acc.apiKey.isEmpty {
                let firstGrpDesc = acc.modelGroups.first?.weeklyDescription ?? ""
                let isOk = !firstGrpDesc.contains("连接异常") && !firstGrpDesc.contains("失败")
                isConn = isOk
                msg = isOk ? "API Key 在线" : "连接失败"
            } else {
                isConn = !acc.apiKey.isEmpty
                msg = "API Key 授权"
            }
            
            self.statuses[acc.id] = AccountRuntimeStatus(
                id: acc.id,
                isConnected: isConn,
                message: msg,
                groups: groupStatuses,
                lastUpdated: now
            )
        }
    }
    
    private func buildCodexDisplayName(planType: String, t3DisplayName: String?) -> String {
        let rawPlan = planType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let displayPlan: String
        if rawPlan == "prolite" {
            displayPlan = "Pro Lite"
        } else if !rawPlan.isEmpty {
            displayPlan = rawPlan.capitalized
        } else {
            displayPlan = "Free"
        }
        let cleanT3 = (t3DisplayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanT3.isEmpty {
            if cleanT3.lowercased().contains(displayPlan.lowercased()) {
                return cleanT3
            }
            return "\(cleanT3) · \(displayPlan)"
        }
        return "OpenAI Codex (\(displayPlan))"
    }
    
    private func isAutoManagedCodexName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return trimmed.lowercased().contains("codex")
    }
    
    private func buildGoogleDisplayName(tier: String?, t3DisplayName: String?) -> String {
        let cleanTier = (tier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanT3 = (t3DisplayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanT3.isEmpty && !cleanTier.isEmpty {
            return "\(cleanT3) · \(cleanTier)"
        }
        if !cleanT3.isEmpty {
            return cleanT3
        }
        return cleanTier.isEmpty ? "Google AI" : cleanTier
    }
    
    private func isAutoManagedGoogleName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return trimmed.contains("Google AI")
            || trimmed.contains("Antigravity")
            || trimmed.contains("agy")
            || trimmed == "Google (Gemini)"
            || trimmed == "T3 Antigravity"
    }
    
    private func buildModelGroups(from live: LiveQuotaResult, now: Date) -> [ModelGroupQuota] {
        var updatedGroups: [ModelGroupQuota] = []
        for rpcGroup in live.groups {
            let gNameLower = rpcGroup.displayName.lowercased()
            let targetGroupId: String
            let targetGroupName: String
            let wTitle: String
            
            if gNameLower.contains("argon") {
                targetGroupId = "gemini_argon"
                targetGroupName = "Gemini 4 Argon"
                wTitle = "Gemini 4 Argon 剩余周额度"
            } else if gNameLower.contains("claude") || gNameLower.contains("gpt") || gNameLower.contains("3p") {
                targetGroupId = "claude_gpt"
                targetGroupName = "Claude 和 GPT 模型"
                wTitle = "剩余周额度"
            } else if gNameLower.contains("gemini") {
                targetGroupId = "gemini"
                targetGroupName = "Gemini 模型"
                wTitle = "剩余周额度"
            } else {
                targetGroupId = rpcGroup.displayName
                    .lowercased()
                    .replacingOccurrences(of: " ", with: "_")
                targetGroupName = rpcGroup.displayName
                wTitle = "剩余周额度"
            }
            
            var weeklyBucket = rpcGroup.buckets.first { $0.window.lowercased().contains("week") }
            let fiveHourBucket = rpcGroup.buckets.first { $0.window.lowercased().contains("5h") }
            
            if weeklyBucket == nil && fiveHourBucket == nil && !rpcGroup.buckets.isEmpty {
                weeklyBucket = rpcGroup.buckets[0]
            }
            
            let hasFiveHour = fiveHourBucket != nil
            let wDisabled = weeklyBucket?.isDisabled ?? false
            let fDisabled = fiveHourBucket?.isDisabled ?? false
            let wPct = wDisabled ? 0 : (weeklyBucket?.percentage ?? 100)
            let fPct = fDisabled ? 0 : (fiveHourBucket?.percentage ?? 100)
            let wDate = weeklyBucket?.resetTime ?? now.addingTimeInterval(7 * 86400)
            let fDate = fiveHourBucket?.resetTime ?? now.addingTimeInterval(5 * 3600)
            let wDesc = weeklyBucket?.localizedDescription ?? ""
            let fDesc = fiveHourBucket?.localizedDescription ?? ""
            
            updatedGroups.append(ModelGroupQuota(
                id: targetGroupId,
                name: targetGroupName,
                weeklyPct: wPct,
                fiveHourPct: fPct,
                weeklyDisabled: wDisabled,
                fiveHourDisabled: fDisabled,
                weeklyResetTarget: wDate,
                fiveHourResetTarget: fDate,
                weeklyDescription: wDesc,
                fiveHourDescription: fDesc,
                weeklyTitle: wTitle,
                fiveHourTitle: "剩余 5 小时限额",
                hasFiveHourQuota: hasFiveHour
            ))
        }
        return updatedGroups
    }
    
    func addAccount(name: String, email: String, provider: ProviderType, apiKey: String) {
        let now = Date()
        var finalName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if finalName.isEmpty {
            if provider == .google {
                if apiKey.isEmpty {
                    finalName = !email.isEmpty ? "Google (\(email))" : "Google AI Pro (IDE)"
                } else {
                    finalName = !email.isEmpty ? "Gemini API (\(email))" : "Google Gemini API"
                }
            } else {
                finalName = provider.rawValue
            }
        }
        
        var groups: [ModelGroupQuota] = []
        if provider == .google {
            if apiKey.isEmpty {
                // IDE 直连/切换账号预设模型组
                groups = [
                    ModelGroupQuota(
                        id: "gemini",
                        name: "Gemini 模型",
                        weeklyPct: 100,
                        fiveHourPct: 100,
                        weeklyResetTarget: now.addingTimeInterval(7 * 86400),
                        fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                        weeklyDescription: "等待在 Antigravity 中切换登录此账号...",
                        fiveHourDescription: "等待在 Antigravity 中切换登录此账号...",
                        weeklyTitle: "剩余周额度",
                        fiveHourTitle: "剩余 5 小时限额",
                        hasFiveHourQuota: true
                    ),
                    ModelGroupQuota(
                        id: "claude_gpt",
                        name: "Claude 和 GPT 模型",
                        weeklyPct: 100,
                        fiveHourPct: 100,
                        weeklyResetTarget: now.addingTimeInterval(7 * 86400),
                        fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                        weeklyDescription: "等待在 Antigravity 中切换登录此账号...",
                        fiveHourDescription: "等待在 Antigravity 中切换登录此账号...",
                        weeklyTitle: "剩余周额度",
                        fiveHourTitle: "剩余 5 小时限额",
                        hasFiveHourQuota: true
                    ),
                    ModelGroupQuota(
                        id: "gemini_argon",
                        name: "Gemini 4 Argon",
                        weeklyPct: 100,
                        fiveHourPct: 100,
                        weeklyResetTarget: now.addingTimeInterval(7 * 86400),
                        fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                        weeklyDescription: "等待在 Antigravity 中切换登录此账号...",
                        fiveHourDescription: "等待在 Antigravity 中切换登录此账号...",
                        weeklyTitle: "Gemini 4 Argon 剩余周额度",
                        fiveHourTitle: "剩余 5 小时限额",
                        hasFiveHourQuota: false
                    )
                ]
            } else {
                // Google AI Studio API Key 账号
                groups = [
                    ModelGroupQuota(
                        id: "gemini_api",
                        name: "Gemini API (Google AI Studio)",
                        weeklyPct: 100,
                        fiveHourPct: 100,
                        weeklyResetTarget: now.addingTimeInterval(30 * 86400),
                        fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                        weeklyDescription: "正在连接 Google AI Studio...",
                        fiveHourDescription: "API 密钥权限核对中...",
                        weeklyTitle: "模型库与网络延迟",
                        fiveHourTitle: "API 密钥调用权限",
                        hasFiveHourQuota: true
                    )
                ]
            }
        } else if provider == .codex {
            groups = [
                ModelGroupQuota(
                    id: "codex_quota",
                    name: "Codex 模型用量",
                    weeklyPct: 0,
                    fiveHourPct: 100,
                    weeklyDisabled: false,
                    fiveHourDisabled: true,
                    weeklyResetTarget: now.addingTimeInterval(30 * 86400),
                    fiveHourResetTarget: now,
                    weeklyDescription: apiKey.isEmpty ? "正在与 Codex 客户端核对..." : "OpenAI API 待测试",
                    fiveHourDescription: "普通调用权限正常",
                    weeklyTitle: "剩余周期限额",
                    fiveHourTitle: "调用权限与用量",
                    hasFiveHourQuota: true
                )
            ]
        } else if provider == .zhipu {
            groups = [
                ModelGroupQuota(
                    id: "zhipu_tokens",
                    name: "智谱 GLM 模型用量",
                    weeklyPct: 100,
                    fiveHourPct: 100,
                    weeklyResetTarget: now.addingTimeInterval(30 * 86400),
                    fiveHourResetTarget: now.addingTimeInterval(5 * 3600),
                    weeklyDescription: "Token 余额监控正常。",
                    fiveHourDescription: "并发请求数在合理限度内。",
                    weeklyTitle: "剩余周额度",
                    fiveHourTitle: "剩余 5 小时限额",
                    hasFiveHourQuota: true
                )
            ]
        }
        
        var finalEmail = email
        if provider == .codex && email.isEmpty {
            finalEmail = CodexService.shared.readAuthJsonInfo().email ?? ""
        }
        
        let newAcc = Account(
            name: finalName,
            email: finalEmail,
            provider: provider,
            apiKey: apiKey,
            isEnabled: true,
            createdAt: now,
            modelGroups: groups
        )
        
        accounts.append(newAcc)
        ConfigManager.shared.accounts = accounts
        recalculateRealtimeCountdowns(at: now)
        Task {
            await self.fetchRealtimeQuota()
        }
    }
    
    func deleteAccount(id: UUID) {
        accounts.removeAll { $0.id == id }
        statuses.removeValue(forKey: id)
        ConfigManager.shared.accounts = accounts
        recalculateRealtimeCountdowns(at: Date())
    }
    
    func moveAccount(fromIndex: Int, toIndex: Int) {
        guard fromIndex != toIndex,
              fromIndex >= 0, fromIndex < accounts.count,
              toIndex >= 0, toIndex < accounts.count else {
            return
        }
        let item = accounts.remove(at: fromIndex)
        accounts.insert(item, at: toIndex)
        ConfigManager.shared.accounts = accounts
    }
    
    func testNewAccountConnection() async {
        isTestingConnection = true
        testResultMsg = nil
        let key = newAccountApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = newAccountProvider
        
        if provider == .google {
            if key.isEmpty {
                if let live = await LocalIDEService.shared.fetchQuota() {
                    let emailStr = live.userEmail.map { "（当前已登录账号: \($0)）" } ?? ""
                    isTestingConnection = false
                    testResultMsg = "✅ 本地 IDE 语言服务连接正常！\(emailStr)"
                } else {
                    isTestingConnection = false
                    testResultMsg = "🟡 未检测到运行中的 IDE 语言服务，请确保 Antigravity 已打开"
                }
            } else {
                let res = await GeminiService.shared.checkConnection(apiKey: key)
                isTestingConnection = false
                testResultMsg = res.isConnected ? "✅ 连接成功！检测到 \(res.modelsCount) 个可用模型 (延迟 \(res.latencyMs)ms)" : "❌ 连接失败: \(res.message)"
            }
        } else if provider == .codex {
            if key.isEmpty {
                if let res = await CodexService.shared.fetchQuota() {
                    isTestingConnection = false
                    testResultMsg = "✅ 连接成功！检测到本地 Codex（\(res.planType.capitalized) 账号: \(res.email)），周期额度剩余 \(res.primaryRemainingPct)%"
                } else {
                    isTestingConnection = false
                    testResultMsg = "❌ 未检测到运行中的本地 Codex，请确保已安装并在终端运行过 codex login"
                }
            } else {
                let res = await CodexService.shared.checkOpenAIKey(apiKey: key)
                isTestingConnection = false
                testResultMsg = res.isConnected ? "✅ \(res.message)" : "❌ \(res.message)"
            }
        } else if provider == .zhipu {
            let res = await ZhipuService.shared.fetchQuotaDetail(apiKey: key)
            isTestingConnection = false
            if res.isConnected {
                let w = res.weeklyQuota?.remainingPct ?? 100
                let f = res.fiveHourQuota?.remainingPct ?? 100
                testResultMsg = "✅ 连接成功！周额度剩余 \(w)%，5小时限额剩余 \(f)%"
            } else {
                testResultMsg = "❌ 连接失败: \(res.message)"
            }
        } else {
            isTestingConnection = false
            testResultMsg = "✅ 自定义密钥格式已记录"
        }
    }
    
    func saveGlobalSettings() {
        ConfigManager.shared.refreshInterval = refreshInterval
        ConfigManager.shared.statusDisplayMode = statusDisplayMode
        setupRealtimeTimer()
        syncTelemetryTimerState()
        AppDelegate.shared?.updateStatusItemTitle()
    }
}
