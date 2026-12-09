import SwiftUI
import AppKit

/// 用于仅在顶部标题栏区域触发原生窗口拖拽（不干扰下方卡片拖拽或按钮点击）
struct WindowDragHandleView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DraggableHeaderNSView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

final class DraggableHeaderNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

/// 右下角拖拽调节窗口大小的原生视图（固定锁定状态下自动隐藏并禁用）
struct WindowResizeGripView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        ResizeGripNSView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

final class ResizeGripNSView: NSView {
    private var initialMouseLocation: NSPoint = .zero
    private var initialFrame: NSRect = .zero
    
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }
    
    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        initialMouseLocation = NSEvent.mouseLocation
        initialFrame = win.frame
    }
    
    override func mouseDragged(with event: NSEvent) {
        guard let win = window, initialFrame != .zero else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - initialMouseLocation.x
        let dy = current.y - initialMouseLocation.y
        
        let minW = max(340, win.minSize.width)
        let maxW = min(720, win.maxSize.width > 0 ? win.maxSize.width : 720)
        let minH = max(400, win.minSize.height)
        let maxH = min(1100, win.maxSize.height > 0 ? win.maxSize.height : 1100)
        
        let newWidth = max(minW, min(maxW, initialFrame.width + dx))
        let newHeight = max(minH, min(maxH, initialFrame.height - dy))
        let newY = initialFrame.maxY - newHeight
        
        let newFrame = NSRect(x: initialFrame.minX, y: newY, width: newWidth, height: newHeight)
        win.setFrame(newFrame, display: true)
        ConfigManager.shared.panelWidth = Double(newWidth)
        ConfigManager.shared.panelHeight = Double(newHeight)
    }
}

struct MenuBarView: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.colorScheme) var colorScheme
    
    private var isDark: Bool { colorScheme == .dark }
    
    var body: some View {
        VStack(spacing: 0) {
            // 顶部导航栏
            headerView
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)
            
            Divider()
                .opacity(isDark ? 0.25 : 0.5)
            
            // 内容滚动区
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    switch state.selectedTab {
                    case .overview:
                        OverviewView()
                    case .telemetry:
                        TelemetryView()
                    case .accounts:
                        AccountsManageView()
                    case .settings:
                        SettingsView()
                    }
                }
                .padding(14)
            }
        }
        .frame(minWidth: 340, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
        .background(Color(NSColor.windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
        )
        .overlay(alignment: .bottomTrailing) {
            if !state.isPinned {
                resizeCornerHandle
            }
        }
    }
    
    private var resizeCornerHandle: some View {
        ZStack {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 8.5, weight: .semibold))
                .rotationEffect(.degrees(-45))
                .foregroundColor(Color(NSColor.tertiaryLabelColor))
                .offset(x: 2, y: 2)
            WindowResizeGripView()
        }
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
        .help("拖拽右下角或窗口边缘调整大小（锁定后不可缩放）")
    }
    
    private var headerView: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                // 左上角 📌 图钉固定按钮
                Button(action: {
                    state.isPinned.toggle()
                    AppDelegate.shared?.updatePinnedAppearance()
                }) {
                    Image(systemName: state.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11.5, weight: .semibold))
                        .rotationEffect(.degrees(state.isPinned ? 0 : 45))
                        .foregroundColor(state.isPinned ? .white : Color(NSColor.secondaryLabelColor))
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(state.isPinned ? Color.accentColor : Color.primary.opacity(isDark ? 0.08 : 0.05))
                        )
                }
                .buttonStyle(.plain)
                .help(state.isPinned ? "已锁定窗口与尺寸（点击解锁）" : "锁定窗口（不自动关闭且锁定大小）")
                
                HStack(spacing: 5) {
                    Image(systemName: "gauge.with.needle.fill")
                        .font(.system(size: 13.5))
                        .foregroundColor(Color(red: 0.20, green: 0.82, blue: 0.40))
                    Text("AI 用量与额度监控")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Color(NSColor.labelColor))
                }
                
                Spacer()
                
                // 快捷按钮：右上角加号添加新账号
                Button(action: {
                    state.newAccountName = ""
                    state.newAccountEmail = ""
                    state.newAccountApiKey = ""
                    state.isAddingAccount = true
                    state.selectedTab = .accounts
                }) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
                .help("添加新账号")
            }
            .background(WindowDragHandleView())
            
            // 导航切换
            HStack(spacing: 4) {
                ForEach(AppState.TabItem.allCases, id: \.self) { tab in
                    Button(action: {
                        state.selectedTab = tab
                    }) {
                        HStack(spacing: 3) {
                            Image(systemName: tab.iconName)
                                .font(.system(size: 10))
                            Text(tab.rawValue)
                                .font(.system(size: 10.5, weight: state.selectedTab == tab ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .padding(.vertical, 4.5)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity)
                        .background(
                            state.selectedTab == tab
                                ? (isDark ? Color.white.opacity(0.14) : Color.white)
                                : Color.clear
                        )
                        .cornerRadius(6)
                        .shadow(color: state.selectedTab == tab && !isDark ? Color.black.opacity(0.08) : Color.clear, radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(
                        state.selectedTab == tab
                            ? Color(NSColor.labelColor)
                            : Color(NSColor.secondaryLabelColor)
                    )
                }
            }
            .padding(2.5)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)
        }
    }
}
