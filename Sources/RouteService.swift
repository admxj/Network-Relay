import Foundation
import Darwin

// launchd accepts the connection and supplies it on stdin to a fresh worker.
enum RouteService {
    static let label = "pw.admxj.networkrelay.routes"
    static let socket = "/var/run/" + label + ".sock"
    static let root = "/Library/PrivilegedHelperTools/" + label
    struct Request: Codable {
        let callback, mac, host, port: String
        let profile: Data?
    }

    static func install(_ uid: uid_t) throws {
        guard geteuid() == 0, uid > 0, let executable = Bundle.main.executableURL else { throw TunnelError("安装服务需要管理员授权") }
        let fm = FileManager.default
        let folder = URL(fileURLWithPath:root)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o755])
        for name in ["NetworkRelay","wireguard-go","wg"] {
            let data = try Data(contentsOf:executable.deletingLastPathComponent().appendingPathComponent(name))
            let dest = folder.appendingPathComponent(name)
            try data.write(to:dest,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:dest.path)
        }
        let plist = "/Library/LaunchDaemons/"+label+".plist"
        let spec: [String:Any] = ["Label":label,"ProgramArguments":[root+"/NetworkRelay","--route-worker",String(uid)],"inetdCompatibility":["Wait":false],"Sockets":["Listeners":["SockPathName":socket,"SockPathMode":438]]]
        let data = try PropertyListSerialization.data(fromPropertyList:spec,format:.xml,options:0)
        try data.write(to:URL(fileURLWithPath:plist),options:.atomic)
        try fm.setAttributes([.posixPermissions:0o644],ofItemAtPath:plist)
        let launch = Process()
        launch.executableURL = URL(fileURLWithPath:"/bin/launchctl")
        launch.arguments = ["bootstrap","system",plist]
        try launch.run(); launch.waitUntilExit()
        guard launch.terminationStatus == 0 else { throw TunnelError("注册后台服务失败") }
    }

    static func client(_ args: [String]) throws {
        guard let callback = args.first, args.count == 4 || args.count == 6 else { throw TunnelError("启动参数无效") }
        let profile = args.count == 6 ? try Data(contentsOf:URL(fileURLWithPath:args[2])) : nil
        let tail = Array(args.suffix(3))
        let request = Request(callback:callback,mac:tail[0],host:tail[1],port:tail[2],profile:profile)
        let payload = try JSONEncoder().encode(request)
        guard payload.count < 65536 else { throw TunnelError("配置过大") }
        if !FileManager.default.fileExists(atPath:socket) {
            let installer = Process()
            installer.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
            installer.arguments = ["-e", PFInterface.authorizationScript,Bundle.main.executableURL!.path,"--install-route-service",String(getuid())]
            try installer.run(); installer.waitUntilExit()
            guard installer.terminationStatus == 0 else { throw TunnelError("后台服务安装未完成") }
        }
        let fd = nr_pf_socket(socket,0)
        guard fd >= 0 else { throw TunnelError("无法连接主机路由服务") }
        let stream = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var uid:uid_t = 1, gid:gid_t = 0
        guard getpeereid(fd,&uid,&gid) == 0 && uid == 0 else { throw TunnelError("后台服务身份无效") }
        try stream.write(contentsOf:payload)
        shutdown(fd,SHUT_WR)
        guard try stream.readToEnd() == Data([0]) else { throw TunnelError("主机路由服务运行失败") }
    }

    static func worker(_ allowed: uid_t) throws {
        var uid:uid_t = 0, gid:gid_t = 0
        guard geteuid() == 0, allowed > 0, getpeereid(0,&uid,&gid) == 0, uid == allowed else { throw TunnelError("请求身份无效") }
        var data = Data()
        while let part = try FileHandle.standardInput.read(upToCount:4096), !part.isEmpty {
            data.append(part)
            guard data.count < 65536 else { throw TunnelError("请求过大") }
        }
        let r = try JSONDecoder().decode(Request.self,from:data)
        guard r.callback.range(of:"^/tmp/networkrelay-pf[.][A-Za-z0-9]{8}/control$",options:.regularExpression) != nil,
              r.mac.range(of:"^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$",options:.regularExpression) != nil,
              r.host.range(of:"^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$",options:.regularExpression) != nil, UInt16(r.port) != nil else { throw TunnelError("无效的路由请求") }
        let folder = URL(fileURLWithPath:"/var/run/"+label+"-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:folder) }
        var args = [r.callback,"--host-route-only"]
        if let profile = r.profile {
            let url = folder.appendingPathComponent("profile")
            try profile.write(to:url)
            args += ["--wg-profile",url.path]
        }
        let reply = dup(STDOUT_FILENO)
        guard reply >= 0 else { throw TunnelError("服务连接已关闭") }
        _ = fcntl(reply,F_SETFD,FD_CLOEXEC)
        defer { close(reply) }
        var code = UInt8(clamping:PFTransparent.runUI(args+[r.mac,r.host,r.port], expectedUID:allowed))
        _ = write(reply,&code,1)
    }
}
