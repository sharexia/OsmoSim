import XCTest
@testable import OsmoSimCore

/// SimRig 的联动: 蓝牙事件 → RTMP、机型 / 相机名两边同步、控制口新路由、场景的 RTMP 步骤与条件。
/// 不碰 CoreBluetooth(外设不启动, 蓝牙事件直接投给 rig), RTMP 推到测试内的 MiniRtmpServer。
final class SimRigTests: XCTestCase {
    private func fastRtmp() -> RtmpStreamConfig {
        var c = RtmpStreamConfig()
        c.width = 320
        c.height = 240
        c.fps = 20
        c.bitrateKbps = 400
        c.keyframeIntervalSeconds = 1
        c.noise = false
        c.reconnectDelaySeconds = 0.3
        c.setupTimeoutSeconds = 5
        return c
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return condition()
    }

    private func request(url: String, model: BleCameraModel = .p4, codec: String? = "HEVC") -> BleStreamRequest {
        BleStreamRequest(url: url, resolution: .r480p, resolutionByte: 0x47, fps: 25, bitrateKbps: 1500,
                         model: model, format: model.startStreamingFormat, codec: codec)
    }

    // MARK: - 蓝牙 → RTMP

    func testBleStartStreamingPublishesWithRequestParamsAndStopStops() throws {
        let server = MiniRtmpServer()
        let port = try server.start()
        defer { server.stop() }
        let rig = SimRig(rtmpConfig: fastRtmp())
        defer { rig.stop() }
        let url = "rtmp://127.0.0.1:\(port)/live/osmo-key"

        rig.receive(.startStreaming(request(url: url)))
        XCTAssertTrue(waitUntil(10) { (server.session(0)?.videoFrames ?? 0) >= 2 }, "蓝牙下发推流后 RTMP 应推起来")
        let status = rig.rtmp.status()
        XCTAssertEqual(status.state, .streaming)
        XCTAssertEqual(status.url, url)
        XCTAssertEqual(server.session(0)?.streamKey, "osmo-key")
        XCTAssertEqual(status.config.width, 854)
        XCTAssertEqual(status.config.height, 480)
        XCTAssertEqual(status.config.fps, 25)
        XCTAssertEqual(status.config.bitrateKbps, 1500)
        XCTAssertFalse(status.config.noise, "请求里没有的设置保持原样")
        let log = rig.events.since(0).map(\.text)
        XCTAssertTrue(log.contains { $0.hasPrefix("联动 蓝牙开始推流 → RTMP 854x480 25fps 1500kbps") }, "\(log)")
        XCTAssertTrue(log.contains { $0.contains("App 要 HEVC") }, "App 要 H.265 时应提示只推 H.264")

        rig.receive(.stopStreaming)
        XCTAssertTrue(waitUntil(5) { rig.rtmp.status().state == .idle }, "蓝牙停止推流后 RTMP 应停")
        XCTAssertTrue(waitUntil(3) { server.session(0)?.log.contains("deleteStream") ?? false })
    }

    func testBleStartStreamingWithBadUrlIsLoggedNotStarted() {
        let rig = SimRig(rtmpConfig: fastRtmp())
        defer { rig.stop() }
        rig.receive(.startStreaming(request(url: "http://not-rtmp/x")))
        rig.drain()
        XCTAssertEqual(rig.rtmp.status().state, .idle)
        XCTAssertTrue(rig.events.since(0).contains { $0.kind == .error && $0.text.contains("推流地址无效") })
    }

    // MARK: - 机型 / 相机名

    func testModelAndNameFollowCamera() {
        let rig = SimRig()
        XCTAssertEqual(rig.ble.currentConfig.cameraName, rig.camera.currentConfig.name)
        XCTAssertEqual(rig.ble.currentConfig.model, .p3)

        var c = rig.camera.currentConfig
        c.name = "OsmoSim-0042"
        c.model = .pocket4
        rig.camera.update(config: c)
        XCTAssertTrue(waitUntil(3) {
            let b = rig.ble.currentConfig
            return b.model == .p4 && b.cameraName == "OsmoSim-0042"
        }, "相机改名 / 改机型后蓝牙应跟上: \(rig.ble.currentConfig)")
        XCTAssertEqual(rig.ble.currentConfig.advertisedName, "OsmoSim-P4-0001")

        rig.setModel(.action5Pro)
        XCTAssertTrue(waitUntil(3) { rig.ble.currentConfig.model == .a5p })
    }

    func testBleSideModelChangeDrivesCameraButNameStaysPinned() {
        let rig = SimRig()
        var b = rig.ble.currentConfig
        b.model = .a5p
        b.cameraName = "别的名字"
        b.batteryPercent = 33
        let applied = rig.updateBle(config: b)
        XCTAssertEqual(applied.cameraName, rig.camera.currentConfig.name, "cameraName 只跟相机名走")
        XCTAssertEqual(applied.batteryPercent, 33)
        XCTAssertTrue(waitUntil(3) { rig.camera.currentConfig.model == .action5Pro }, "蓝牙侧改机型, 相机跟着改")
        rig.drain()
        let final = rig.ble.currentConfig
        XCTAssertEqual(final.model, .a5p)
        XCTAssertEqual(final.cameraName, rig.camera.currentConfig.name)
    }

    // MARK: - 控制口

    func testControlServerBleAndRtmpRoutes() throws {
        let rig = SimRig(rtmpConfig: fastRtmp())
        defer { rig.stop() }
        let server = ControlServer(rig: rig, runner: ScenarioRunner(rig: rig), port: 0)
        func post(_ path: String, _ body: String) -> (Int, Data) {
            server.handle(method: "POST", path: path, body: Data(body.utf8))
        }

        let (status, body) = post("/ble/config", #"{"model":"P4","batteryPercent":30,"delays":{"pairMs":5},"cameraName":"x"}"#)
        XCTAssertEqual(status, 200)
        let applied = try JSONDecoder().decode(BleCameraConfig.self, from: body)
        XCTAssertEqual(applied.model, .p4)
        XCTAssertEqual(applied.batteryPercent, 30)
        XCTAssertEqual(applied.delays.pairMs, 5)
        XCTAssertEqual(applied.delays.prepareMs, BleReplyDelays().prepareMs, "没带的延迟保持原值")
        XCTAssertEqual(applied.cameraName, rig.camera.currentConfig.name)
        XCTAssertTrue(waitUntil(3) { rig.camera.currentConfig.model == .pocket4 })
        XCTAssertEqual(post("/ble/config", #"{"model":"P9"}"#).0, 400)

        XCTAssertEqual(post("/rtmp/start", #"{"url":"http://x/y/z"}"#).0, 400)
        XCTAssertEqual(post("/rtmp/pulse", #"{"fault":"stall","seconds":1}"#).0, 200)
        XCTAssertEqual(post("/rtmp/pulse", #"{"fault":"blackhole","seconds":1}"#).0, 400, "相机故障名不是 RTMP 故障")
        XCTAssertEqual(post("/rtmp/action", #"{"name":"bitrate"}"#).0, 400)
        XCTAssertEqual(post("/rtmp/action", #"{"name":"jitter","ms":120}"#).0, 200)
        XCTAssertEqual(post("/rtmp/action", #"{"name":"nope"}"#).0, 400)
        XCTAssertTrue(waitUntil(2) { rig.rtmp.status().jitterMs == 120 })
        XCTAssertEqual(post("/rtmp/faults/reset", "").0, 200)
        XCTAssertTrue(waitUntil(2) { rig.rtmp.status().jitterMs == 0 && rig.rtmp.status().activeFaults.isEmpty })

        let (configStatus, configBody) = post("/rtmp/config", #"{"fps":25,"audioEnabled":false}"#)
        XCTAssertEqual(configStatus, 200)
        let rtmpConfig = try JSONDecoder().decode(RtmpStreamConfig.self, from: configBody)
        XCTAssertEqual(rtmpConfig.fps, 25)
        XCTAssertFalse(rtmpConfig.audioEnabled)
        XCTAssertEqual(rtmpConfig.width, 320, "没带的字段保持原值")

        let (s, statusBody) = server.handle(method: "GET", path: "/status")
        XCTAssertEqual(s, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: statusBody) as? [String: Any])
        XCTAssertNotNil(json["streaming"], "原有字段还在顶层")
        XCTAssertEqual((json["ble"] as? [String: Any])?["advertisedName"] as? String, "OsmoSim-P4-0001")
        XCTAssertEqual((json["rtmp"] as? [String: Any])?["state"] as? String, "idle")
    }

    // MARK: - 场景

    func testScenarioStepDecodingSharesFaultKey() throws {
        let json = #"""
        {"name":"t","steps":[
          {"do":"pulse","fault":"blackhole","seconds":2},
          {"do":"rtmpPulse","fault":"stall","seconds":3},
          {"do":"rtmpDrop","abort":true},
          {"do":"rtmpBitrate","kbps":2500}
        ]}
        """#
        let s = try JSONDecoder().decode(Scenario.self, from: Data(json.utf8))
        XCTAssertEqual(s.steps[0].fault, .blackhole)
        XCTAssertNil(s.steps[0].rtmpFault)
        XCTAssertEqual(s.steps[1].rtmpFault, .stall)
        XCTAssertNil(s.steps[1].fault)
        XCTAssertEqual(s.steps[2].abort, true)
        XCTAssertEqual(s.steps[3].kbps, 2500)

        let again = try JSONDecoder().decode(Scenario.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(again.steps[1].rtmpFault, .stall)
        XCTAssertEqual(again.steps[0].fault, .blackhole)

        let bad = #"{"name":"t","steps":[{"do":"rtmpPulse","fault":"blackhole"}]}"#
        XCTAssertThrowsError(try JSONDecoder().decode(Scenario.self, from: Data(bad.utf8)))
        // 内置场景照旧能导出再读回
        for builtin in BuiltinScenarios.all {
            XCTAssertNoThrow(try JSONDecoder().decode(Scenario.self, from: JSONEncoder().encode(builtin)), builtin.name)
        }
    }

    func testScenarioRtmpStepsAndRepublishedCondition() throws {
        let server = MiniRtmpServer()
        let port = try server.start()
        defer { server.stop() }
        let rig = SimRig(rtmpConfig: fastRtmp())
        defer { rig.stop() }
        let runner = ScenarioRunner(rig: rig)
        XCTAssertTrue(rig.rtmp.start(url: "rtmp://127.0.0.1:\(port)/live/osmo-key"))

        let scenario = Scenario(name: "RTMP 断开后重新 publish", steps: [
            ScenarioStep("waitFor", condition: "rtmpStreaming", timeout: 10),
            ScenarioStep("mark"),
            ScenarioStep("rtmpBitrate", kbps: 800),
            ScenarioStep("rtmpPulse", seconds: 0.3, rtmpFault: .stall),
            ScenarioStep("rtmpDrop", abort: true),
            ScenarioStep("waitFor", condition: "rtmpRepublished", timeout: 10),
            ScenarioStep("waitFor", condition: "rtmpStreaming", timeout: 10),
        ])
        let done = expectation(description: "场景跑完")
        var result: ScenarioState?
        runner.run(scenario) { state in
            result = state
            done.fulfill()
        }
        wait(for: [done], timeout: 25)
        XCTAssertEqual(result?.passed, true, "\(result?.results.map { "\($0.title) \($0.detail)" } ?? [])")
        let status = rig.rtmp.status()
        XCTAssertGreaterThanOrEqual(status.reconnects, 1)
        XCTAssertEqual(status.config.bitrateKbps, 800)
        XCTAssertGreaterThanOrEqual(server.sessionCount, 2)

        // 没有新的 publish 时 rtmpRepublished 不成立
        let idle = expectation(description: "无重连场景跑完")
        var idleResult: ScenarioState?
        runner.run(Scenario(name: "不该成立", steps: [
            ScenarioStep("mark"),
            ScenarioStep("waitFor", condition: "rtmpRepublished", timeout: 0.5),
        ])) { state in
            idleResult = state
            idle.fulfill()
        }
        wait(for: [idle], timeout: 5)
        XCTAssertEqual(idleResult?.passed, false)
    }
}
