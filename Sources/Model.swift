import Foundation
import SwiftUI
import AppKit
import ServiceManagement

struct Rule: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var udp: Bool
    var local: String
    var host: String
    var port: String
    var enabled = true
    var proto: String { udp ? "UDP" : "TCP" }
}
struct Config: Codable, Equatable {
    var mac = "6c:1f:f7:6e:62:c1"
    var rules = [
        Rule(name:"WireGuard",udp:true,local:"51821",host:"ipv4.admxj.pw",port:"51820"),
        Rule(name:"Clash",udp:false,local:"3831",host:"tun.9m.wiki",port:"3830",enabled:false)
    ]
    var invalid: String? {
        guard mac.range(of:"^([a-fA-F0-9]{2}:){5}[a-fA-F0-9]{2}$",options:.regularExpression) != nil else {return "MAC 格式应为 6c:1f:f7:6e:62:c1"}
        var keys = Set<String>()
        for r in rules {
            guard !r.name.trimmingCharacters(in:.whitespaces).isEmpty,
                  !r.host.isEmpty, r.host.count <= 253,
                  r.host.range(of:"^[A-Za-z0-9.-]+$",options:.regularExpression) != nil,
                  r.host.split(separator:".",omittingEmptySubsequences:false).allSatisfy({ !$0.isEmpty && $0.count <= 63 }) else { return "请填写名称和有效的域名或 IPv4 地址" }
            guard let a=Int(r.local), (1024...65535).contains(a), let b=Int(r.port), (1...65535).contains(b) else {return "本地端口范围 1024–65535，目标端口范围 1–65535"}
            if r.enabled && !keys.insert("\(r.proto):\(a)").inserted {return "重复的监听端口 \(r.proto) \(a)"}
        }
        return nil
    }
}
struct LinkInfo: Equatable {
    let device:String, mac:String, ip:String
}
struct Snapshot {
    var links:[LinkInfo] = []
    var primary = ""
    var ips:[String:String] = [:]
    var failed = Set<String>()
}
func command(_ path:String, _ args:[String]) -> String {
    let p=Process(), out=Pipe()
    p.executableURL=URL(fileURLWithPath:path)
    p.arguments=args
    p.standardOutput=out
    p.standardError=FileHandle.nullDevice
    do {try p.run()} catch {return ""}
    let d=out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding:d,as:UTF8.self)
}
func hardwareMACAddresses() -> [String:String] {
    // ifconfig can redact MAC addresses for child processes on macOS.
    let hardwarePorts=command("/usr/sbin/networksetup",["-listallhardwareports"])
    var hardwareMACs=[String:String]()
    var device=""
    for line in hardwarePorts.components(separatedBy:"\n") {
        if line.hasPrefix("Hardware Port:") {
            device=""
        } else if line.hasPrefix("Device: ") {
            device=String(line.dropFirst("Device: ".count))
        } else if line.hasPrefix("Ethernet Address: "), !device.isEmpty {
            let address=String(line.dropFirst("Ethernet Address: ".count)).lowercased()
            if address != "02:00:00:00:00:00" && address != "00:00:00:00:00:00" {
                hardwareMACs[device]=address
            }
        }
    }
    return hardwareMACs
}

func physicalLinks() -> [LinkInfo] {
    let raw=command("/sbin/ifconfig",["-a"])
    let hardwareMACs=hardwareMACAddresses()
    var links=[LinkInfo]()
    var name="", mac="", ip="", up=false
    func append() {
        guard up && !ip.isEmpty else {return}
        let address=hardwareMACs[name] ?? mac
        guard !address.isEmpty && address != "02:00:00:00:00:00" && address != "00:00:00:00:00:00" else {return}
        links.append(LinkInfo(device:name,mac:address,ip:ip))
    }
    for line in raw.components(separatedBy:"\n") where !line.isEmpty {
        let cols=line.split(whereSeparator:{$0.isWhitespace})
        guard cols.count>=2 else {continue}
        if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
            append()
            name=String(cols[0].dropLast())
            up=name.range(of:"^en[0-9]+$",options:.regularExpression) != nil && line.contains("UP") && line.contains("RUNNING")
            ip=""; mac=""
        } else if cols[0]=="ether" {mac=cols[1].lowercased()}
        else if cols[0]=="inet" && ip.isEmpty && !cols[1].hasPrefix("169.254.") {ip=String(cols[1])}
        else if cols[0]=="status:" && cols[1]=="inactive" {up=false}
    }
    append()
    return links
}
func field(_ raw:String,_ key:String) -> String {
    for line in raw.components(separatedBy:"\n") {
        let parts=line.split(whereSeparator:{$0.isWhitespace})
        if parts.count > 1 && String(parts[0]) == key + ":" {return String(parts[1])}
    }
    return ""
}
func allowed(_ s:String) -> Bool {
    var a=in_addr()
    guard inet_pton(AF_INET,s,&a)==1 else {return false}
    let ip=UInt32(bigEndian:a.s_addr), first=ip >> 24
    return first>0 && first != 127 && first<224 && (ip >> 16) != 0xa9fe && (ip >> 17) != 0x6309
}
// Called only by one serial background queue. DNS never blocks the transport loop.
final class Resolver {
    private var cache=[String:(String,Date)]()
    private let session: URLSession = {
        let c=URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest=5
        c.timeoutIntervalForResource=7
        c.urlCache=nil
        return URLSession(configuration:c)
    }()
    func fetch(_ host:String) -> String? {
        guard let url=URL(string:"https://doh.pub/dns-query?name=\(host)&type=A") else {return nil}
        var req=URLRequest(url:url)
        req.setValue("application/dns-json",forHTTPHeaderField:"Accept")
        let done=DispatchSemaphore(value:0)
        final class Box: @unchecked Sendable {var result:String?}
        let box=Box()
        let task=session.dataTask(with:req) {data,response,_ in
            defer {done.signal()}
            guard (response as? HTTPURLResponse)?.statusCode==200, let d=data,
                  let o=(try? JSONSerialization.jsonObject(with:d)) as? [String:Any],
                  (o["Status"] as? Int)==0, let rows=o["Answer"] as? [[String:Any]] else {return}
            for row in rows where row["type"] as? Int == 1 {
                if let ip=row["data"] as? String, allowed(ip) {box.result=ip;break}
            }
        }
        task.resume()
        if done.wait(timeout:.now()+8) == .timedOut {task.cancel();return nil}
        return box.result
    }
    func scan(_ config:Config) -> Snapshot {
        var s=Snapshot()
        for host in Set(config.rules.filter{$0.enabled}.map{$0.host}) {
            if allowed(host) {s.ips[host]=host;continue}
            if host.allSatisfy({$0.isNumber || $0=="."}) {s.failed.insert(host);continue}
            if let (ip,date)=cache[host],Date().timeIntervalSince(date)<60 {s.ips[host]=ip;continue}
            if let ip=fetch(host) {cache[host]=(ip,Date());s.ips[host]=ip}
            else {
                s.failed.insert(host)
                if let (ip,date)=cache[host], Date().timeIntervalSince(date)<300 {s.ips[host]=ip}
            }
        }
        s.links=physicalLinks()
        s.primary=field(command("/sbin/route",["-n","get","default"]),"interface")
        if !s.links.contains(where:{$0.device==s.primary}) {
            let lines=command("/usr/sbin/scutil",["--nwi"]).components(separatedBy:"\n")
            let order: [String] = lines.compactMap{$0.split(whereSeparator:{$0.isWhitespace}).first.map { word in String(word) }}
            s.primary=order.first(where:{n in s.links.contains{$0.device==n}}) ?? ""
        }
        return s
    }
}
final class Manager: ObservableObject {
    let config: Config

    init() {
        let data = UserDefaults.standard.data(forKey:"networkrelay.settings.v1") ?? Data()
        let saved = (try? JSONDecoder().decode(Config.self,from:data)) ?? Config()
        config = saved.invalid == nil ? saved : Config()
    }
}
