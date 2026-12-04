import Foundation
import Network

/// 本机控制口: 只监听 127.0.0.1, 给脚本 / CI / Claude 驱动自动测试。请求与响应都是 JSON。
///
///   GET  /status                       状态快照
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
///   控制命令的故障(controlReplyDelayMs / controlDropReplies / controlErrorCode / controlStuck)走 POST /faults
///   GET  /scenarios                    内置场景名
///   POST /scenario      Scenario JSON  开跑自定义场景
///   POST /scenario/builtin {"name":"..."}
///   GET  /scenario                     场景进度与结果
///   POST /scenario/stop
public final class ControlServer: @unchecked Sendable {
    public let port: UInt16
    private let camera: FakeCamera
    private let runner: ScenarioRunner
    private let queue = DispatchQueue(label: "osmosim.control")
    private var listener: NWListener?

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    public init(camera: FakeCamera, runner: ScenarioRunner, port: UInt16 = 8730) {
        self.camera = camera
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

    private func route(_ r: Request) -> (Int, Data) {
        switch (r.method, r.path) {
        case ("GET", "/status"):
            return json(camera.snapshot())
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
}
