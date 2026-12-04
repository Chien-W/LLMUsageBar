import SwiftUI

/// 监控概览页中的紧凑型 T3 Code 实时速率 + 本机网络上下行速率卡片
struct T3TelemetryBannerCard: View {
    let snapshot: T3TelemetrySnapshot?
    let networkStats: NetworkSpeedStats
    let onOpenDetail: () -> Void
    
    @Environment(\.colorScheme) var colorScheme
    private var isDark: Bool { colorScheme == .dark }
    
    private var cardBackground: Color {
        isDark ? Color(NSColor.controlBackgroundColor).opacity(0.85) : Color(NSColor.controlBackgroundColor)
    }
    
    private var borderColor: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.accentColor)
                
                Text("T3 Code 实时速率")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Color(NSColor.labelColor))
                
                if let snap = snapshot, !snap.activeTurns.isEmpty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color(red: 0.20, green: 0.82, blue: 0.40))
                            .frame(width: 6, height: 6)
                        Text("运行中 (\(snap.activeTurns.count))")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.12))
                    .cornerRadius(4)
                } else if let snap = snapshot, snap.totalTurns24h > 0 {
                    Text("今日 \(snap.totalTurns24h) 轮")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color(NSColor.windowBackgroundColor).opacity(0.8))
                        .cornerRadius(4)
                }
                
                Spacer()
                
                Button(action: onOpenDetail) {
                    HStack(spacing: 2) {
                        Text("明细")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }
            
            if let snap = snapshot, snap.isInstalled, let turn = snap.primaryDisplayTurn {
                HStack(spacing: 8) {
                    // 上行 Token 速率
                    metricBox(
                        arrow: "arrow.up.circle.fill",
                        arrowColor: .blue,
                        label: "上行 Input",
                        rateText: "\(T3TelemetryService.formatRate(turn.effectiveInputTokPerSec)) tok/s",
                        subText: turn.inputTokens > 0
                            ? "\(T3TelemetryService.formatTokens(turn.inputTokens)) · 缓存 \(turn.cacheHitPct)%"
                            : "等待上行统计"
                    )
                    
                    // 下行 Token 速率
                    metricBox(
                        arrow: "arrow.down.circle.fill",
                        arrowColor: Color(red: 0.20, green: 0.82, blue: 0.40),
                        label: "下行 Output",
                        rateText: "\(turn.isEstimated ? "~" : "")\(T3TelemetryService.formatRate(turn.effectiveOutputTokPerSec)) tok/s",
                        subText: "\(T3TelemetryService.formatTokens(turn.outputTokens)) · \(T3TelemetryService.formatDuration(turn.durationSec))"
                    )
                }
                
                HStack(spacing: 6) {
                    Text("\(turn.instanceDisplayName) · \(turn.model)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    
                    Spacer()
                    
                    Text(turn.isRunning ? "实时采样中" : "最近完成轮次")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.tertiaryLabelColor))
                }
            } else {
                Text("暂无最近 T3 Code 对话吞吐记录，开始对话后将自动采集。")
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
            }
            
            // 下方嵌入：本机网络实时上下行速率条
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "network")
                        .font(.system(size: 10))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                    Text("网络")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                }
                
                Spacer(minLength: 4)
                
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.orange)
                    Text(NetworkSpeedStats.formatDetailedRate(networkStats.uploadBytesPerSec))
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundColor(Color(NSColor.labelColor))
                }
                
                Text("·")
                    .foregroundColor(Color(NSColor.tertiaryLabelColor))
                
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                    Text(NetworkSpeedStats.formatDetailedRate(networkStats.downloadBytesPerSec))
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundColor(Color(NSColor.labelColor))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isDark ? Color.black.opacity(0.25) : Color(NSColor.windowBackgroundColor).opacity(0.75))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(borderColor, lineWidth: 0.7)
                    )
            )
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(borderColor, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.25 : 0.05), radius: 4, x: 0, y: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenDetail)
    }
    
    private func metricBox(arrow: String, arrowColor: Color, label: String, rateText: String, subText: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: arrow)
                    .font(.system(size: 10))
                    .foregroundColor(arrowColor)
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
            }
            
            Text(rateText)
                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                .foregroundColor(Color(NSColor.labelColor))
            
            Text(subText)
                .font(.system(size: 9.5))
                .foregroundColor(Color(NSColor.secondaryLabelColor))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isDark ? Color.black.opacity(0.25) : Color(NSColor.windowBackgroundColor).opacity(0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(borderColor, lineWidth: 0.7)
                )
        )
    }
}

/// 完整的 T3 Code 实时速率与上下行吞吐页面
struct TelemetryView: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.colorScheme) var colorScheme
    
    private var isDark: Bool { colorScheme == .dark }
    private var cardBg: Color {
        isDark ? Color(NSColor.controlBackgroundColor).opacity(0.85) : Color(NSColor.controlBackgroundColor)
    }
    private var innerBg: Color {
        isDark ? Color.black.opacity(0.26) : Color(NSColor.windowBackgroundColor).opacity(0.75)
    }
    private var borderColor: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }
    
    var body: some View {
        let snap = state.t3Telemetry
        
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题与刷新状态
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.accentColor)
                    Text("T3 Code 上下行速率")
                        .font(.system(size: 13, weight: .bold))
                }
                
                Spacer()
                
                if let s = snap, !s.activeTurns.isEmpty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color(red: 0.20, green: 0.82, blue: 0.40))
                            .frame(width: 6, height: 6)
                        Text("2s 实时刷新中")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Color.green.opacity(0.12))
                    .cornerRadius(4)
                } else {
                    Button(action: {
                        state.refreshT3Telemetry()
                    }) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10))
                            Text("刷新")
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            
            if let snap = snap, snap.isInstalled {
                // 0. 本机网络实时上下行速率
                VStack(alignment: .leading, spacing: 8) {
                    Text("🌐 本机网络实时速率")
                        .font(.system(size: 11.5, weight: .bold))
                    
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(.orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("上传速率")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                                Text(NetworkSpeedStats.formatDetailedRate(state.networkStats.uploadBytesPerSec))
                                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(innerBg)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(borderColor, lineWidth: 0.7))
                        )
                        
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("下载速率")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                                Text(NetworkSpeedStats.formatDetailedRate(state.networkStats.downloadBytesPerSec))
                                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(innerBg)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(borderColor, lineWidth: 0.7))
                        )
                    }
                }
                .padding(11)
                .background(cardSurface)
                
                // 1. 当前活跃或最新轮次仪表盘
                if !snap.activeTurns.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("⚡ 正在运行的任务 (\(snap.activeTurns.count))")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(Color(NSColor.labelColor))
                        
                        ForEach(snap.activeTurns) { turn in
                            turnRow(turn: turn)
                        }
                    }
                    .padding(11)
                    .background(cardSurface)
                }
                
                // 2. 24小时各实例平均上下行吞吐汇总
                if !snap.instanceSummaries24h.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("📊 最近 24 小时各引擎吞吐")
                                .font(.system(size: 11.5, weight: .bold))
                            Spacer()
                            Text("总计 \(snap.totalTurns24h) 轮")
                                .font(.system(size: 10))
                                .foregroundColor(Color(NSColor.secondaryLabelColor))
                        }
                        
                        ForEach(snap.instanceSummaries24h) { item in
                            instanceSummaryRow(item: item)
                        }
                    }
                    .padding(11)
                    .background(cardSurface)
                }
                
                // 3. 最近完成轮次速率明细
                if !snap.recentTurns.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("🕒 最近轮次明细")
                            .font(.system(size: 11.5, weight: .bold))
                        
                        ForEach(snap.recentTurns.prefix(10)) { turn in
                            turnRow(turn: turn)
                        }
                    }
                    .padding(11)
                    .background(cardSurface)
                } else if snap.activeTurns.isEmpty {
                    emptyPlaceholder(text: "T3 Code 已就绪，暂无带 Token 统计的对话轮次记录。")
                }
            } else {
                emptyPlaceholder(text: "未检测到本地 T3 Code 数据目录 (~/.t3/userdata/statev2.sqlite)。")
            }
        }
    }
    
    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(cardBg)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(borderColor, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.04), radius: 3, x: 0, y: 1)
    }
    
    private func instanceSummaryRow(item: T3InstanceThroughputSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(item.hasRunningTurn ? Color(red: 0.20, green: 0.82, blue: 0.40) : Color.blue.opacity(0.65))
                    .frame(width: 6, height: 6)
                Text(item.displayName)
                    .font(.system(size: 11.5, weight: .bold))
                Text("(\(item.turnCount) 轮)")
                    .font(.system(size: 10))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                Spacer()
                Text(item.latestModel)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                    .lineLimit(1)
            }
            
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    Text("↑ 均")
                        .font(.system(size: 10))
                        .foregroundColor(.blue)
                    Text("\(T3TelemetryService.formatRate(item.avgInputTokPerSec)) tok/s")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                    Text("(\(T3TelemetryService.formatTokens(item.totalInputTokens)))")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                }
                
                Spacer()
                
                HStack(spacing: 3) {
                    Text("↓ 均")
                        .font(.system(size: 10))
                        .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                    Text("\(T3TelemetryService.formatRate(item.avgOutputTokPerSec)) tok/s")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                    Text("(\(T3TelemetryService.formatTokens(item.totalOutputTokens)))")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                }
            }
        }
        .padding(8.5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(innerBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(borderColor, lineWidth: 0.7)
                )
        )
    }
    
    private func turnRow(turn: T3TurnTelemetry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text(turn.instanceDisplayName)
                    .font(.system(size: 11, weight: .bold))
                Text("·")
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                Text(turn.model)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                    .lineLimit(1)
                    .truncationMode(.tail)
                
                Spacer()
                
                if turn.isRunning {
                    Text("进行中 \(T3TelemetryService.formatDuration(turn.durationSec))")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                } else {
                    Text("\(formatClock(turn.startedAt)) · \(T3TelemetryService.formatDuration(turn.durationSec))")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                }
            }
            
            HStack(spacing: 8) {
                // 上行
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.blue)
                    Text("\(T3TelemetryService.formatRate(turn.effectiveInputTokPerSec))/s")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                    Text("(\(T3TelemetryService.formatTokens(turn.inputTokens)) · 缓\(turn.cacheHitPct)%)")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .lineLimit(1)
                }
                
                Spacer(minLength: 4)
                
                // 下行
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                    Text("\(turn.isEstimated ? "~" : "")\(T3TelemetryService.formatRate(turn.effectiveOutputTokPerSec))/s")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                    Text("(\(T3TelemetryService.formatTokens(turn.outputTokens)))")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .lineLimit(1)
                }
            }
        }
        .padding(8.5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(innerBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(turn.isRunning ? Color.green.opacity(0.45) : borderColor, lineWidth: turn.isRunning ? 1 : 0.7)
                )
        )
    }
    
    private func emptyPlaceholder(text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(Color(NSColor.secondaryLabelColor))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(cardSurface)
    }
    
    private func formatClock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}
