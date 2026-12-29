import AppKit
import Combine
import Darwin
import Foundation

final class PFInterface: ObservableObject {
    enum Phase { case stopped, authorizing, starting, running, stopping }
    enum Mode {
        case pf, hostRoute
        var label: String { self == .pf ? "PF" : "主机路由" }
    }

    @Published private(set) var phase = Phase.stopped
    @Published private(set) var mode = Mode.pf
    @Published private(set) var status = "PF 已停止"
    @Published private(set) var events: [String] = []
    @Published var preferWired = UserDefaults.standard.bool(forKey:"networkrelay.pf.preferWired") {
        didSet { UserDefaults.standard.set(preferWired, forKey:"networkrelay.pf.preferWired") }
    }

    private let base = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        .appendingPathComponent("NetworkRelay", isDirectory:true)
    @Published private(set) var profiles: [URL] = []
    @Published var selection: URL?
    struct TrafficSample {
        let time, upload, download: Double
    }

    @Published private(set) var trafficHistory: [TrafficSample] = []
    private var trafficBaseline: (time: Double, readings: TunnelReadings)?

    private func sampleTraffic(_ readings: TunnelReadings?) {
        guard let readings else { trafficBaseline = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        let previous = trafficBaseline
        trafficBaseline = (now, readings)
        guard let previous, now > previous.time else { return }
        guard readings.sent >= previous.readings.sent,
              readings.received >= previous.readings.received else {
            trafficHistory = []
            return
        }
        let interval = now - previous.time
        trafficHistory.removeAll { $0.time < now - 60 }
        trafficHistory.append(TrafficSample(
            time: now,
            upload: Double(readings.sent - previous.readings.sent) / interval,
            download: Double(readings.received - previous.readings.received) / interval
        ))
    }

    @Published private(set) var readings: TunnelReadings?
    @Published var profileError: String?
    @Published private(set) var activeProfile: URL?
    init() { reloadProfiles() }

    func name(_ url: URL) -> String {
        url == base.appendingPathComponent("standalone.conf") ? "已导入的隧道" : url.deletingPathExtension().lastPathComponent
    }

    private func reloadProfiles() {
        let folder = base.appendingPathComponent("Tunnels")
        let legacy = base.appendingPathComponent("standalone.conf")
        var urls = (try? FileManager.default.contentsOfDirectory(at:folder, includingPropertiesForKeys:nil, options:.skipsHiddenFiles)) ?? []
        urls = urls.filter { $0.pathExtension == "conf" }.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        if FileManager.default.fileExists(atPath:legacy.path) { urls.append(legacy) }
        profiles = urls
        if !urls.contains(where:{ $0 == selection }) { selection = urls.first }
    }

    func importTunnel() {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["conf"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let folder = base.appendingPathComponent("Tunnels")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let target = folder.appendingPathComponent(url.lastPathComponent)
            guard !FileManager.default.fileExists(atPath:target.path) else { throw TunnelError("同名隧道已存在") }
            let staged = folder.appendingPathComponent("."+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:staged) }
            try FileManager.default.copyItem(at:url,to:staged)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:staged.path)
            _ = try TunnelProfile(staged)
            try FileManager.default.moveItem(at:staged,to:target)
            reloadProfiles()
            selection = target
        } catch { profileError = error.localizedDescription }
    }

    func saveTunnel(name: String, text: String, replacing existing: URL?) throws {
        let fm = FileManager.default
        let folder = base.appendingPathComponent("Tunnels")
        let name = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 200,
              name.rangeOfCharacter(from:CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"/:"))) == nil else {
            throw TunnelError("请输入有效的隧道名称")
        }
        if let existing, !profiles.contains(existing) || existing == activeProfile {
            throw TunnelError("请先停用隧道再编辑")
        }
        try fm.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let target = existing.map { self.name($0) == name ? $0 : folder.appendingPathComponent(name + ".conf") }
            ?? folder.appendingPathComponent(name + ".conf")
        let replacingInPlace = target == existing
        if !replacingInPlace && fm.fileExists(atPath:target.path) {
            throw TunnelError("同名隧道已存在")
        }
        let staging = folder.appendingPathComponent("."+UUID().uuidString)
        try fm.createDirectory(at:staging,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:staging) }
        let draft = staging.appendingPathComponent("profile")
        try Data(text.utf8).write(to:draft)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:draft.path)
        _ = try TunnelProfile(draft)
        let result = draft.path.withCString { source in
            target.path.withCString { destination in
                replacingInPlace ? rename(source,destination) : renamex_np(source,destination,UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        if let existing, !replacingInPlace {
            do { try fm.removeItem(at:existing) }
            catch {
                try? fm.removeItem(at:target)
                throw error
            }
        }
        reloadProfiles()
        selection = target
    }

    func removeSelected() {
        guard let selection, profiles.contains(selection), selection != activeProfile else { return }
        do { try FileManager.default.removeItem(at:selection); reloadProfiles() }
        catch { profileError = error.localizedDescription }
    }
    private var tunnelStatus: String?
    private var expectedRoutes: [String] = []
    private var readinessID = UUID()

    private func updateReadiness() {
        let id = UUID()
        readinessID = id
        guard activeProfile != nil, phase == .starting || phase == .running else { return }
        guard let detail = tunnelStatus, let iface = detail.split(separator:" ").dropFirst().first,
              iface.hasPrefix("utun"), UInt32(iface.dropFirst(4)) != nil else {
            phase = .starting
            status = "正在连接"
            return
        }
        let hasHandshake = (readings?.handshake ?? 0) > 0
        let routes = expectedRoutes
        let device = String(iface)
        DispatchQueue.global(qos:.utility).async {
            let conflict = routes.first { !Self.routeInstalled($0, on:device) }
            let ready = hasHandshake && !routes.isEmpty && conflict == nil
            DispatchQueue.main.async {
                guard self.readinessID == id, self.phase == .starting || self.phase == .running else { return }
                let newlyReady = ready && self.phase != .running
                self.phase = ready ? .running : .starting
                if ready {
                    self.status = "已激活 · " + detail
                } else if let conflict {
                    self.status = "路由冲突 · \(conflict) 未指向 \(device)，请检查其他 VPN"
                } else {
                    self.status = "正在连接"
                }
                if newlyReady { NSLog("WireGuard ready: handshake and configured routes verified on %@", device) }
            }
        }
    }

    private static func routeInstalled(_ cidr:String, on device:String) -> Bool {
        let parts = cidr.split(separator:"/")
        var address = in_addr()
        guard parts.count == 2, let prefix = Int(parts[1]), (1...32).contains(prefix),
              inet_pton(AF_INET,String(parts[0]),&address) == 1 else { return false }
        let mask = UInt32.max << (32-prefix)
        let network = UInt32(bigEndian:address.s_addr) & mask
        func dotted(_ value: UInt32) -> String {
            [24,16,8,0].map { String((value >> $0) & 255) }.joined(separator:".")
        }
        let result = command("/sbin/route",["-n","get"] + (prefix == 32 ? [dotted(network)] : ["-net",dotted(network)+"/"+String(prefix)]))
        let exactMask = field(result,"mask") == dotted(mask) || (prefix == 32 && field(result,"flags").contains("HOST"))
        return field(result,"interface") == device && field(result,"destination") == dotted(network) && exactMask
    }

    private var process: Process?
    private var listener: DispatchSourceRead?
    private var channelSource: DispatchSourceRead?
    private var channel: Int32?
    private var directory: URL?
    private var pending = Data()
    private var onStop: (() -> Void)?

    var active: Bool { phase != .stopped }
    var buttonTitle: String {
        switch phase {
        case .stopped: return "启动 \(mode.label)"
        case .authorizing: return "取消授权"
        case .starting, .running: return "停止 \(mode.label)"
        case .stopping: return "正在停止…"
        }
    }

    func start(config: Config, mode: Mode = .pf, profile: URL? = nil) {
        guard !active, let executable = Bundle.main.executableURL else { return }
        activeProfile = profile
        self.mode = mode
        let rule = config.rules.first { $0.udp && $0.name.caseInsensitiveCompare("WireGuard") == .orderedSame }
            ?? Config().rules[0]
        do {
            let template = Array("/tmp/networkrelay-pf.XXXXXXXX".utf8CString)
            var path = template
            guard mkdtemp(&path) != nil else { throw POSIXError(.EACCES) }
            let folder = URL(fileURLWithPath:String(cString:path), isDirectory:true)
            directory = folder
            let endpoint = folder.appendingPathComponent("control").path
            let fd = nr_pf_socket(endpoint, 1)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            let listener = DispatchSource.makeReadSource(fileDescriptor:fd, queue:.main)
            self.listener = listener
            listener.setEventHandler { [weak self] in self?.acceptConnection(fd) }
            listener.setCancelHandler { close(fd) }
            listener.resume()

            events = []
            pending.removeAll()
            status = "等待管理员授权"
            phase = .authorizing
            let script = Process()
            script.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
            var options = mode == .hostRoute ? ["--host-route-only"] :
                (preferWired ? ["--prefer-wired-service"] : [])
            if mode == .hostRoute, let profileURL = profile {
                expectedRoutes = try TunnelProfile(profileURL).routes
                options += ["--wg-profile",profileURL.path]
            }
            options += [config.mac, rule.host, rule.port]
            script.arguments = ["-e", Self.authorizationScript, executable.path,
                                "--pf-ui-helper", endpoint] + options
            if mode == .hostRoute {
                script.executableURL = executable
                script.arguments = ["--route-client",endpoint] + Array(options.dropFirst())
                status = FileManager.default.fileExists(atPath:RouteService.socket) ? "正在连接后台服务" : "首次安装后台服务需要管理员授权"
            }
            let errors = Pipe()
            script.standardError = errors
            script.standardOutput = FileHandle.nullDevice
            script.terminationHandler = { [weak self] child in
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                let diagnostic = String(decoding:data, as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
                DispatchQueue.main.async { [weak self] in
                    self?.finished(child, diagnostic:diagnostic)
                }
            }
            process = script
            try script.run()
        } catch {
            reset()
            status = "无法启动\(mode.label)：\(error.localizedDescription)"
        }
    }

    func stop(onCompletion: (() -> Void)? = nil) {
        guard active else { onCompletion?(); return }
        if let onCompletion { onStop = onCompletion }
        guard phase != .stopping else { return }
        let awaitingAuthorization = phase == .authorizing
        phase = .stopping
        status = awaitingAuthorization ? "正在取消授权" : "正在停止\(mode.label)并清理网络设置"
        if let channel {
            Darwin.shutdown(channel, SHUT_WR)
        } else {
            listener?.cancel()
            listener = nil
            if process?.isRunning == true { process?.terminate() }
        }
    }

    private func acceptConnection(_ fd: Int32) {
        guard phase == .authorizing else { return }
        let peer = accept(fd, nil, nil)
        guard peer >= 0 else { return }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(peer, &uid, &gid) == 0, uid == 0,
              fcntl(peer, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(peer, F_SETFL, O_NONBLOCK) == 0 else {
            close(peer)
            return
        }
        channel = peer
        listener?.cancel()
        listener = nil
        let source = DispatchSource.makeReadSource(fileDescriptor:peer, queue:.main)
        channelSource = source
        source.setEventHandler { [weak self] in self?.readMessages(peer) }
        source.setCancelHandler { close(peer) }
        source.resume()
        phase = .starting
        status = activeProfile == nil ? "正在设置\(mode.label)" : "正在连接"
    }

    private func readMessages(_ peer: Int32) {
        var bytes = [UInt8](repeating:0, count:4096)
        while true {
            let count = read(peer, &bytes, bytes.count)
            if count > 0 {
                pending.append(contentsOf:bytes.prefix(count))
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                if count == 0 {
                    channelSource?.cancel()
                    channelSource = nil
                    channel = nil
                }
                break
            }
        }
        while let separator = pending.firstIndex(of:10) {
            let line = String(decoding:pending[..<separator], as:UTF8.self)
            pending.removeSubrange(...separator)
            if line.hasPrefix("WG-STATS ") {
                readings = try? JSONDecoder().decode(TunnelReadings.self,from:Data(line.dropFirst(9).utf8))
                sampleTraffic(readings)
                updateReadiness()
            } else if line.hasPrefix("PF-STATUS ") {
                if phase != .stopping {
                    let detail = String(line.dropFirst("PF-STATUS ".count))
                    if activeProfile != nil {
                        tunnelStatus = detail
                        updateReadiness()
                    } else {
                        phase = .running
                        status = detail
                    }
                }
            } else if !line.isEmpty {
                events.append(line)
                if events.count > 60 { events.removeFirst() }
            }
        }
    }

    private func finished(_ child: Process, diagnostic: String) {
        guard process === child else { return }
        if let channel { readMessages(channel) }
        let stopping = phase == .stopping
        let configured = phase == .running
        let channelError = events.last { $0.contains("失败") }
        let result: String
        if let channelError {
            result = channelError
        } else if stopping || child.terminationStatus == 0 {
            result = "\(mode.label)已停止"
        } else if !configured && (diagnostic.contains("-128") || diagnostic.contains("-60006")) {
            result = "管理员授权已取消"
        } else {
            result = "\(mode.label)启动或运行失败，请查看日志"
        }
        if !diagnostic.isEmpty { events.append(diagnostic) }
        let completion = onStop
        onStop = nil
        reset()
        status = result
        completion?()
    }

    private func reset() {
        listener?.cancel()
        listener = nil
        channelSource?.cancel()
        channelSource = nil
        channel = nil
        if let directory { try? FileManager.default.removeItem(at:directory) }
        directory = nil
        process = nil
        readinessID = UUID()
        expectedRoutes = []
        tunnelStatus = nil
        trafficBaseline = nil
        trafficHistory = []
        readings = nil
        activeProfile = nil
        phase = .stopped
    }

    static let authorizationScript = """
    on run argv
        set invocation to "exec"
        repeat with argumentValue in argv
            set invocation to invocation & " " & quoted form of (contents of argumentValue)
        end repeat
        do shell script invocation with administrator privileges
    end run
    """
}
