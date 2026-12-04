import SwiftUI

private struct CardFramePreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

@MainActor
final class OverviewDragState: ObservableObject {
    static let shared = OverviewDragState()
    var cardFrames: [UUID: CGRect] = [:]
    @Published var draggingId: UUID? = nil
    var initialDragMidY: CGFloat? = nil
    @Published var dragTranslationY: CGFloat = 0
}

struct OverviewView: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject private var dragState = OverviewDragState.shared
    @Environment(\.colorScheme) var colorScheme
    
    var body: some View {
        VStack(spacing: 12) {
            // T3 Code 实时上下行 token/s + 网络上下行速率摘要卡片（置于顶部，打开即见当前速率）
            T3TelemetryBannerCard(snapshot: state.t3Telemetry, networkStats: state.networkStats) {
                state.selectedTab = .telemetry
            }
            
            // 循环呈现各个独立账号卡片（支持按住拖拽上下调整顺序并持久化）
            ForEach(state.accounts) { acc in
                let isDragging = dragState.draggingId == acc.id
                let visualOffsetY = computeVisualOffsetY(for: acc.id)
                
                AccountCardView(
                    account: acc,
                    status: state.statuses[acc.id],
                    isDragging: isDragging,
                    showDragHandle: state.accounts.count > 1,
                    onRefresh: {
                        Task {
                            await state.refreshAll()
                        }
                    }
                )
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: CardFramePreferenceKey.self,
                            value: [acc.id: geo.frame(in: .named("overviewStack"))]
                        )
                    }
                )
                .offset(y: isDragging ? visualOffsetY : 0)
                .zIndex(isDragging ? 100 : 0)
                .gesture(dragGesture(for: acc))
            }
            
            // 底部实时校准状态栏
            HStack {
                HStack(spacing: 5) {
                    Circle()
                        .fill(state.isIdeConnected ? Color(red: 0.20, green: 0.82, blue: 0.40) : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(state.ideConnectionStatusText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                
                Spacer()
                
                if state.accounts.count > 1 {
                    Text("可拖拽调序")
                        .font(.system(size: 9.5))
                        .foregroundColor(Color(NSColor.tertiaryLabelColor))
                }
                
                Button(action: {
                    Task {
                        await state.refreshAll()
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .rotationEffect(.degrees(state.isRefreshing ? 360 : 0))
                            .animation(state.isRefreshing ? Animation.linear(duration: 1).repeatForever(autoreverses: false) : .default, value: state.isRefreshing)
                        Text(state.isRefreshing ? "核对中..." : "立即刷新")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(state.isRefreshing)
            }
            .padding(.top, 4)
            .padding(.horizontal, 2)
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.84), value: state.accounts.map(\.id))
        .coordinateSpace(name: "overviewStack")
        .onPreferenceChange(CardFramePreferenceKey.self) { newFrames in
            dragState.cardFrames = newFrames
        }
    }
    
    private func computeVisualOffsetY(for accountId: UUID) -> CGFloat {
        guard dragState.draggingId == accountId,
              let startMidY = dragState.initialDragMidY,
              let currentMidY = dragState.cardFrames[accountId]?.midY else {
            return 0
        }
        let desiredMidY = startMidY + dragState.dragTranslationY
        return desiredMidY - currentMidY
    }
    
    private func dragGesture(for account: Account) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("overviewStack"))
            .onChanged { value in
                guard state.accounts.count > 1 else { return }
                
                if dragState.draggingId != account.id {
                    dragState.draggingId = account.id
                    dragState.initialDragMidY = dragState.cardFrames[account.id]?.midY
                }
                
                dragState.dragTranslationY = value.translation.height
                
                guard let startMidY = dragState.initialDragMidY,
                      let currentIndex = state.accounts.firstIndex(where: { $0.id == account.id }) else {
                    return
                }
                
                let desiredMidY = startMidY + dragState.dragTranslationY
                
                // 向下交换（依据邻居卡片中心线，避免高度不一致时产生来回抖动）
                if currentIndex + 1 < state.accounts.count {
                    let nextId = state.accounts[currentIndex + 1].id
                    if let nextFrame = dragState.cardFrames[nextId], desiredMidY > nextFrame.midY {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                            state.moveAccount(fromIndex: currentIndex, toIndex: currentIndex + 1)
                        }
                        return
                    }
                }
                
                // 向上交换
                if currentIndex - 1 >= 0 {
                    let prevId = state.accounts[currentIndex - 1].id
                    if let prevFrame = dragState.cardFrames[prevId], desiredMidY < prevFrame.midY {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                            state.moveAccount(fromIndex: currentIndex, toIndex: currentIndex - 1)
                        }
                        return
                    }
                }
            }
            .onEnded { _ in
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    dragState.draggingId = nil
                    dragState.initialDragMidY = nil
                    dragState.dragTranslationY = 0
                }
            }
    }
}
