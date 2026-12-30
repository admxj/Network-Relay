import AppKit
import SwiftUI
import Combine

final class AppDelegate:NSObject,NSApplicationDelegate,NSMenuDelegate,NSWindowDelegate {
    private var manager:Manager!
    private let pf = PFInterface()
    private var panel:NSWindow!
    private var item:NSStatusItem!
    private var signal:AnyCancellable?
    private var checkingForUpdate = false
    func applicationDidFinishLaunching(_ notification:Notification) {
        manager=Manager()
        item=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        let menu=NSMenu()
        menu.autoenablesItems = false
        menu.delegate=self
        item.menu=menu
        signal=pf.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshIcon() }
        }
        refreshIcon()
        panel=NSWindow(contentRect:NSRect(x:0,y:0,width:710,height:615),
                    styleMask:[.titled,.closable,.miniaturizable,.resizable],
                    backing:.buffered,defer:false)
        panel.title="Network Relay"
        panel.isReleasedWhenClosed=false
        panel.delegate=self
        panel.contentView=NSHostingView(rootView:RelayWindow(model:manager, pf:pf))
        panel.setContentSize(NSSize(width:710,height:615))
        panel.center()
        panel.setFrameAutosaveName("NetworkRelayWindow")
        configureMenu()
        showPanel()
    }
    func configureMenu() {
        let root=NSMenu(),app=NSMenuItem(),edit=NSMenuItem()
        root.addItem(app);root.addItem(edit)
        let a=NSMenu(title:"Network Relay"),e=NSMenu(title:"编辑")
        app.submenu=a;edit.submenu=e
        let update = a.addItem(withTitle:"检查更新…",action:#selector(checkForUpdate),keyEquivalent:"")
        update.target = self
        a.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        a.addItem(withTitle:"退出 Network Relay",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        for (name,sel,key) in [("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            e.addItem(withTitle:name,action:NSSelectorFromString(sel),keyEquivalent:key)
        }
        NSApp.mainMenu=root
    }
    private var tunnelStatus: String {
        guard pf.activeProfile != nil else { return "隧道未激活" }
        guard pf.phase == .running else { return pf.status }
        if pf.status.contains("/32 →") { return "有线" }
        let device = field(command("/sbin/route",["-n","get","default"]),"interface")
        let hardware = command("/usr/sbin/networksetup",["-listallhardwareports"])
        if hardware.components(separatedBy:"\n\n").contains(where:{
            $0.contains("Hardware Port: Wi-Fi\n") && $0.contains("Device: "+device+"\n")
        }) { return "Wi-Fi" }
        if hardwareMACAddresses()[device] != nil { return "有线（默认出口）" }
        return "系统默认出口"
    }
    private var lastRouteStatus = ""
    private var exitLabel = ""
    func refreshIcon() {
        if lastRouteStatus != pf.status {
            lastRouteStatus = pf.status
            exitLabel = tunnelStatus
        }
        let running = pf.activeProfile != nil && pf.phase == .running
        let icon = NSImage(systemSymbolName:running ? "lock.shield.fill" : "lock.shield",
                           accessibilityDescription:"Network Relay")
        icon?.isTemplate = true
        item.button?.image = icon
        if running {
            item.button?.title = " " + exitLabel
        } else if pf.activeProfile != nil {
            item.button?.title = pf.phase == .stopping ? " 停用中" : " 连接中"
        } else {
            item.button?.title = ""
        }
        item.button?.toolTip = pf.activeProfile == nil ? "Network Relay · 隧道未激活" : pf.status
    }
    func menuNeedsUpdate(_ menu:NSMenu) {
        menu.removeAllItems()
        func add(_ name:String,_ action:Selector)->NSMenuItem {
            let entry = menu.addItem(withTitle:name,action:action,keyEquivalent:"")
            entry.target = self
            return entry
        }
        _ = add("打开 Network Relay",#selector(showPanel))
        menu.addItem(withTitle:pf.activeProfile == nil ? "隧道未激活" : pf.status,action:nil,keyEquivalent:"")
        menu.addItem(.separator())
        if let active = pf.activeProfile {
            let entry = add("停用 " + pf.name(active),#selector(stopTunnel))
            entry.isEnabled = pf.phase != .stopping
        } else {
            for profile in pf.profiles {
                let entry = add("激活 " + pf.name(profile),#selector(startTunnel(_:)))
                entry.representedObject = profile
                entry.isEnabled = !pf.active
            }
            if pf.profiles.isEmpty { menu.addItem(withTitle:"尚未导入隧道",action:nil,keyEquivalent:"") }
        }
        menu.addItem(.separator())
        add("检查更新…",#selector(checkForUpdate)).isEnabled = !checkingForUpdate
        _ = add("退出 Network Relay",#selector(quit))
    }
    @objc private func checkForUpdate() {
        guard !checkingForUpdate else { return }
        checkingForUpdate = true
        let current = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.0.0"
        Task { @MainActor in
            defer { checkingForUpdate = false }
            let alert = NSAlert()
            var download: URL?
            do {
                let release = try await AppRelease.latest()
                if release.version.compare(current,options:.numeric) == .orderedDescending {
                    alert.messageText = "发现新版本 \(release.version)"
                    alert.informativeText = "当前版本 \(current)。"
                    download = release.download
                    alert.addButton(withTitle:"下载 ZIP")
                    alert.addButton(withTitle:"稍后")
                } else {
                    alert.messageText = "当前已是最新版本"
                    alert.informativeText = "当前版本 \(current)。"
                }
            } catch {
                alert.messageText = "无法检查更新"
                alert.informativeText = error.localizedDescription
            }
            NSApp.activate(ignoringOtherApps:true)
            if alert.runModal() == .alertFirstButtonReturn, let download {
                NSWorkspace.shared.open(download)
            }
        }
    }
    @objc func startTunnel(_ entry:NSMenuItem) {
        guard let profile = entry.representedObject as? URL else { return }
        pf.selection = profile
        pf.start(config:manager.config,mode:.hostRoute,profile:profile)
    }
    @objc func stopTunnel() { pf.stop() }
    @objc func quit(){NSApp.terminate(nil)}
    @objc func showPanel() {
        NSApp.setActivationPolicy(.regular)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === panel {
            NSApp.setActivationPolicy(.accessory)
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        showPanel();return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {false}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        guard pf.active else { return .terminateNow }
        pf.stop { sender.reply(toApplicationShouldTerminate:true) }
        return .terminateLater
    }
}
private struct AppRelease {
    let version: String
    let download: URL

    static let repository = "admxj/Network-Relay"
    static var package: String {
        #if arch(arm64)
        return "Network-Relay-arm64.zip"
        #else
        return "Network-Relay-x86_64.zip"
        #endif
    }

    static func latest() async throws -> AppRelease {
        let endpoint = URL(string:"https://github.com/\(repository)/releases/latest")!
        var request = URLRequest(url:endpoint,timeoutInterval:15)
        request.httpMethod = "HEAD"
        let (_,response) = try await URLSession.shared.data(for:request)
        let prefix = "/\(repository)/releases/tag/"
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let location = http.url, location.host == "github.com",
              location.path.hasPrefix(prefix) else {
            throw TunnelError("无法读取 GitHub 的最新 Release，请稍后重试。")
        }
        let tag = String(location.path.dropFirst(prefix.count))
        guard tag.range(of:#"^v[0-9]+\.[0-9]+\.[0-9]+$"#,options:.regularExpression) != nil,
              let download = URL(string:"https://github.com/\(repository)/releases/download/\(tag)/\(package)") else {
            throw TunnelError("GitHub Release 的版本号格式无效。")
        }
        return AppRelease(version:String(tag.dropFirst()),download:download)
    }
}

@main
struct NetworkRelay {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            switch args.first {
            case "--install-route-service", "--route-worker":
                guard args.count == 2, let uid = uid_t(args[1]) else { exit(1) }
                if args[0] == "--route-worker" { try RouteService.worker(uid) }
                else { try RouteService.install(uid) }
                exit(0)
            case "--route-client":
                try RouteService.client(Array(args.dropFirst())); exit(0)
            default: break
            }
        } catch { FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8)); exit(1) }
        if CommandLine.arguments.dropFirst().first == "--pf-ui-helper" {
            exit(PFTransparent.runUI(Array(CommandLine.arguments.dropFirst(2))))
        }
        if CommandLine.arguments.dropFirst().first == "--pf-transparent" {
            exit(PFTransparent.run(Array(CommandLine.arguments.dropFirst(2))))
        }
        let application=NSApplication.shared
        let delegate=AppDelegate()
        application.delegate=delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { application.run() }
    }
}
