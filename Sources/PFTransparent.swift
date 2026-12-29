import Foundation
import Darwin

enum PFTransparent {
    private static let anchor = "com.apple/pw.admxj.networkrelay"
    private static let lockPath = "/var/run/pw.admxj.networkrelay-pf.lock"
    private static let networksetup = "/usr/sbin/networksetup"

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct NetworkService {
        let name: String
        let hardware: String
        let device: String
    }

    private struct ServiceOrder {
        let original: [String]
        let preferred: [String]
    }

    private struct HostRoute: Equatable {
        let target: String
        let gateway: String
        let device: String

        var installed: Bool {
            // route get can return a cloned, interface-scoped lookup entry.
            let table = command("/usr/sbin/netstat", ["-rn", "-f", "inet"])
            return table.split(separator:"\n").contains { line in
                let columns = line.split(whereSeparator:{ $0.isWhitespace })
                guard columns.count >= 4 else { return false }
                let flags = columns[2]
                return columns[0] == target && columns[1] == gateway && columns[3] == device &&
                    flags.contains("H") && flags.contains("S") && flags.contains("2") && !flags.contains("I")
            }
        }
    }

    static func runUI(_ arguments: [String], expectedUID: uid_t? = nil) -> Int32 {
        guard geteuid() == 0, let path = arguments.first else { return 1 }
        let socket = nr_pf_socket(path, 0)
        guard socket >= 0 else { return 1 }
        if let expectedUID {
            var uid:uid_t = 0, gid:gid_t = 0
            guard getpeereid(socket,&uid,&gid) == 0, uid == expectedUID else { close(socket); return 1 }
        }
        signal(SIGPIPE, SIG_IGN)
        guard dup2(socket, STDOUT_FILENO) >= 0, dup2(socket, STDERR_FILENO) >= 0 else { return 1 }
        let stop = DispatchSemaphore(value:0)
        DispatchQueue.global(qos:.utility).async {
            var byte: UInt8 = 0
            while read(socket, &byte, 1) < 0 && errno == EINTR {}
            stop.signal()
        }
        return run(Array(arguments.dropFirst()), uiStop:stop)
    }

    static func run(_ arguments: [String], uiStop: DispatchSemaphore? = nil) -> Int32 {
        do {
            var arguments = arguments
            var profile: TunnelProfile?
            if let index = arguments.firstIndex(of:"--wg-profile"), index+1 < arguments.count {
                profile = try TunnelProfile(URL(fileURLWithPath:arguments[index+1]))
                arguments.removeSubrange(index...index+1)
            }
            let knownFlags = ["--preview", "--host-route", "--prefer-wired-service", "--host-route-only"]
            let flags = Set(arguments.prefix(while:{ knownFlags.contains($0) }))
            let options = arguments.drop(while:{ knownFlags.contains($0) })
            let preview = flags.contains("--preview")
            var config = Config()
            config.rules = Array(config.rules.prefix(1))
            guard options.isEmpty || options.count == 3 else {
                throw Failure(message: "用法：--pf-transparent [--preview] [--host-route] [--prefer-wired-service] [MAC 域名或IPv4 UDP端口]")
            }
            if options.count == 3 {
                let custom = Array(options)
                config.mac = custom[0].lowercased()
                config.rules[0].host = custom[1]
                config.rules[0].port = custom[2]
            }
            if let invalid = config.invalid { throw Failure(message: invalid) }
            if flags.contains("--host-route-only") {
                guard !flags.contains("--prefer-wired-service"), !flags.contains("--host-route") else {
                    throw Failure(message:"主机路由模式不能与 PF 出口选项同时使用")
                }
                if let profile { config.rules[0].host = profile.endpoint; config.rules[0].port = profile.port }
                try monitorHostRoute(config, preview:preview, uiStop:uiStop, profile:profile)
            } else {
                try monitor(config, preview:preview, useHostRoute:flags.contains("--host-route"),
                            preferWiredService:flags.contains("--prefer-wired-service"), uiStop:uiStop)
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            return 1
        }
    }

    private static func monitorHostRoute(_ config: Config, preview: Bool,
                                         uiStop: DispatchSemaphore?, profile: TunnelProfile?) throws {
        let resolver = Resolver()
        let host = config.rules[0].host
        func resolveRoute() -> HostRoute? {
            let snapshot = resolver.scan(config)
            guard let target = snapshot.ips[host],
                  let link = snapshot.links.first(where:{ $0.mac == config.mac }),
                  let gateway = gatewayFor(link) else { return nil }
            return HostRoute(target:target, gateway:gateway, device:link.device)
        }
        if preview {
            if let route = resolveRoute() {
                print("\(route.target)/32 → \(route.gateway) (\(route.device))")
            } else {
                print("等待有线网卡、IPv4 网关或目标解析")
            }
            return
        }
        guard geteuid() == 0 else { throw Failure(message:"启用主机路由需要管理员权限") }
        let lock = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure(message:"无法打开网络出口模式锁") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure(message:"已有 PF 或主机路由模式正在运行")
        }
        let stopped = uiStop ?? DispatchSemaphore(value:0)
        let signals = stopSignals(stopped)
        defer { signals.forEach { $0.cancel() } }

        var installed: HostRoute?
        let tunnel = WGTunnel()
        defer { tunnel.stop() }
        var tunnelName: String?
        var previousStatus: String?
        defer {
            do { try setHostRoute(nil, current:&installed, adoptExisting:false) }
            catch {
                FileHandle.standardError.write(Data(("清理主机路由失败：\(error.localizedDescription)\n").utf8))
            }
        }
        var nextPoll = DispatchTime.now()
        repeat {
            nextPoll = .now() + (profile == nil ? 5 : 1)
            let desired = resolveRoute()
            try setHostRoute(desired, current:&installed, adoptExisting:false)
            if let profile, tunnelName == nil { tunnelName = try tunnel.start(profile) }
            if tunnelName != nil && !tunnel.daemon.isRunning { throw Failure(message:"WireGuard 进程已退出") }
            let status = (tunnelName.map { "WireGuard "+$0+" · " } ?? "") + (installed.map { "\($0.target)/32 → \($0.gateway) (\($0.device))" }
                ?? "主机路由未安装 · 使用系统默认选路")
            if uiStop != nil, let tunnelName, let profile {
                let data = try JSONEncoder().encode(TunnelReadings(tunnelName,peer:profile.peerKey))
                print("WG-STATS "+String(decoding:data,as:UTF8.self))
                fflush(stdout)
            }
            if status != previousStatus {
                previousStatus = status
                if uiStop != nil { print("PF-STATUS \(status)") }
                print(status)
                fflush(stdout)
            }
        } while stopped.wait(timeout:nextPoll) == .timedOut
    }

    private static func stopSignals(_ stopped: DispatchSemaphore) -> [DispatchSourceSignal] {
        [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal:number, queue:.global())
            source.setEventHandler { stopped.signal() }
            source.resume()
            return source
        }
    }

    private static func monitor(_ config: Config, preview: Bool, useHostRoute: Bool,
                                preferWiredService: Bool, uiStop: DispatchSemaphore?) throws {
        let resolver = Resolver()
        if preview {
            if preferWiredService {
                let order = try wiredServiceOrder(mac:config.mac)
                print("系统网络服务顺序：\(order.preferred.joined(separator:" → "))")
            }
            let snapshot = resolver.scan(config)
            guard let ip = snapshot.ips[config.rules[0].host] else {
                throw Failure(message: "无法解析 WireGuard 目标")
            }
            let preferred = snapshot.links.first { $0.mac == config.mac && gatewayFor($0) != nil }
            let fallback = fallbackLink(snapshot, mac:config.mac)
            for link in [preferred, fallback].compactMap({ $0 }) {
                guard let gateway = gatewayFor(link) else { continue }
                let rules = try rulesFor(link, gateway:gateway, target:ip, port:config.rules[0].port)
                _ = try pf(["-n", "-a", anchor, "-f", "-"], input:rules)
                if useHostRoute { print("主机路由 \(ip)/32 → \(gateway) (\(link.device))") }
                print(rules, terminator:"")
            }
            guard preferred != nil || fallback != nil else {
                throw Failure(message: "没有可用的物理出口")
            }
            return
        }

        guard geteuid() == 0 else {
            throw Failure(message: "启用 PF 模式需要管理员权限，请通过 sudo 运行此命令。")
        }
        let lock = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure(message: "无法打开 PF 模式锁") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure(message: "PF 模式已在运行")
        }
        let filter = try pf(["-s", "rules"])
        let nat = try pf(["-s", "nat"])
        guard filter.contains("anchor \"com.apple/*\""),
              nat.contains("nat-anchor \"com.apple/*\"") else {
            throw Failure(message: "当前 PF 主规则缺少系统过滤或 NAT 锚点")
        }
        guard try pf(["-a", anchor, "-s", "rules"]).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              try pf(["-a", anchor, "-s", "nat"]).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw Failure(message: "PF 锚点已有规则，请先检查是否有旧会话残留")
        }

        let stopped = uiStop ?? DispatchSemaphore(value:0)
        let signals = stopSignals(stopped)
        defer { signals.forEach { $0.cancel() } }

        var originalOrder: [String]?
        defer {
            if let originalOrder {
                do {
                    try restoreServiceOrder(originalOrder)
                } catch {
                    let names = originalOrder.joined(separator:" → ")
                    let message = "恢复网络服务顺序失败：\(error.localizedDescription)。原顺序：\(names)\n"
                    FileHandle.standardError.write(Data(message.utf8))
                }
            }
        }
        if preferWiredService {
            let order = try wiredServiceOrder(mac:config.mac)
            if order.original != order.preferred {
                originalOrder = order.original
                try applyServiceOrder(order.preferred)
                print("已调整网络服务顺序：\(order.preferred.joined(separator:" → "))")
                fflush(stdout)
                // Let SystemConfiguration publish the new primary service before applying PF.
                if stopped.wait(timeout:.now() + 5) == .success { return }
            }
        }

        let enabled = try pf(["-E"])
        let token = enabled.split(separator:"\n").first { $0.contains("Token") }?
            .split(whereSeparator:{ $0.isWhitespace }).last.map(String.init)
        guard let token, UInt64(token) != nil else {
            throw Failure(message: "无法识别 PF 启用令牌：\(enabled)")
        }
        var applied: String?
        var appliedTarget: String?
        var installedRoute: HostRoute?
        let port = UInt16(config.rules[0].port)!
        defer {
            do { try setHostRoute(nil, current:&installedRoute) }
            catch { FileHandle.standardError.write(Data(("清理主机路由失败：\(error.localizedDescription)\n").utf8)) }
            do {
                if applied?.isEmpty == false {
                    _ = try pf(["-a", anchor, "-f", "-"], input:"")
                    if let appliedTarget { _ = try clearStates(for:appliedTarget, port:port) }
                }
            } catch {
                FileHandle.standardError.write(Data(("清理 PF 锚点失败：\(error.localizedDescription)\n").utf8))
            }
            do { _ = try pf(["-X", token]) }
            catch { FileHandle.standardError.write(Data(("释放 PF 令牌失败：\(error.localizedDescription)\n").utf8)) }
        }

        var recovering = false
        var healthyScans = 0
        repeat {
            let snapshot = resolver.scan(config)
            let preferred = snapshot.links.first { $0.mac == config.mac && gatewayFor($0) != nil }
            if preferred == nil {
                recovering = true
                healthyScans = 0
            } else if recovering {
                healthyScans += 1
                recovering = healthyScans < 3
            }
            let selected = recovering ? fallbackLink(snapshot, mac:config.mac) : preferred
            let target = snapshot.ips[config.rules[0].host]
            let rules: String
            let status: String
            var desiredRoute: HostRoute?
            if let selected, let target, let gateway = gatewayFor(selected) {
                rules = try rulesFor(selected, gateway:gateway, target:target, port:config.rules[0].port)
                if useHostRoute { desiredRoute = HostRoute(target:target, gateway:gateway, device:selected.device) }
                status = "\(selected.device) \(selected.ip) → \(target):\(config.rules[0].port)"
            } else {
                rules = ""
                status = "等待可用出口或目标地址"
            }
            try setHostRoute(desiredRoute, current:&installedRoute)
            if rules != applied {
                _ = try pf(["-n", "-a", anchor, "-f", "-"], input:rules)
                _ = try pf(["-a", anchor, "-f", "-"], input:rules)
                let previousTarget = appliedTarget
                applied = rules
                appliedTarget = rules.isEmpty ? nil : target
                // PF checks existing NAT states before evaluating newly loaded rules.
                let endpoints = Set([previousTarget, appliedTarget].compactMap { $0 })
                let removed = try endpoints.reduce(0) { count, endpoint in
                    count + (try clearStates(for:endpoint, port:port))
                }
                if uiStop != nil { print("PF-STATUS \(status)") }
                print("\(status) · 已清理 \(removed) 条目标 UDP 状态")
                fflush(stdout)
            }
        } while stopped.wait(timeout:.now() + 5) == .timedOut
    }

    private static func readNetworkServices() throws -> [NetworkService] {
        let listing = try execute(networksetup, ["-listnetworkserviceorder"])
        var services: [NetworkService] = []
        var name: String?
        let metadataPrefix = "(Hardware Port: "
        for line in listing.split(separator:"\n") {
            if line.hasPrefix("("), let end = line.firstIndex(of:")"),
               Int(line[line.index(after:line.startIndex)..<end]) != nil {
                var value = line[line.index(after:end)...].trimmingCharacters(in:.whitespaces)
                if value.hasPrefix("*") { value = String(value.dropFirst()) }
                name = value
            } else if line.hasPrefix(metadataPrefix), line.hasSuffix(")"),
                      let separator = line.range(of:", Device: ", options:.backwards), let value = name {
                let start = line.index(line.startIndex, offsetBy:metadataPrefix.count)
                let hardware = String(line[start..<separator.lowerBound])
                let device = String(line[separator.upperBound..<line.index(before:line.endIndex)])
                services.append(NetworkService(name:value, hardware:hardware, device:device))
                name = nil
            }
        }
        guard !services.isEmpty, name == nil, Set(services.map(\.name)).count == services.count else {
            throw Failure(message: "无法读取完整的系统网络服务顺序")
        }
        return services
    }

    private static func wiredServiceOrder(mac: String) throws -> ServiceOrder {
        let services = try readNetworkServices()
        let addresses = hardwareMACAddresses()
        guard let wired = services.firstIndex(where:{ addresses[$0.device] == mac && $0.hardware != "Wi-Fi" }),
              let wifi = services.firstIndex(where:{ $0.hardware == "Wi-Fi" }) else {
            throw Failure(message: "找不到指定 MAC 对应的有线网络服务或 Wi-Fi 服务")
        }
        let original = services.map(\.name)
        var preferred = original
        if wired > wifi { preferred.insert(preferred.remove(at:wired), at:wifi) }
        return ServiceOrder(original:original, preferred:preferred)
    }

    private static func applyServiceOrder(_ order: [String]) throws {
        _ = try execute(networksetup, ["-ordernetworkservices"] + order)
        guard try readNetworkServices().map(\.name) == order else {
            throw Failure(message: "系统未采用请求的网络服务顺序")
        }
    }

    private static func restoreServiceOrder(_ original: [String]) throws {
        let current = try readNetworkServices().map(\.name)
        guard Set(current) == Set(original) else {
            throw Failure(message: "运行期间网络服务列表已变更")
        }
        if current != original { try applyServiceOrder(original) }
        print("已恢复原系统网络服务顺序")
        fflush(stdout)
    }

    private static func setHostRoute(_ desired: HostRoute?, current: inout HostRoute?,
                                     adoptExisting: Bool = true) throws {
        if let old = current, !old.installed { current = nil }
        if desired == current { return }

        if let old = current, old.target != desired?.target {
            _ = try execute("/sbin/route", ["-n", "delete", "-host", old.target, old.gateway])
            current = nil
        }
        guard let desired else { return }
        if adoptExisting, current == nil, desired.installed {
            current = desired
            return
        }
        let operation = current == nil ? "add" : "change"
        _ = try execute("/sbin/route", ["-n", operation, "-host", desired.target, desired.gateway,
                                       "-ifp", desired.device, "-proto2"])
        current = desired
        guard desired.installed else {
            throw Failure(message: "未找到已添加的主机路由 \(desired.target) → \(desired.device)")
        }
    }

    private static func clearStates(for target: String, port: UInt16) throws -> Int {
        var removed: UInt32 = 0
        let error = nr_pf_clear_udp_endpoint(target, port, &removed)
        guard error == 0 else {
            throw Failure(message: "清理 \(target):\(port) 的 PF UDP 状态失败：\(String(cString:strerror(error)))")
        }
        return Int(removed)
    }

    private static func fallbackLink(_ snapshot: Snapshot, mac: String) -> LinkInfo? {
        let links = snapshot.links.filter { $0.mac != mac && gatewayFor($0) != nil }
        return links.first { $0.device == snapshot.primary } ?? links.first
    }

    private static func gatewayFor(_ link: LinkInfo) -> String? {
        let route = command("/sbin/route", ["-n", "get", "-ifscope", link.device, "default"])
        let gateway = field(route, "gateway")
        return field(route, "interface") == link.device && allowed(gateway) ? gateway : nil
    }

    private static func rulesFor(_ link: LinkInfo, gateway: String, target: String, port: String) throws -> String {
        guard allowed(gateway), allowed(link.ip), allowed(target),
              let port = UInt16(port), port > 0 else {
            throw Failure(message: "\(link.device) 缺少可用的 IPv4 网关或目标")
        }
        let destination = "\(target) port \(port)"
        // Darwin PF re-evaluates outbound rules when route-to changes the interface.
        // Create the NAT state on that egress, never on the initial interface.
        return """
        nat on \(link.device) inet proto udp from ! \(link.ip) to \(destination) -> \(link.ip) static-port
        pass out quick on ! \(link.device) route-to (\(link.device) \(gateway)) inet proto udp from any to \(destination) no state
        pass out quick on \(link.device) inet proto udp from any to \(destination) keep state (if-bound, udp.first 15, udp.single 15, udp.multiple 30)

        """
    }

    private static func pf(_ arguments: [String], input: String? = nil) throws -> String {
        try execute("/sbin/pfctl", arguments, input:input, mergeError:arguments == ["-E"])
    }

    private static func execute(_ executable: String, _ arguments: [String],
                                input: String? = nil, mergeError: Bool = false) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        // pfctl writes the -E token to stderr. Listing commands must keep stderr
        // separate because warnings are not anchor rules.
        process.standardError = mergeError ? output : FileHandle.standardError
        let pipe = Pipe()
        if input != nil { process.standardInput = pipe }
        try process.run()
        if let input {
            try pipe.fileHandleForWriting.write(contentsOf:Data(input.utf8))
            try pipe.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let result = String(decoding:data, as:UTF8.self)
        guard process.terminationStatus == 0 else {
            throw Failure(message: "\(executable) \(arguments.joined(separator:" ")) 失败（\(process.terminationStatus)）\(result)")
        }
        return result
    }
}
