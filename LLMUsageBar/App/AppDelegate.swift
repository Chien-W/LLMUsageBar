import Cocoa
import SwiftUI

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        var rect = frameRect
        let targetScreen = screen ?? self.screen ?? NSScreen.main
        if let visible = targetScreen?.visibleFrame {
            // 始终保证窗口顶部不被系统菜单栏遮挡
            if rect.maxY > visible.maxY {
                rect.origin.y = visible.maxY - rect.height
            }
            // 防止窗口被拖出屏幕导致找不到抓手
            if rect.maxY < visible.minY + 60 {
                rect.origin.y = visible.minY + 60 - rect.height
            }
            if rect.maxX < visible.minX + 80 {
                rect.origin.x = visible.minX + 80 - rect.width
            }
            if rect.minX > visible.maxX - 80 {
                rect.origin.x = visible.maxX - 80
            }
        }
        return rect
    }
    
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.modifierFlags.contains(.option) {
            performDrag(with: event)
            return
        }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static private(set) var shared: AppDelegate?
    
    var statusItem: NSStatusItem?
    var panel: FloatingPanel?
    
    private var eventMonitor: Any?
    private var lastCloseTimestamp: TimeInterval = 0
    private var hasCustomPanelPosition: Bool = false
    private var isProgrammaticMove: Bool = false
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        
        // 关键：构建标准的 macOS 系统菜单链（包含 Edit -> Copy/Paste 等操作）
        // 彻底解决在 LSUIElement 菜单栏程序中 Cmd+V, Cmd+C, Cmd+A, Cmd+Z 无法响应的问题！
        setupStandardMainMenu()
        
        // 设置为后台常驻模式，不占用 Dock 栏
        NSApp.setActivationPolicy(.accessory)
        
        setupStatusItem()
        setupFloatingPanel()
        
        Task { @MainActor in
            AppState.shared.syncTelemetryTimerState()
        }
    }
    
    /// 注入带有标准编辑快捷键的系统菜单
    private func setupStandardMainMenu() {
        let mainMenu = NSMenu()
        
        // App 顶级菜单
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "关于 AI 用量监控", action: #selector(showAbout), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "退出", action: #selector(terminateApp), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        
        // Edit 菜单（关键：提供系统的 Cut, Copy, Paste, Select All 等快捷键响应链）
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        
        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(undoItem)
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        
        let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        
        editMenu.addItem(cutItem)
        editMenu.addItem(copyItem)
        editMenu.addItem(pasteItem)
        editMenu.addItem(selectAllItem)
        
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        
        NSApp.mainMenu = mainMenu
    }
    
    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem?.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        
        updateStatusItemTitle()
    }
    
    private func setupFloatingPanel() {
        let initialWidth = ConfigManager.shared.panelWidth
        let initialHeight = ConfigManager.shared.panelHeight
        let initialSize = NSSize(width: initialWidth, height: initialHeight)
        let contentRect = NSRect(origin: .zero, size: initialSize)
        let p = FloatingPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isMovable = true
        p.isMovableByWindowBackground = false
        p.minSize = NSSize(width: 340, height: 280)
        p.maxSize = NSSize(width: 720, height: 1100)
        p.delegate = self
        
        let hostingController = NSHostingController(rootView: MenuBarView())
        hostingController.sizingOptions = []
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentViewController = hostingController
        p.setContentSize(initialSize)
        self.panel = p
    }
    
    private func positionPanelUnderStatusItem() {
        guard let panel = panel else { return }
        let panelSize = panel.frame.size
        guard let button = statusItem?.button, let buttonWindow = button.window else { return }
        
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screenFrame = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        
        var x = buttonRect.midX - panelSize.width / 2.0
        var y = buttonRect.minY - panelSize.height - 6.0
        
        if screenFrame != .zero {
            x = max(screenFrame.minX + 8, min(x, screenFrame.maxX - panelSize.width - 8))
            y = max(screenFrame.minY + 8, y)
            y = min(y, screenFrame.maxY - panelSize.height)
        }
        
        isProgrammaticMove = true
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        isProgrammaticMove = false
    }
    
    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }
    
    func togglePopover() {
        // 防止点击菜单栏图标关闭时因时序问题立即重新打开
        if ProcessInfo.processInfo.systemUptime - lastCloseTimestamp < 0.25 {
            return
        }
        
        guard let panel = panel else { return }
        
        if panel.isVisible {
            Task { @MainActor in
                if AppState.shared.isPinned {
                    panel.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                } else {
                    self.closePopover()
                }
            }
        } else {
            showPopover()
        }
    }
    
    func showPopover() {
        guard let panel = panel else { return }
        if !hasCustomPanelPosition {
            let targetSize = NSSize(width: ConfigManager.shared.panelWidth, height: ConfigManager.shared.panelHeight)
            isProgrammaticMove = true
            panel.setContentSize(targetSize)
            isProgrammaticMove = false
            positionPanelUnderStatusItem()
        }
        panel.makeKeyAndOrderFront(nil)
        // 激活应用并聚焦，确保输入框可以获得键盘焦点并响应快捷键
        NSApp.activate(ignoringOtherApps: true)
        
        Task { @MainActor in
            AppState.shared.isPopoverVisible = true
            AppState.shared.setupRealtimeTimer()
            AppState.shared.startLiveTelemetryPolling()
            if !AppState.shared.isPinned {
                self.startEventMonitor()
            } else {
                self.stopEventMonitor()
            }
            await AppState.shared.refreshIfStale(minAge: 10)
        }
    }
    
    func closePopover(force: Bool = false) {
        guard let panel = panel, panel.isVisible else { return }
        lastCloseTimestamp = ProcessInfo.processInfo.systemUptime
        
        Task { @MainActor in
            if AppState.shared.isPinned && !force {
                return
            }
            self.stopEventMonitor()
            self.lastCloseTimestamp = ProcessInfo.processInfo.systemUptime
            panel.orderOut(nil)
            if !AppState.shared.isPinned {
                self.hasCustomPanelPosition = false
            }
            AppState.shared.isPopoverVisible = false
            AppState.shared.setupRealtimeTimer()
            AppState.shared.stopLiveTelemetryPolling()
        }
    }
    
    func updatePinnedAppearance() {
        Task { @MainActor in
            let pinned = AppState.shared.isPinned
            if let panel = self.panel {
                let currentFrame = panel.frame
                self.isProgrammaticMove = true
                if pinned {
                    panel.minSize = currentFrame.size
                    panel.maxSize = currentFrame.size
                    if panel.styleMask.contains(.resizable) {
                        panel.styleMask.remove(.resizable)
                    }
                    panel.setFrame(currentFrame, display: true)
                    panel.level = .floating
                } else {
                    panel.minSize = NSSize(width: 340, height: 280)
                    panel.maxSize = NSSize(width: 720, height: 1100)
                    if !panel.styleMask.contains(.resizable) {
                        panel.styleMask.insert(.resizable)
                    }
                    panel.setFrame(currentFrame, display: true)
                }
                self.isProgrammaticMove = false
            }
            
            if pinned {
                self.stopEventMonitor()
            } else if self.panel?.isVisible == true {
                self.startEventMonitor()
            }
            
            AppState.shared.setupRealtimeTimer()
            if pinned {
                await AppState.shared.refreshIfStale(minAge: 3)
            }
        }
    }
    
    private func startEventMonitor() {
        stopEventMonitor()
        // 非图钉固定模式下，点击弹窗外部任意位置立即关闭面板
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, let panel = self.panel, panel.isVisible else { return }
                let mouseLoc = NSEvent.mouseLocation
                if panel.frame.contains(mouseLoc) {
                    return
                }
                self.closePopover()
            }
        }
    }
    
    private func stopEventMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
    
    // MARK: - NSWindowDelegate
    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticMove, (notification.object as? NSWindow) === panel else { return }
        hasCustomPanelPosition = true
    }
    
    func windowDidResize(_ notification: Notification) {
        guard !isProgrammaticMove, (notification.object as? NSWindow) === panel else { return }
        guard let size = panel?.frame.size, size.width >= 340, size.height >= 280 else { return }
        ConfigManager.shared.panelWidth = Double(size.width)
        ConfigManager.shared.panelHeight = Double(size.height)
    }
    
    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "AI 用量监控 (多账号版)", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "立即刷新全部", action: #selector(triggerRefresh), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "添加新账号...", action: #selector(openAddAccount), keyEquivalent: "n"))
        menu.addItem(NSMenuItem(title: "管理账号与设置...", action: #selector(openAccountsTab), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "重置窗口位置与大小", action: #selector(resetWindowLayout), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(terminateApp), keyEquivalent: "q"))
        
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }
    
    @objc private func resetWindowLayout() {
        Task { @MainActor in
            ConfigManager.shared.panelWidth = 380
            ConfigManager.shared.panelHeight = 550
            self.hasCustomPanelPosition = false
            if let panel = self.panel {
                self.isProgrammaticMove = true
                if AppState.shared.isPinned {
                    panel.minSize = NSSize(width: 380, height: 550)
                    panel.maxSize = NSSize(width: 380, height: 550)
                }
                panel.setContentSize(NSSize(width: 380, height: 550))
                self.positionPanelUnderStatusItem()
                self.isProgrammaticMove = false
                if !panel.isVisible {
                    self.showPopover()
                } else {
                    panel.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
    }
    
    @objc private func triggerRefresh() {
        Task { @MainActor in
            await AppState.shared.refreshAll()
        }
    }
    
    @objc private func openAddAccount() {
        Task { @MainActor in
            AppState.shared.selectedTab = .accounts
            AppState.shared.isAddingAccount = true
            if panel?.isVisible != true {
                showPopover()
            } else {
                panel?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
    
    @objc private func openAccountsTab() {
        Task { @MainActor in
            AppState.shared.selectedTab = .accounts
            if panel?.isVisible != true {
                showPopover()
            } else {
                panel?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
    
    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }
    
    @objc private func terminateApp() {
        NSApplication.shared.terminate(nil)
    }
    
    func updateStatusItemTitle() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let button = self.statusItem?.button else { return }
            
            let state = AppState.shared
            let mode = ConfigManager.shared.statusDisplayMode
            
            if mode == .dualTelemetry {
                let topText: String
                if let turn = state.t3Telemetry?.primaryDisplayTurn {
                    let inTok = T3TelemetryService.formatRate(turn.effectiveInputTokPerSec)
                    let outTok = T3TelemetryService.formatRate(turn.effectiveOutputTokPerSec)
                    topText = "↑\(inTok) ↓\(outTok)/s"
                } else {
                    topText = "↑0 ↓0/s"
                }
                let upNet = NetworkSpeedStats.formatCompactRate(state.networkStats.uploadBytesPerSec)
                let downNet = NetworkSpeedStats.formatCompactRate(state.networkStats.downloadBytesPerSec)
                let bottomText = "↑\(upNet) ↓\(downNet)"
                
                button.imagePosition = .imageOnly
                button.title = ""
                button.image = self.renderDualTelemetryImage(topText: topText, bottomText: bottomText)
                return
            }
            
            button.imagePosition = .imageLeft
            let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "LLM Usage Monitor")
            image?.isTemplate = true
            button.image = image
            
            switch mode {
            case .dualTelemetry:
                button.title = ""
            case .iconOnly:
                button.title = ""
            case .accountCount:
                let activeCount = state.accounts.filter { $0.isEnabled }.count
                button.title = activeCount > 0 ? " \(activeCount)" : ""
            case .connectionDot:
                let anyConnected = state.statuses.values.contains { $0.isConnected }
                button.title = anyConnected ? " ●" : " ○"
            case .liveSpeed:
                if let turn = state.t3Telemetry?.primaryDisplayTurn {
                    let outRate = T3TelemetryService.formatRate(turn.effectiveOutputTokPerSec)
                    let prefix = turn.isRunning ? " ↓" : " "
                    button.title = "\(prefix)\(outRate)/s"
                } else {
                    button.title = ""
                }
            }
        }
    }
    
    private func renderDualTelemetryImage(topText: String, bottomText: String) -> NSImage {
        let barHeight: CGFloat = 22.0
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        
        let topAttr = NSAttributedString(string: topText, attributes: attrs)
        let bottomAttr = NSAttributedString(string: bottomText, attributes: attrs)
        let topSize = topAttr.size()
        let bottomSize = bottomAttr.size()
        
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.black]))
        let symbolImg = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "LLM Usage Monitor")?
            .withSymbolConfiguration(symbolConfig)
        let symbolSize = symbolImg?.size ?? NSSize(width: 15, height: 15)
        
        let textX = ceil(symbolSize.width) + 4.0
        let textWidth = max(ceil(topSize.width), ceil(bottomSize.width))
        let totalWidth = textX + textWidth + 2.0
        
        let image = NSImage(size: NSSize(width: totalWidth, height: barHeight), flipped: false) { _ in
            if let sym = symbolImg {
                let symRect = NSRect(
                    x: 0,
                    y: (barHeight - symbolSize.height) / 2.0,
                    width: symbolSize.width,
                    height: symbolSize.height
                )
                sym.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            
            let topY = barHeight - topSize.height - 0.5
            let bottomY: CGFloat = 0.5
            topAttr.draw(at: NSPoint(x: textX, y: topY))
            bottomAttr.draw(at: NSPoint(x: textX, y: bottomY))
            return true
        }
        image.isTemplate = true
        return image
    }
}
