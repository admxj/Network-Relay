import SwiftUI
import AppKit
import CryptoKit

struct RelayWindow: View {
    @ObservedObject var model: Manager
    @ObservedObject var pf: PFInterface

    var body: some View {
        TabView {
            TunnelManagerView(model:model, pf:pf).tabItem { Text("WireGuard") }
            PFPanel(model:model, pf:pf, mode:.pf)
                .tabItem { Text("PF 透明模式") }
            PFPanel(model:model, pf:pf, mode:.hostRoute)
                .tabItem { Text("主机路由") }
        }.padding(10)
    }
}

private func tunnelTraffic(_ bytes: UInt64) -> String {
    switch bytes {
    case 0..<1_000: return "\(bytes) B"
    case 1_000..<1_000_000: return String(format:"%.2f KB", Double(bytes) / 1_000)
    case 1_000_000..<1_000_000_000: return String(format:"%.2f MB", Double(bytes) / 1_000_000)
    default: return String(format:"%.2f GB", Double(bytes) / 1_000_000_000)
    }
}

private struct TunnelTrafficChart: View {
    let samples: [PFInterface.TrafficSample]

    private func rate(_ value: Double) -> String {
        tunnelTraffic(UInt64(value.rounded())) + "/s"
    }

    var body: some View {
        let peak = max(1, samples.map { max($0.upload,$0.download) }.max() ?? 0)
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:14) {
                Text("实时流量").font(.subheadline.weight(.semibold))
                Spacer()
                Label("上传 " + (samples.last.map { rate($0.upload) } ?? "—"), systemImage:"arrow.up")
                    .foregroundStyle(Color.orange)
                Label("下载 " + (samples.last.map { rate($0.download) } ?? "—"), systemImage:"arrow.down")
                    .foregroundStyle(Color.blue)
            }
            HStack(spacing:8) {
                VStack(alignment:.trailing) {
                    Text(rate(peak))
                    Spacer()
                    Text("0")
                }.foregroundStyle(.secondary)
                Canvas { context, size in
                    var grid = Path()
                    for fraction in [0.0, 0.5, 1.0] {
                        let y = size.height * fraction
                        grid.move(to:CGPoint(x:0,y:y))
                        grid.addLine(to:CGPoint(x:size.width,y:y))
                    }
                    context.stroke(grid,with:.color(.secondary.opacity(0.22)),lineWidth:1)
                    guard let end = samples.last?.time else { return }
                    for (key, color): (KeyPath<PFInterface.TrafficSample,Double>, Color) in
                        [(\.upload,.orange),(\.download,.blue)] {
                        let points = samples.map {
                            CGPoint(x:size.width * (1 - (end - $0.time) / 60),
                                    y:size.height * (1 - $0[keyPath:key] / peak))
                        }
                        var line = Path()
                        line.addLines(points)
                        context.stroke(line,with:.color(color),style:StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
                        if let point = points.last {
                            context.fill(Path(ellipseIn:CGRect(x:point.x-2,y:point.y-2,width:4,height:4)),with:.color(color))
                        }
                    }
                }.accessibilityHidden(true)
            }.frame(height:65)
            HStack {
                Text("过去 60 秒")
                Spacer()
                Text("现在")
            }.foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
        .padding(10)
        .background(.quaternary.opacity(0.35),in:RoundedRectangle(cornerRadius:8))
    }
}

private struct TunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    let existing: URL?
    let save: (String,String,URL?) throws -> Void
    @State var name: String
    @State var text: String
    @State private var error: String?

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(existing == nil ? "新增隧道" : "编辑隧道").font(.headline)
            TextField("隧道名称",text:$name)
            WireGuardConfigTextView(text:$text)
                .frame(minHeight:250)
                .border(Color.secondary.opacity(0.25))
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(name,text,existing); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width:600)
    }
}

private struct WireGuardConfigTextView: NSViewRepresentable {
    @Binding var text: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
            highlight(view)
        }

        func highlight(_ view: NSTextView) {
            guard let storage = view.textStorage else { return }
            let range = NSRange(location:0,length:storage.length)
            storage.beginEditing()
            storage.addAttribute(.foregroundColor,value:NSColor.labelColor,range:range)
            let styles: [(String, NSColor)] = [
                (#"(?m)^[ \t]*\[(?:Interface|Peer)\]"#, .systemTeal),
                (#"(?m)^[ \t]*[A-Za-z]+(?=[ \t]*=)"#, .systemPurple),
                (#"(?m)^\s*(?:PrivateKey|PublicKey|PresharedKey)[ \t]*=[ \t]*([A-Za-z0-9+/=]+)"#, .systemBrown),
                (#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, .systemBlue),
                (#"(?m)^[ \t]*Endpoint[ \t]*=[ \t]*([A-Za-z0-9.-]+)(?=:)"#, .systemBlue),
                (#"(?m)^[ \t]*Endpoint[ \t]*=[ \t]*[A-Za-z0-9.-]+:(\d+)"#, .systemOrange),
                (#"(?<=/)\d{1,2}\b"#, .systemOrange),
                (#"(?m)^[ \t]*(?:PersistentKeepalive|ListenPort)[ \t]*=[ \t]*(\d+)"#, .systemBlue),
                (#"#[^\r\n]*"#, .secondaryLabelColor)
            ]
            for (pattern,color) in styles {
                guard let regex = try? NSRegularExpression(pattern:pattern) else { continue }
                for match in regex.matches(in:view.string,range:range) {
                    let token = match.range(at:match.numberOfRanges - 1)
                    storage.addAttribute(.foregroundColor,value:color,range:token)
                }
            }
            storage.endEditing()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.textContainerInset = NSSize(width:8,height:8)
        view.font = .monospacedSystemFont(ofSize:13,weight:.regular)
        view.delegate = context.coordinator
        view.string = text
        context.coordinator.highlight(view)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        if let view = scroll.documentView as? NSTextView, view.string != text {
            view.string = text
            context.coordinator.highlight(view)
        }
    }
}

private struct TunnelManagerView: View {
    @ObservedObject var model: Manager
    @ObservedObject var pf: PFInterface
    @State private var confirmRemoval = false
    private struct EditorDraft: Identifiable {
        let id = UUID()
        let url: URL?
        let name, text: String
    }
    @State private var editor: EditorDraft?

    private func newTunnel() {
        let key = Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
        editor = EditorDraft(url:nil,name:"",text:"""
        [Interface]
        PrivateKey = \(key)
        Address =

        [Peer]
        PublicKey =
        AllowedIPs =
        Endpoint =
        """)
    }

    private func editTunnel(_ url: URL) {
        do { editor = EditorDraft(url:url,name:pf.name(url),text:try String(contentsOf:url,encoding:.utf8)) }
        catch { pf.profileError = error.localizedDescription }
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment:.firstTextBaseline, spacing:8) {
            Text(label + "：")
                .foregroundColor(.secondary)
                .frame(width:100, alignment:.trailing)
            Text(value)
                .fixedSize(horizontal:false, vertical:true)
                .frame(maxWidth:.infinity, alignment:.leading)
        }
        .accessibilityElement(children:.combine)
    }

    var body: some View {
        HStack(spacing:18) {
            VStack(alignment:.leading) {
                Text("隧道").font(.headline)
                List(pf.profiles, id: \.self, selection:$pf.selection) { url in
                    HStack {
                        Circle().fill(pf.activeProfile == url && pf.phase == .running ? Color.green : Color.secondary.opacity(0.35)).frame(width:8,height:8)
                        Text(pf.name(url))
                    }.tag(url)
                }
                HStack(spacing:8) {
                    Menu {
                        Button("新增隧道…",action:newTunnel)
                        Button("导入配置…") { pf.importTunnel() }
                    } label: { Label("添加隧道",systemImage:"plus") }
                    .menuStyle(.borderlessButton)
                    .padding(.horizontal,8)
                    .frame(height:26)
                    .background(.quaternary,in:RoundedRectangle(cornerRadius:6))

                    Button(role:.destructive) { confirmRemoval = true } label: {
                        Image(systemName:"minus")
                            .frame(width:32,height:26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .background(.quaternary,in:RoundedRectangle(cornerRadius:6))
                    .accessibilityLabel("移除所选隧道")
                    .disabled(pf.selection == nil || pf.selection == pf.activeProfile)
                }
                .controlSize(.regular)
            }.frame(width:190)
            Divider()
            ScrollView { VStack(alignment:.leading,spacing:10) {
                if let url = pf.selection {
                    let current = pf.activeProfile == url
                    Text(pf.name(url)).font(.title2.bold())
                    Text(current ? pf.status : "未激活").foregroundColor(.secondary).textSelection(.enabled)
                    HStack {
                        Button(current ? (pf.phase == .authorizing ? "取消授权" : "停用隧道") : "激活隧道") {
                            if current { pf.stop() } else { pf.start(config:model.config,mode:.hostRoute,profile:url) }
                        }.buttonStyle(.borderedProminent).disabled(pf.phase == .stopping || (pf.active && !current))
                        Spacer()
                        Button("编辑配置…") { editTunnel(url) }
                            .disabled(current)
                    }
                    if let profile = try? TunnelProfile(url) {
                        Divider()
                        detailRow("隧道地址",value:profile.address)
                        let live = current ? pf.readings : nil
                        detailRow("接口公钥",value:profile.interfaceKey)
                        if current && pf.phase == .running {
                            detailRow("实际监听端口",value:live.map { String($0.port) } ?? "—")
                        }
                        Divider()
                        detailRow("节点公钥",value:profile.peerKey)
                        detailRow("预共享密钥",value:profile.preshared ? "已启用" : "未启用")
                        detailRow("连接保活间隔",value:profile.keepalive > 0 ? "每 "+String(profile.keepalive)+" 秒" : "关闭")
                        if current && pf.phase == .running {
                            detailRow("实际对端",value:live?.endpoint ?? "—")
                            detailRow("接收数据量",value:live.map { tunnelTraffic($0.received) } ?? "—")
                            detailRow("发送数据量",value:live.map { tunnelTraffic($0.sent) } ?? "—")
                            TimelineView(.periodic(from:.now,by:1)) { clock in
                                detailRow("最近握手",value:live.map { $0.handshake == 0 ? "尚未握手" : String(max(0,Int(clock.date.timeIntervalSince1970)-Int($0.handshake)))+" 秒前" } ?? "—")
                            }
                        }
                        detailRow("配置 Endpoint",value:profile.endpoint+":"+profile.port)
                        detailRow("路由网段",value:profile.routes.joined(separator:", "))
                        detailRow("首选有线 MAC",value:model.config.mac)
                        if current && pf.phase == .running {
                            TunnelTrafficChart(samples:pf.trafficHistory)
                        }
                    }
                    if !pf.active && pf.mode == .hostRoute { Text(pf.status).font(.caption).foregroundColor(.secondary) }
                } else { Text("新增隧道或导入 WireGuard 配置").foregroundColor(.secondary) }
                Spacer()
            }.frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled) }
        }.padding(20).frame(minWidth:660,minHeight:410)
        .sheet(item:$editor) { draft in
            TunnelEditor(existing:draft.url,save:pf.saveTunnel,name:draft.name,text:draft.text)
        }
        .alert("移除所选隧道？",isPresented:$confirmRemoval) {
            Button("取消",role:.cancel) {}
            Button("移除",role:.destructive) { pf.removeSelected() }
        } message: { Text("将删除 Network Relay 保存的配置副本。") }
        .alert("配置操作失败",isPresented:Binding(get:{ pf.profileError != nil },set:{ if !$0 { pf.profileError = nil } })) {
            Button("好") { pf.profileError = nil }
        } message: { Text(pf.profileError ?? "") }
    }
}

private struct PFPanel: View {
    @ObservedObject var model: Manager
    @ObservedObject var pf: PFInterface
    let mode: PFInterface.Mode

    private var selected: Bool { pf.mode == mode && pf.activeProfile == nil }
    private var title: String { mode == .pf ? "PF 透明模式" : "主机路由" }

    private var target: Rule {
        model.config.rules.first { $0.udp && $0.name.caseInsensitiveCompare("WireGuard") == .orderedSame }
            ?? Config().rules[0]
    }

    var body: some View {
        VStack(alignment:.leading, spacing:16) {
            HStack {
                VStack(alignment:.leading, spacing:4) {
                    Text(title).font(.title2.bold())
                    Text(selected ? pf.status : "\(mode.label)已停止")
                        .foregroundColor(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button(selected ? pf.buttonTitle : "启动 \(mode.label)") {
                    if pf.active { pf.stop() }
                    else { pf.start(config:model.config, mode:mode) }
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(pf.phase == .stopping || (pf.active && !selected))
            }
            Divider()
            LabeledContent(mode == .pf ? "WireGuard 公网 Endpoint" : "目标域名或 IPv4") {
                Text(mode == .pf ? "\(target.host):\(target.port)" : target.host)
                    .monospaced().textSelection(.enabled)
            }
            LabeledContent("首选网卡 MAC") {
                Text(model.config.mac).monospaced().textSelection(.enabled)
            }
            if mode == .pf {
                Toggle("有线优先", isOn:$pf.preferWired).disabled(pf.active)
                Text("将指定有线服务排到 Wi-Fi 前面。停止 PF 或退出应用时恢复原顺序。")
                    .foregroundColor(.secondary)
            } else {
                Text("目标 IPv4 的所有端口优先走指定有线网卡。有线断开时撤掉专用路由，恢复后重新添加。")
                    .foregroundColor(.secondary)
            }
            Divider()
            if selected && !pf.events.isEmpty {
                ScrollView {
                    Text(pf.events.joined(separator:"\n"))
                        .font(.system(.caption, design:.monospaced))
                        .frame(maxWidth:.infinity, alignment:.leading)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength:0)
        }.padding(24).frame(minWidth:660, minHeight:410, alignment:.topLeading)
    }
}
