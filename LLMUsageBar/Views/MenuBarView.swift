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

/// 全边缘与四角拖拽缩放浮层（仅未锁定状态启用；自动匹配 macOS 原生缩放光标）
struct WindowEdgeResizeOverlay: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        EdgeResizeOverlayNSView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

final class EdgeResizeOverlayNSView: NSView {
    enum ResizeEdge {
        case none
        case left, right, top, bottom
        case topLeft, topRight, bottomLeft, bottomRight
    }
    
    private static let nwseCursor: NSCursor = {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/Resources/cursors/resizenorthwestsoutheast/cursor.pdf"
        if let img = NSImage(contentsOfFile: path) {
            return NSCursor(image: img, hotSpot: NSPoint(x: 11, y: 11))
        }
        return .crosshair
    }()
    
    private static let neswCursor: NSCursor = {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/Resources/cursors/resizenortheastsouthwest/cursor.pdf"
        if let img = NSImage(contentsOfFile: path) {
            return NSCursor(image: img, hotSpot: NSPoint(x: 11, y: 11))
        }
        return .crosshair
    }()
    
    private var trackingArea: NSTrackingArea?
    private var activeEdge: ResizeEdge = .none
    private var isHoveringEdge: Bool = false
    private var initialMouseLocation: NSPoint = .zero
    private var initialFrame: NSRect = .zero
    
    private let edgeThickness: CGFloat = 7.0
    private let topEdgeThickness: CGFloat = 6.0
    private let cornerExtent: CGFloat = 11.0
    private let bottomRightCornerExtent: CGFloat = 18.0
    
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && isHoveringEdge {
            isHoveringEdge = false
            NSCursor.arrow.set()
        }
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        window?.invalidateCursorRects(for: self)
    }
    
    override func layout() {
        super.layout()
        window?.invalidateCursorRects(for: self)
    }
    
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }
    
    private func edgeRegion(for pt: NSPoint) -> ResizeEdge {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0, bounds.contains(pt) else { return .none }
        
        if pt.x >= w - bottomRightCornerExtent && pt.y <= bottomRightCornerExtent {
            return .bottomRight
        }
        if pt.x <= cornerExtent && pt.y <= cornerExtent {
            return .bottomLeft
        }
        if pt.x >= w - cornerExtent && pt.y >= h - cornerExtent {
            return .topRight
        }
        if pt.x <= cornerExtent && pt.y >= h - cornerExtent {
            return .topLeft
        }
        
        if pt.x <= edgeThickness { return .left }
        if pt.x >= w - edgeThickness { return .right }
        if pt.y <= edgeThickness { return .bottom }
        if pt.y >= h - topEdgeThickness { return .top }
        return .none
    }
    
    private func cursor(for edge: ResizeEdge) -> NSCursor? {
        switch edge {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        case .topLeft, .bottomRight: return Self.nwseCursor
        case .topRight, .bottomLeft: return Self.neswCursor
        case .none: return nil
        }
    }
    
    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPt = convert(point, from: superview)
        return edgeRegion(for: localPt) != .none ? self : nil
    }
    
    override func resetCursorRects() {
        let w = bounds.width
        let h = bounds.height
        guard w > bottomRightCornerExtent * 2, h > bottomRightCornerExtent * 2 else { return }
        
        addCursorRect(NSRect(x: 0, y: 0, width: cornerExtent, height: cornerExtent), cursor: Self.neswCursor)
        addCursorRect(NSRect(x: w - bottomRightCornerExtent, y: 0, width: bottomRightCornerExtent, height: bottomRightCornerExtent), cursor: Self.nwseCursor)
        addCursorRect(NSRect(x: 0, y: h - cornerExtent, width: cornerExtent, height: cornerExtent), cursor: Self.nwseCursor)
        addCursorRect(NSRect(x: w - cornerExtent, y: h - cornerExtent, width: cornerExtent, height: cornerExtent), cursor: Self.neswCursor)
        
        addCursorRect(NSRect(x: 0, y: cornerExtent, width: edgeThickness, height: h - cornerExtent * 2), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: w - edgeThickness, y: bottomRightCornerExtent, width: edgeThickness, height: h - cornerExtent - bottomRightCornerExtent), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: cornerExtent, y: 0, width: w - cornerExtent - bottomRightCornerExtent, height: edgeThickness), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: cornerExtent, y: h - topEdgeThickness, width: w - cornerExtent * 2, height: topEdgeThickness), cursor: .resizeUpDown)
    }
    
    override func cursorUpdate(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        if let cur = cursor(for: edgeRegion(for: localPt)) {
            isHoveringEdge = true
            cur.set()
        } else {
            if isHoveringEdge {
                isHoveringEdge = false
                NSCursor.arrow.set()
            }
            super.cursorUpdate(with: event)
        }
    }
    
    override func mouseMoved(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        if let cur = cursor(for: edgeRegion(for: localPt)) {
            isHoveringEdge = true
            cur.set()
        } else if isHoveringEdge {
            isHoveringEdge = false
            NSCursor.arrow.set()
        }
    }
    
    override func mouseExited(with event: NSEvent) {
        if activeEdge == .none && isHoveringEdge {
            isHoveringEdge = false
            NSCursor.arrow.set()
        }
    }
    
    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        let localPt = convert(event.locationInWindow, from: nil)
        activeEdge = edgeRegion(for: localPt)
        guard activeEdge != .none else { return }
        initialMouseLocation = NSEvent.mouseLocation
        initialFrame = win.frame
        cursor(for: activeEdge)?.set()
    }
    
    override func mouseDragged(with event: NSEvent) {
        guard let win = window, activeEdge != .none, initialFrame != .zero else { return }
        cursor(for: activeEdge)?.set()
        
        let current = NSEvent.mouseLocation
        let dx = current.x - initialMouseLocation.x
        let dy = current.y - initialMouseLocation.y
        
        let minW = max(340, win.minSize.width)
        let maxW = min(720, win.maxSize.width > 0 ? win.maxSize.width : 720)
        let minH = max(280, win.minSize.height)
        let maxH = min(1100, win.maxSize.height > 0 ? win.maxSize.height : 1100)
        
        var newFrame = initialFrame
        
        switch activeEdge {
        case .right, .topRight, .bottomRight:
            newFrame.size.width = max(minW, min(maxW, initialFrame.width + dx))
        case .left, .topLeft, .bottomLeft:
            let w = max(minW, min(maxW, initialFrame.width - dx))
            newFrame.origin.x = initialFrame.maxX - w
            newFrame.size.width = w
        case .top, .bottom, .none:
            break
        }
        
        switch activeEdge {
        case .top, .topLeft, .topRight:
            let maxVisibleH = (win.screen?.visibleFrame.maxY ?? .greatestFiniteMagnitude) - initialFrame.origin.y
            newFrame.size.height = max(minH, min(min(maxH, maxVisibleH), initialFrame.height + dy))
        case .bottom, .bottomLeft, .bottomRight:
            let h = max(minH, min(maxH, initialFrame.height - dy))
            newFrame.origin.y = initialFrame.maxY - h
            newFrame.size.height = h
        case .left, .right, .none:
            break
        }
        
        win.setFrame(newFrame, display: true)
        ConfigManager.shared.panelWidth = Double(newFrame.width)
        ConfigManager.shared.panelHeight = Double(newFrame.height)
    }
    
    override func mouseUp(with event: NSEvent) {
        activeEdge = .none
        window?.invalidateCursorRects(for: self)
    }
}

struct MenuBarView: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.colorScheme) var colorScheme
    
    private var isDark: Bool { colorScheme == .dark }
    
    var body: some View {
        VStack(spacing: 0) {
            // 顶部导航栏（整块空白区域均可拖拽移动窗口）
            headerView
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .background(WindowDragHandleView())
                .fixedSize(horizontal: false, vertical: true)
            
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
            
            Divider()
                .opacity(isDark ? 0.25 : 0.5)
            
            // 底部常驻状态与拖拽栏（支持从底部任意空白处拖拽移动窗口）
            footerView
                .padding(.leading, 14)
                .padding(.trailing, state.isPinned ? 14 : 22)
                .padding(.vertical, 8)
                .background(WindowDragHandleView())
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        .overlay {
            if !state.isPinned {
                WindowEdgeResizeOverlay()
            }
        }
    }
    
    private var resizeCornerHandle: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 8.5, weight: .semibold))
            .rotationEffect(.degrees(-45))
            .foregroundColor(Color(NSColor.tertiaryLabelColor))
            .offset(x: 2, y: 2)
            .frame(width: 18, height: 18)
            .allowsHitTesting(false)
    }
    
    private var footerView: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.isIdeConnected ? Color(red: 0.20, green: 0.82, blue: 0.40) : Color.orange)
                .frame(width: 6, height: 6)
            Text(state.ideConnectionStatusText)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(Color(NSColor.secondaryLabelColor))
                .lineLimit(1)
                .truncationMode(.tail)
            
            Spacer(minLength: 4)
            
            Text("上下栏可拖动")
                .font(.system(size: 9.5))
                .foregroundColor(Color(NSColor.tertiaryLabelColor))
            
            Button(action: {
                Task {
                    await state.refreshAll()
                }
            }) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise")
                        .rotationEffect(.degrees(state.isRefreshing ? 360 : 0))
                        .animation(state.isRefreshing ? Animation.linear(duration: 1).repeatForever(autoreverses: false) : .default, value: state.isRefreshing)
                    Text(state.isRefreshing ? "核对中..." : "刷新")
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(state.isRefreshing)
        }
        .contentShape(Rectangle())
        .help("按住顶部栏、底部栏或 Option(⌥)+左键任意位置均可拖动窗口")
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
