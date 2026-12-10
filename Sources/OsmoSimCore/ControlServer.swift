import Foundation
import Network

/// 本机控制口: 只监听 127.0.0.1, 给脚本 / CI / Claude 驱动自动测试。请求与响应都是 JSON。
///
///   GET  /status                       状态快照(含 ble / rtmp 摘要)
///   GET  /events?since=<id>            事件(增量)
///   GET  /faults                       当前故障
///   POST /faults        FaultPatch     改故障(只改带了的字段)
///   POST /faults/reset                 清掉全部故障
///   POST /pulse         {"fault":"blackhole","seconds":8}
///   POST /action        {"name":"rotate"|"keyframe"|"reboot","seconds":10}
///   GET  /config                       当前码流配置
///   POST /config        ConfigPatch    含机型 {"model":"pocket3"|"pocket4"|"action5Pro"}
///   GET  /control?since=<id>           相机参数 / 云台状态 + 收到的控制命令(增量)
///   POST /control/reset                相机参数 / 云台回到机型默认值
///   POST /control/adjust {"evThirds":3,"whiteBalanceKelvin":5600,"zoom":2} 在相机上直接调(不经 App), 订阅了的状态推给 App
///   控制命令的故障(controlReplyDelayMs / controlDropReplies / controlErrorCode / controlStuck)走 POST /faults
///   GET  /scenarios                    内置场景名
///   POST /scenario      Scenario JSON  开跑自定义场景
///   POST /scenario/builtin {"name":"..."}
///   GET  /scenario                     场景进度与结果
///   POST /scenario/stop
///
///   蓝牙(BLE 外设):
///   GET  /ble                          外设状态 + 相机状态机 + 当前设置
///   POST /ble/config    局部 JSON      只改带了的字段(delays 逐字段合并); 机型两边一起变, cameraName 只跟相机名走
///   POST /ble/start | /ble/stop | /ble/reset     起停外设; reset = 相机复位(忘掉配对、回 AP、停推流)
///
///   RTMP 推流端(蓝牙 startStreaming 时自动开推, 这里可手动):
///   GET  /rtmp/status
///   POST /rtmp/start    {"url":"rtmp://主机:端口/应用/流密钥"}
///   POST /rtmp/stop
///   POST /rtmp/pulse    {"fault":"stall"|"hold"|"dropAudio"|"dropVideo"|"refuseReconnect","seconds":5}
///   POST /rtmp/action   {"name":"drop"} 关 TCP(FIN) | {"name":"abort"} 拆 TCP(RST)
///                       | {"name":"bitrate","kbps":3000} | {"name":"jitter","ms":200}(0 = 关)
///   POST /rtmp/faults/reset
///   GET  /rtmp/config
///   POST /rtmp/config   局部 JSON      RtmpStreamConfig 的字段(分辨率 / 帧率 / 码率即时生效, 音频与 chunk 下次连接生效)
public final class ControlServer: @unchecked Sendable {
    public let port: UInt16
    private let rig: SimRig
    private var camera: FakeCamera { rig.camera }
    private let runner: ScenarioRunner
    private let queue = DispatchQueue(label: "osmosim.control")
    private var listener: NWListener?

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    public init(rig: SimRig, runner: ScenarioRunner, port: UInt16 = 8730) {
        self.rig = rig
        self.runner = runner
        self.port = port
    }

    public func start() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        guard let listener = try? NWListener(using: params) else {
            camera.events.add(.error, "控制口 127.0.0.1:\(port) 监听失败")
            return
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.camera.events.add(.net, "控制口就绪: http://127.0.0.1:\(self.port)/status")
            case .failed(let error): self.camera.events.add(.error, "控制口出错: \(error)")
            default: break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, buffer: Data())
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let request = Self.parse(buf) {
                let (status, body) = self.route(request)
                self.respond(conn, status: status, body: body)
                return
            }
            if isComplete || error != nil || buf.count > (1 << 20) {
                conn.cancel()
                return
            }
            self.read(conn, buffer: buf)
        }
    }

    private struct Request {
        let method: String
        let path: String
        let query: [String: String]
        let body: Data
    }

    private static func parse(_ data: Data) -> Request? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: data[data.startIndex..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        var contentLength = 0
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2, kv[0].lowercased() == "content-length" {
                contentLength = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = headerEnd.upperBound
        guard data.distance(from: bodyStart, to: data.endIndex) >= contentLength else { return nil }
        let body = data[bodyStart..<data.index(bodyStart, offsetBy: contentLength)]
        let target = String(parts[1])
        let components = URLComponents(string: target)
        var query: [String: String] = [:]
        components?.queryItems?.forEach { query[$0.name] = $0.value ?? "" }
        return Request(method: String(parts[0]).uppercased(), path: components?.path ?? target, query: query, body: Data(body))
    }

    private func respond(_ conn: NWConnection, status: Int, body: Data) {
        let reason = status == 200 ? "OK" : (status == 404 ? "Not Found" : "Bad Request")
        var out = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func json<T: Encodable>(_ value: T) -> (Int, Data) {
        (200, (try? Self.encoder.encode(value)) ?? Data("{}".utf8))
    }

    private func error(_ status: Int, _ message: String) -> (Int, Data) {
        (status, (try? Self.encoder.encode(["error": message])) ?? Data())
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) -> T? {
        try? JSONDecoder().decode(type, from: data)
    }

    private struct PulseRequest: Codable { let fault: PulseFault; let seconds: Double }
    private struct ActionRequest: Codable { let name: String; let seconds: Double?; let address: String? }
    private struct NameRequest: Codable { let name: String }
    private struct UrlRequest: Codable { let url: String }
    private struct RtmpPulseRequest: Codable { let fault: RtmpFault; let seconds: Double }
    private struct RtmpActionRequest: Codable { let name: String; let kbps: Int?; let ms: Int? }

    /// 不经 HTTP 直接走路由(测试用)。
    func handle(method: String, path: String, query: [String: String] = [:], body: Data = Data()) -> (Int, Data) {
        route(Request(method: method, path: path, query: query, body: body))
    }

    /// 局部 JSON 合并到一份 Codable 设置上(只改带了的顶层字段)。
    private func patched<T: Codable>(_ value: T, with data: Data) -> T? {
        guard var base = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value))) as? [String: Any],
              let patch = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        base.merge(patch) { _, new in new }
        guard let merged = try? JSONSerialization.data(withJSONObject: base) else { return nil }
        return try? JSONDecoder().decode(T.self, from: merged)
    }

    private func route(_ r: Request) -> (Int, Data) {
        if r.path.hasPrefix("/ble") { return routeBle(r) }
        if r.path.hasPrefix("/rtmp") { return routeRtmp(r) }
        switch (r.method, r.path) {
        case ("GET", "/status"):
            return json(rig.snapshot())
        case ("GET", "/events"):
            return json(camera.events.since(Int(r.query["since"] ?? "0") ?? 0))
        case ("GET", "/faults"):
            return json(camera.currentFaults)
        case ("POST", "/faults"):
            guard let patch = decode(FaultPatch.self, r.body) else { return error(400, "FaultPatch JSON 解析失败") }
            camera.patch(patch)
            return json(["ok": true])
        case ("POST", "/faults/reset"):
            camera.resetFaults()
            return json(["ok": true])
        case ("POST", "/pulse"):
            guard let p = decode(PulseRequest.self, r.body) else {
                return error(400, "需要 {\"fault\": \(PulseFault.allCases.map(\.rawValue)), \"seconds\": N}")
            }
            camera.pulse(p.fault, seconds: p.seconds)
            return json(["ok": true])
        case ("POST", "/action"):
            guard let a = decode(ActionRequest.self, r.body) else { return error(400, "需要 {\"name\": ...}") }
            switch a.name {
            case "rotate": camera.rotate()
            case "keyframe": camera.requestKeyframe()
            case "reboot": camera.reboot(seconds: a.seconds ?? 10)
            case "endOutage": camera.endOutage(reason: "控制口结束故障")
            case "moveIp":
                let target = a.address == "*" ? nil : (a.address ?? camera.alternateAddress())
                if a.address == nil && target == nil {
                    return error(400, "Mac 同一块网卡上只有一个地址, 先 sudo ifconfig en0 alias <IP> 255.255.255.255, 或在 address 里指定")
                }
                camera.moveAddress(to: target, outage: a.seconds ?? 5)
            default: return error(400, "未知动作 \(a.name)")
            }
            return json(["ok": true])
        case ("GET", "/control"):
            return json(camera.controlReport(since: Int(r.query["since"] ?? "0") ?? 0))
        case ("POST", "/control/reset"):
            camera.resetControl()
            return json(["ok": true])
        case ("POST", "/control/adjust"):
            guard let a = decode(CameraAdjustment.self, r.body) else { return error(400, "CameraAdjustment JSON 解析失败") }
            camera.adjustOnCamera(a)
            return json(["ok": true])
        case ("GET", "/config"):
            return json(camera.currentConfig)
        case ("POST", "/config"):
            guard let patch = decode(ConfigPatch.self, r.body) else { return error(400, "ConfigPatch JSON 解析失败") }
            var c = camera.currentConfig
            patch.apply(to: &c)
            camera.update(config: c)
            return json(c)
        case ("GET", "/matrix"):
            return json(Matrix.cases(seed: UInt64(r.query["seed"] ?? "1") ?? 1))
        case ("GET", "/scenarios"):
            return json(BuiltinScenarios.all.map { ["name": $0.name, "description": $0.description ?? ""] })
        case ("POST", "/scenario"):
            guard let s = decode(Scenario.self, r.body) else { return error(400, "Scenario JSON 解析失败") }
            runner.run(s)
            return json(["ok": true])
        case ("POST", "/scenario/builtin"):
            guard let n = decode(NameRequest.self, r.body),
                  let s = BuiltinScenarios.all.first(where: { $0.name == n.name }) else { return error(404, "没有这个内置场景") }
            runner.run(s)
            return json(["ok": true])
        case ("GET", "/scenario"):
            return json(runner.currentState)
        case ("POST", "/scenario/stop"):
            runner.stop()
            return json(["ok": true])
        default:
            return error(404, "没有 \(r.method) \(r.path)")
        }
    }

    private func routeBle(_ r: Request) -> (Int, Data) {
        switch (r.method, r.path) {
        case ("GET", "/ble"):
            return json(rig.ble.snapshot())
        case ("POST", "/ble/config"):
            guard let merged = try? rig.ble.currentConfig.merged(withJSON: r.body) else {
                return error(400, "BleCameraConfig 局部 JSON 解析失败(机型取值 \(BleCameraModel.allCases.map(\.rawValue)))")
            }
            return json(rig.updateBle(config: merged))
        case ("POST", "/ble/start"):
            rig.startBle()
            return json(["ok": true])
        case ("POST", "/ble/stop"):
            rig.stopBle()
            return json(["ok": true])
        case ("POST", "/ble/reset"):
            rig.ble.resetCamera()
            return json(["ok": true])
        default:
            return error(404, "没有 \(r.method) \(r.path)")
        }
    }

    private func routeRtmp(_ r: Request) -> (Int, Data) {
        let rtmp = rig.rtmp
        switch (r.method, r.path) {
        case ("GET", "/rtmp/status"):
            return json(rtmp.status())
        case ("POST", "/rtmp/start"):
            guard let u = decode(UrlRequest.self, r.body) else { return error(400, "需要 {\"url\": \"rtmp://主机:端口/应用/流密钥\"}") }
            guard rtmp.start(url: u.url) else { return error(400, "地址无效: \(u.url)") }
            return json(["ok": true])
        case ("POST", "/rtmp/stop"):
            rtmp.stop()
            return json(["ok": true])
        case ("POST", "/rtmp/pulse"):
            guard let p = decode(RtmpPulseRequest.self, r.body) else {
                return error(400, "需要 {\"fault\": \(RtmpFault.allCases.map(\.rawValue)), \"seconds\": N}")
            }
            rtmp.pulse(p.fault, seconds: p.seconds)
            return json(["ok": true])
        case ("POST", "/rtmp/action"):
            guard let a = decode(RtmpActionRequest.self, r.body) else { return error(400, "需要 {\"name\": ...}") }
            switch a.name {
            case "drop": rtmp.dropConnection(abort: false)
            case "abort": rtmp.dropConnection(abort: true)
            case "bitrate":
                guard let kbps = a.kbps else { return error(400, "bitrate 需要 kbps") }
                rtmp.setBitrate(kbps: kbps)
            case "jitter":
                guard let ms = a.ms else { return error(400, "jitter 需要 ms") }
                rtmp.setJitter(ms: ms)
            default: return error(400, "未知动作 \(a.name)(drop / abort / bitrate / jitter)")
            }
            return json(["ok": true])
        case ("POST", "/rtmp/faults/reset"):
            rtmp.resetFaults()
            return json(["ok": true])
        case ("GET", "/rtmp/config"):
            return json(rtmp.currentConfig)
        case ("POST", "/rtmp/config"):
            guard let c = patched(rtmp.currentConfig, with: r.body) else { return error(400, "RtmpStreamConfig 局部 JSON 解析失败") }
            rtmp.update(config: c)
            return json(c)
        default:
            return error(404, "没有 \(r.method) \(r.path)")
        }
    }
}
