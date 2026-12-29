import Foundation
import Darwin
import CryptoKit

struct TunnelError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Single-peer IPv4 split tunnels. Only pass WireGuard protocol fields to wg.
struct TunnelProfile {
    var endpoint = ""
    var port = ""
    var address = ""
    var routes: [String] = []
    var interfaceKey = ""
    var peerKey = ""
    var preshared = false
    var keepalive = 0
    var settings = ""
    init(_ url: URL) throws {
        var section = ""
        var fields = Set<String>()
        func cidr(_ text: String) -> Bool {
            let parts = text.split(separator:"/", omittingEmptySubsequences:false)
            var ip = in_addr()
            return parts.count == 2 && inet_pton(AF_INET,String(parts[0]),&ip) == 1 &&
                Int(parts[1]).map { (1...32).contains($0) } == true
        }
        for raw in try String(contentsOf:url, encoding:.utf8).components(separatedBy:.newlines) {
            let line = raw.components(separatedBy:"#")[0].trimmingCharacters(in:.whitespaces)
            if line.isEmpty { continue }
            if ["[Interface]", "[Peer]"].contains(line) {
                guard fields.insert(line).inserted else { throw TunnelError("仅支持单 Peer 配置") }
                section = line
            } else {
                let parts = line.split(separator:"=",maxSplits:1)
                guard parts.count == 2 else { throw TunnelError("配置行无效") }
                let key = parts[0].trimmingCharacters(in:.whitespaces)
                let value = parts[1].trimmingCharacters(in:.whitespaces)
                let allowed = section == "[Interface]" ? ["PrivateKey","Address","ListenPort"] : ["PublicKey","PresharedKey","Endpoint","PersistentKeepalive","AllowedIPs"]
                guard !section.isEmpty, allowed.contains(key), fields.insert(key).inserted else { throw TunnelError("配置包含重复或不支持的选项") }
                switch key {
                case "PrivateKey":
                    guard let data = Data(base64Encoded:value), let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation:data) else { throw TunnelError("接口私钥格式无效") }
                    interfaceKey = key.publicKey.rawRepresentation.base64EncodedString()
                case "PublicKey": peerKey = value
                case "PresharedKey": preshared = Data(base64Encoded:value)?.contains(where:{ $0 != 0 }) == true
                case "PersistentKeepalive": keepalive = Int(value) ?? 0
                default: break
                }
                if key == "Address" {
                    guard cidr(value) else { throw TunnelError("需要单个 IPv4 CIDR 地址") }
                    address = value
                    continue
                }
                if key == "AllowedIPs" {
                    routes = value.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces) }
                    guard routes.allSatisfy(cidr) else { throw TunnelError("需要 IPv4 分流网段") }
                }
                if key == "Endpoint" {
                    let pair = value.components(separatedBy:":")
                    guard pair.count == 2, !pair[0].isEmpty, UInt16(pair[1]).map({ $0 > 0 }) == true else { throw TunnelError("公网 Endpoint 无效") }
                    endpoint = pair[0]; port = pair[1]
                }
            }
            settings += line + "\n"
        }
        guard fields.isSuperset(of:["PrivateKey","PublicKey"]), !routes.isEmpty, !address.isEmpty, !endpoint.isEmpty else { throw TunnelError("隧道配置不完整") }
    }
}

final class WGTunnel {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let daemon = Process()
    func stop() {
        if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
        try? FileManager.default.removeItem(at:folder)
    }
    func start(_ profile: TunnelProfile) throws -> String {
        try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:false, attributes:[.posixPermissions:0o700])
        let name = folder.appendingPathComponent("name")
        let bin = Bundle.main.executableURL!.deletingLastPathComponent()
        daemon.executableURL = bin.appendingPathComponent("wireguard-go")
        daemon.arguments = ["-f","utun"]
        daemon.environment = ["WG_TUN_NAME_FILE":name.path]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath:name.path), let iface = try? String(contentsOf:name).trimmingCharacters(in:.whitespacesAndNewlines), FileManager.default.fileExists(atPath:"/var/run/wireguard/\(iface).sock") { break }
            guard daemon.isRunning else { throw TunnelError("wireguard-go 启动失败") }
            usleep(50000)
        }
        let iface = try String(contentsOf:name).trimmingCharacters(in:.whitespacesAndNewlines)
        func run(_ exe:String,_ args:[String],input:String? = nil) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath:exe); p.arguments = args
            p.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            if input != nil { p.standardInput = pipe }
            try p.run()
            if let input { try pipe.fileHandleForWriting.write(contentsOf:Data(input.utf8)); try pipe.fileHandleForWriting.close() }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw TunnelError("配置 \(iface) 失败：\(URL(fileURLWithPath:exe).lastPathComponent)") }
        }
        try run(bin.appendingPathComponent("wg").path,["setconf",iface,"/dev/stdin"],input:profile.settings)
        let ip = String(profile.address.split(separator:"/")[0])
        try run("/sbin/ifconfig",[iface,"inet",ip,ip,"up"])
        for cidr in profile.routes {
            try run("/sbin/route",["-n","add","-net",cidr,"-interface",iface])

        }
        return iface
    }
}

struct TunnelReadings: Codable {
    let port: UInt16
    let endpoint: String
    let received, sent, handshake: UInt64

    init?(_ iface: String, peer: String) {
        let wg = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("wg").path
        func read(_ field: String) -> [Substring] {
            command(wg,["show",iface,field]).split(whereSeparator:{ $0.isWhitespace })
        }
        let listen = read("listen-port"), remote = read("endpoints"), traffic = read("transfer"), latest = read("latest-handshakes")
        guard let p = listen.first.flatMap({ UInt16($0) }), remote.count == 2, traffic.count == 3, latest.count == 2,
              remote[0] == peer, traffic[0] == peer, latest[0] == peer,
              let rx = UInt64(traffic[1]), let tx = UInt64(traffic[2]), let time = UInt64(latest[1]) else { return nil }
        port = p; endpoint = String(remote[1]); received = rx; sent = tx; handshake = time
    }
}
