import OsmoSimCore
import SwiftUI

// MARK: - 蓝牙

struct BluetoothView: View {
    @EnvironmentObject var model: SimModel
    @State private var idDraft = ""

    private struct DelayRow {
        let title: String
        let keyPath: WritableKeyPath<BleReplyDelays, Int>
    }

    private let delayRows: [DelayRow] = [
        DelayRow(title: "配对 07/45", keyPath: \.pairMs),
        DelayRow(title: "回 00 02 后相机发确认 07/46", keyPath: \.confirmRequestMs),
        DelayRow(title: "停止推流(清残留)", keyPath: \.stopMs),
        DelayRow(title: "停止推流(推流中)", keyPath: \.stopWhileStreamingMs),
        DelayRow(title: "准备直播 02/E1", keyPath: \.prepareMs),
        DelayRow(title: "配网 07/47(RTMP 推流链)", keyPath: \.setupWifiMs),
        DelayRow(title: "图像稳定 02/8E", keyPath: \.configureMs),
        DelayRow(title: "启动推流 08/78", keyPath: \.startStreamingMs),
        DelayRow(title: "推流确认 confirm", keyPath: \.confirmMs),
        DelayRow(title: "扫描 07/AB", keyPath: \.scanReplyMs),
        DelayRow(title: "扫描回包后推 AP 列表", keyPath: \.accessPointListMs),
        DelayRow(title: "身份 07/07", keyPath: \.identityMs),
        DelayRow(title: "录像模式 02/E1 [01]", keyPath: \.videoModeMs),
        DelayRow(title: "角色 07/39", keyPath: \.roleMs),
        DelayRow(title: "切 STA 07/48", keyPath: \.switchStationMs),
        DelayRow(title: "Pocket 4 切 STA 后角色读回", keyPath: \.roleSwitchMs),
        DelayRow(title: "入网成功 07/47(低延迟)", keyPath: \.stationJoinMs),
        DelayRow(title: "已在网上 00 00 00", keyPath: \.alreadyOnNetworkMs),
    ]

    var body: some View {
        let s = model.bleSnapshot
        let cam = s.camera
        Form {
            Section("蓝牙外设") {
                HStack {
                    Circle().fill(s.running ? (s.advertising ? Color.green : Color.orange) : Color.gray).frame(width: 10, height: 10)
                    Text(s.advertisedName).font(.headline).textSelection(.enabled)
                    Spacer()
                    Button(s.running ? "停止蓝牙" : "启动蓝牙") {
                        if s.running { model.rig.stopBle() } else { model.rig.startBle() }
                    }
                    Button("相机复位") { model.rig.ble.resetCamera() }
                        .help("忘掉配对、回到 AP 角色、停止推流(RTMP 跟着停); 蓝牙连接保持")
                }
                Text("App(Android / iOS Debug 包)按广播名 OsmoSim-<P3|P4|A5P>-<编号> 认机型。停止蓝牙不停 RTMP: 真相机断了蓝牙也照推, 要停推点相机复位或在 RTMP 页停。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("实时状态") {
                StatusRow("蓝牙", Self.bluetoothTitle(s.bluetooth), good: s.running ? s.bluetooth == "poweredOn" : nil)
                StatusRow("蓝牙权限", Self.authorizationTitle(s.authorization),
                          good: s.authorization == "allowedAlways" ? true
                              : (s.authorization == "notDetermined" ? nil : false))
                StatusRow("广播中", s.advertising ? "是" : "否", good: s.running ? s.advertising : nil)
                StatusRow("连着的手机(订阅 FFF4)", "\(s.subscribers)")
                if let length = s.maximumUpdateValueLength {
                    StatusRow("可用通知长度(MTU - 3)", "\(length)", good: length >= BlePeripheral.minimumUsableLength)
                    if length < BlePeripheral.minimumUsableLength {
                        Text("协商出的 MTU 偏小(< \(BlePeripheral.minimumUsableLength)): App 要求单次可写 ≥ 256 字节, Android 端会以 MTU 不足放弃连接")
                            .font(.caption).foregroundStyle(.red)
                    }
                } else {
                    StatusRow("可用通知长度(MTU - 3)", "—")
                }
                StatusRow("已配对", cam.paired ? "是" : (cam.awaitingConfirmation ? "等相机上确认" : "否"), good: cam.connected ? cam.paired : nil)
                StatusRow("直播准备 02/E1", cam.livePrepared ? "是" : "否")
                StatusRow("推流中", cam.streaming ? "是" : (cam.waitingForConfirm ? "等 App 追发 confirm" : "否"),
                          good: cam.streaming ? true : nil)
                if let stream = cam.stream {
                    StatusRow("推流地址", stream.url)
                    Text(stream.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                StatusRow("Wi-Fi 角色 / 最近 SSID", "\(cam.wifiRole) / \(cam.lastSsid ?? "—")")
                StatusRow("收: 写入 / 帧 / 坏帧", "\(s.writesIn) / \(s.framesIn) / \(s.badFrames)", good: s.badFrames == 0 ? nil : false)
                StatusRow("发: 帧 / 分片 / 排队", "\(s.framesOut) / \(s.chunksOut) / \(s.queuedChunks)")
                StatusRow("发送队列满 / 无人订阅丢帧", "\(s.backpressureHits) / \(s.droppedNoSubscriber)")
                StatusRow("命令 / 保活 / 状态包", "\(cam.commands) / \(cam.keepalives) / \(cam.statusPushes)")
            }

            Section("相机设置(改了即时生效)") {
                Picker("机型", selection: model.configBinding(\.model)) {
                    ForEach(CameraModel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("与「联调设置」的机型是同一个: 广播名、DUML 控制命令、预览行为一起变。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("编号(广播名 OsmoSim-<机型>-<编号>)", text: $idDraft)
                        .onSubmit { applyId() }
                    Button("应用") { applyId() }.disabled(idDraft.isEmpty || idDraft == model.bleConfig.id)
                }
                StatusRow("身份 07/07(= 相机名)", model.bleConfig.cameraName)
                Picker("配对 07/45", selection: model.bleBinding(\.pairing)) {
                    ForEach(BlePairingMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("配网 / 入网结果 07/47", selection: model.bleBinding(\.wifiJoinResult)) {
                    ForEach(BleWifiJoinResult.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("RTMP 推流链只认 00 00; 低延迟入网 00 00 与 00 00 00 都算成功。相机\"加入\"的是 App 发来的任何 Wi-Fi, 不真的入网(Mac 本来就在局域网上)。")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper("推流中状态包电量 \(model.bleConfig.batteryPercent)%", value: model.bleBinding(\.batteryPercent), in: 0...100, step: 5)
                Toggle("AP 列表即使装得下也拆 2 片推(测 App 的分片合并)", isOn: model.bleBinding(\.splitAccessPointList))
                Toggle("启动推流载荷须与机型相符(Pocket 4 JSON, 其它二进制), 不符照回 00 但不推流", isOn: model.bleBinding(\.strictPayloadFormat))
            }

            Section("回包延迟") {
                DisclosureGroup("各条回包延迟(默认取自真机日志)") {
                    ForEach(delayRows, id: \.title) { row in
                        let path = (\BleCameraConfig.delays).appending(path: row.keyPath)
                        Stepper("\(row.title) \(model.bleConfig[keyPath: path]) ms", value: model.bleBinding(path), in: 0...30000, step: 100)
                    }
                }
                HStack {
                    Button("全部置 0(最快)") { model.bleBinding(\.delays).wrappedValue = .immediate }
                    Button("恢复真机默认") { model.bleBinding(\.delays).wrappedValue = BleReplyDelays() }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { idDraft = model.bleConfig.id }
        .onChange(of: model.bleConfig.id) { _, id in idDraft = id }
    }

    /// 编号回车或点应用才生效: 每改一次广播名外设都要重新广播, 不按键实时改。
    private func applyId() {
        let id = idDraft.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return }
        model.bleBinding(\.id).wrappedValue = id
    }

    static func bluetoothTitle(_ state: String) -> String {
        switch state {
        case "poweredOn": return "已打开"
        case "poweredOff": return "已关闭(打开系统蓝牙)"
        case "unauthorized": return "未授权"
        case "unsupported": return "不支持外设模式"
        case "resetting": return "重置中"
        case "notStarted": return "未启动"
        default: return "未知"
        }
    }

    static func authorizationTitle(_ state: String) -> String {
        switch state {
        case "allowedAlways": return "已允许"
        case "denied": return "已拒绝(系统设置 → 隐私与安全性 → 蓝牙)"
        case "restricted": return "受限"
        case "notDetermined": return "未决定(启动蓝牙时弹窗)"
        case "missingUsageDescription": return "Info.plist 缺蓝牙用途说明"
        default: return "未知"
        }
    }
}

// MARK: - RTMP

struct RtmpView: View {
    @EnvironmentObject var model: SimModel

    var body: some View {
        let s = model.rtmpStatus
        let c = s.config
        let rtmp = model.rig.rtmp
        Form {
            Section("推流状态") {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Rectangle().fill(Color.black)
                        if let image = model.rtmpPreview {
                            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        }
                    }
                    .frame(width: 320, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 4) {
                        StatusRow("状态", s.state.title, good: s.state == .streaming ? true : (s.state == .idle ? nil : false))
                        StatusRow("地址", s.url ?? "—")
                        StatusRow("连接 / 重连 / publish", "\(s.connections) / \(s.reconnects) / \(s.publishes)")
                        StatusRow("帧率 / 码率", "\(s.fps) fps / \(s.kbps) kbps")
                        StatusRow("设定", "\(c.width)x\(c.height) \(Int(c.fps))fps \(c.bitrateKbps)kbps")
                        StatusRow("已发 视频 / 音频", "\(s.videoFramesSent) / \(s.audioFramesSent)")
                        StatusRow("丢掉 视频 / 音频", "\(s.videoFramesDropped) / \(s.audioFramesDropped)",
                                  good: s.videoFramesDropped + s.audioFramesDropped == 0 ? nil : false)
                        StatusRow("待发字节 / 排队消息", "\(s.pendingSendBytes) / \(s.queuedMessages)")
                    }
                }
                if let error = s.lastError {
                    Text("最近错误: \(error)").foregroundStyle(.red).textSelection(.enabled)
                }
                if !s.activeFaults.isEmpty {
                    Text("进行中的故障: " + s.activeFaults.sorted { $0.key < $1.key }
                        .map { "\(RtmpFault(rawValue: $0.key)?.title ?? $0.key) \($0.value < 0 ? "一直" : String(format: "剩 %.1fs", $0.value))" }
                        .joined(separator: " · "))
                        .foregroundStyle(.red)
                }
            }

            Section("手动推流(不经蓝牙)") {
                TextField("推流地址", text: $model.rtmpUrl, prompt: Text("rtmp://<手机 IP>:<端口>/live/<流密钥>"))
                    .font(.system(.body, design: .monospaced))
                HStack {
                    Button("开始推流") { rtmp.start(url: model.rtmpUrl) }.disabled(model.rtmpUrl.isEmpty)
                    Button("停止推流") { rtmp.stop() }.disabled(s.state == .idle)
                    Spacer()
                }
                Text("蓝牙流程里 App 下发推流地址后会自动开推、停推, 这里只在不走蓝牙时用。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("故障(持续一段时间后自动恢复)") {
                HStack {
                    Text("持续")
                    Slider(value: $model.rtmpPulseSeconds, in: 1...60, step: 1)
                    Text("\(Int(model.rtmpPulseSeconds)) 秒").monospacedDigit().frame(width: 50)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], alignment: .leading) {
                    ForEach(RtmpFault.allCases, id: \.self) { fault in
                        Button(fault.title) { rtmp.pulse(fault, seconds: model.rtmpPulseSeconds) }
                    }
                    Button("断开 TCP(FIN)") { rtmp.dropConnection(abort: false) }
                        .help("正常关闭 TCP, 之后按约 3 秒的节奏重连")
                    Button("拆掉 TCP(RST)") { rtmp.dropConnection(abort: true) }
                        .help("不等发送缓冲清空直接拆, 之后按约 3 秒的节奏重连")
                }
                Text("卡住时 TCP 不断、音视频停, 超过 15 秒 App 会判接收超时断开; 扣住后突发: 到点一次性放出; 拒绝重连: 期间断线不重连。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("码流") {
                Stepper("码率 \(c.bitrateKbps) kbps",
                        onIncrement: { rtmp.setBitrate(kbps: c.bitrateKbps + 500) },
                        onDecrement: { rtmp.setBitrate(kbps: max(500, c.bitrateKbps - 500)) })
                HStack {
                    ForEach([1000, 2500, 4000, 6000, 10000], id: \.self) { kbps in
                        Button("\(kbps) kbps") { rtmp.setBitrate(kbps: kbps) }
                    }
                }
                Stepper(s.jitterMs > 0 ? "发送抖动 0~\(s.jitterMs) ms" : "发送抖动 关",
                        onIncrement: { rtmp.setJitter(ms: s.jitterMs + 50) },
                        onDecrement: { rtmp.setJitter(ms: max(0, s.jitterMs - 50)) })
                Toggle("画面噪点(1080p 开着时实际码率压不到约 5 Mbps 以下)", isOn: Binding(
                    get: { c.noise },
                    set: { on in model.updateRtmp { $0.noise = on } }))
            }

            Section {
                Button("清掉 RTMP 故障(含抖动)", role: .destructive) { rtmp.resetFaults() }
            }
        }
        .formStyle(.grouped)
    }
}
