import AppKit
import OsmoSimCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var model: SimModel

    var body: some View {
        HSplitView {
            StatusPanel()
                .frame(minWidth: 330, idealWidth: 360, maxWidth: 420)
            TabView {
                ManualFaultsView().tabItem { Text("手动故障") }
                ControlCommandsView().tabItem { Text("控制命令") }
                BluetoothView().tabItem { Text("蓝牙") }
                RtmpView().tabItem { Text("RTMP") }
                ScenarioView().tabItem { Text("自动场景") }
                EventsView().tabItem { Text("事件") }
                SetupView().tabItem { Text("联调设置") }
            }
            .padding(8)
            .frame(minWidth: 680)
        }
    }
}

// MARK: - 左栏: 状态

struct StatusPanel: View {
    @EnvironmentObject var model: SimModel

    var body: some View {
        let s = model.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Circle().fill(model.running ? Color.green : Color.gray).frame(width: 10, height: 10)
                    Text(model.config.name).font(.headline)
                    Spacer()
                    Button(model.running ? "停止相机" : "启动相机") {
                        if model.running { model.stop() } else { model.start() }
                    }
                    .help("停止 = 假相机、蓝牙、RTMP 一起停; 启动时之前开着的蓝牙一起起")
                }

                ZStack {
                    Rectangle().fill(Color.black)
                    if let image = model.preview {
                        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    }
                }
                .frame(height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                GroupBox("App 连接") {
                    VStack(alignment: .leading, spacing: 4) {
                        StatusRow("收流中", s.streaming ? "是" : "否", good: s.streaming)
                        StatusRow("有包到达", s.clientAlive ? "是" : "否", good: s.clientAlive)
                        StatusRow("手机", s.client ?? "—")
                        StatusRow("会话 / 基序号", "\(s.sessionId ?? "—") / \(s.baseSeq ?? "—")")
                        StatusRow("已注册 / 已开预览", "\(s.registered ? "是" : "否") / \(s.enabled ? "是" : "否")")
                        StatusRow("在发视频", s.sendingVideo ? "是" : "否", good: s.sendingVideo)
                        StatusRow("最近来包", s.lastPacketAgo.map { String(format: "%.1fs 前", $0) } ?? "—")
                        StatusRow("App 存在声明 00/88", s.lastPresenceAgo.map { String(format: "%.1fs 前", $0) } ?? "—")
                        StatusRow("ACK / 秒", "\(s.acksPerSecond)")
                        StatusRow("未 ACK 视频包", s.ackLagPackets.map(String.init) ?? "—")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("计数") {
                    VStack(alignment: .leading, spacing: 4) {
                        StatusRow("会话(含重建)", "\(s.sessions)")
                        StatusRow("握手包", "\(s.handshakes)")
                        StatusRow("开预览 09/A8", "\(s.enables)")
                        StatusRow("身份校验 07/07", "\(s.identityRequests)")
                        StatusRow("TCP 7001 连接", "\(s.tcpConnections)")
                        StatusRow("发出帧", "\(s.framesSent)")
                        StatusRow("帧率 / 码率", "\(s.fps) fps / \(s.kbps) kbps")
                        StatusRow("分辨率", s.resolution)
                        StatusRow("劣化丢掉的包", "\(s.droppedByLoss)")
                        StatusRow("上行丢掉的 App 包", "\(s.droppedUplink)")
                        StatusRow("ACK 控速停发的帧", "\(s.flowBlockedFrames)")
                        StatusRow("夹带的畸形包", "\(s.garbageSent)")
                        StatusRow("监听地址", s.bindAddress ?? "全部")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("相机控制 · \(s.model.title)") {
                    let c = s.control
                    VStack(alignment: .leading, spacing: 4) {
                        StatusRow("Pro", c.pro ? "开" : "关")
                        StatusRow("曝光", c.exposureText)
                        StatusRow("EV / 白平衡", "\(c.evText) / \(c.whiteBalanceText)")
                        StatusRow("变焦 / 对焦", "\(c.zoomText) / \(c.focusText)")
                        if c.model.hasGimbal {
                            StatusRow("云台", "\(c.gimbalModeText) · 速度\(c.followSpeedText)\(c.gimbalFlipped ? " · 自拍朝向" : "")")
                            StatusRow("朝向(机身后方看)", c.poseText)
                        } else {
                            StatusRow("云台", "无")
                        }
                        StatusRow("控制命令", "\(s.controlCommands)")
                        if let last = s.recentControl.last {
                            Text("最近 \(last.command) \(last.meaning) → \(last.reply)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !s.activePulses.isEmpty {
                    GroupBox("进行中的定时故障") {
                        VStack(alignment: .leading) {
                            ForEach(s.activePulses, id: \.self) { Text($0).foregroundStyle(.red) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                GroupBox("本机地址(手机填这个)") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(s.localAddresses, id: \.self) { Text($0).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                        Text("控制口 http://127.0.0.1:\(model.server.port)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
        }
    }
}

struct StatusRow: View {
    let title: String
    let value: String
    var good: Bool?

    init(_ title: String, _ value: String, good: Bool? = nil) {
        self.title = title
        self.value = value
        self.good = good
    }

    var body: some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(good.map { $0 ? Color.green : Color.red } ?? Color.primary)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 手动故障

struct ManualFaultsView: View {
    @EnvironmentObject var model: SimModel

    var body: some View {
        Form {
            Section("一键故障(持续一段时间后自动恢复)") {
                HStack {
                    Text("持续")
                    Slider(value: $model.pulseSeconds, in: 1...60, step: 1)
                    Text("\(Int(model.pulseSeconds)) 秒").monospacedDigit().frame(width: 50)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], alignment: .leading) {
                    ForEach(PulseFault.allCases, id: \.self) { fault in
                        Button(fault.title) { model.camera.pulse(fault, seconds: model.pulseSeconds) }
                    }
                    Button("相机重启") { model.camera.reboot(seconds: model.pulseSeconds) }
                    Button("相机换 IP") { model.moveIp(seconds: model.pulseSeconds) }
                        .help("离网 N 秒后换到 Mac 同网卡的另一个地址; 需先加别名地址, App 需用 -TVUIRLDUMLSimHost scan")
                    Button("按恢复条件结束故障") { model.camera.endOutage(reason: "手动结束故障") }
                        .help("关 TCP、丢包、畸形包这类故障结束后点一下, 让下面的\"故障结束后\"设置生效")
                }
                HStack {
                    ForEach([2.0, 5, 8, 15, 25, 45], id: \.self) { sec in
                        Button("全静默 \(Int(sec))s") { model.camera.pulse(.blackhole, seconds: sec) }
                    }
                }
                .help("2s 应原地恢复; 5–8s 看补发开预览与重建; 25s 超过会话看门狗, 应整场重来")
            }

            Section("相机行为(持续生效)") {
                Toggle("全静默: 不收不发(相机死机 / 掉网)", isOn: model.fault(\.blackhole))
                Toggle("视频停, 命令照回(预览卡住)", isOn: model.fault(\.videoPaused))
                Toggle("窗口包停发(视频照发)", isOn: model.fault(\.windowPaused))
                Toggle("不回握手", isOn: model.fault(\.ignoreHandshake))
                Picker("故障结束后", selection: model.fault(\.recovery)) {
                    ForEach(RecoveryMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .help("全静默、视频停结束时自动按这里处理; 不再出视频要手动改回或清掉全部故障")
                Stepper(String(format: "故障结束后 UDP 晚 %.0f 秒就绪(TCP 照常)", model.faults.warmupSeconds),
                        value: model.fault(\.warmupSeconds), in: 0...60, step: 5)
                Stepper(model.faults.ackWindowPackets == 0 ? "不看 ACK, 照常发视频"
                        : "按 ACK 控速: 未确认超过 \(model.faults.ackWindowPackets) 包就停发",
                        value: model.fault(\.ackWindowPackets), in: 0...2000, step: 100)
                Picker("身份校验 07/07", selection: model.fault(\.identity)) {
                    Text("正常").tag(IdentityMode.normal)
                    Text("冒充另一台相机").tag(IdentityMode.mismatch)
                    Text("不回").tag(IdentityMode.noReply)
                }
                Stepper("忽略接下来 \(model.faults.ignoreEnables) 次开预览", value: model.fault(\.ignoreEnables), in: 0...20)
                Stepper("接下来 \(model.faults.stallSessions) 个新会话不出视频", value: model.fault(\.stallSessions), in: 0...20)
                Stepper("命令回包延迟 \(model.faults.replyDelayMs) ms", value: model.fault(\.replyDelayMs), in: 0...5000, step: 100)
                Toggle("关闭 TCP 7001", isOn: model.fault(\.tcpClosed))
                Toggle("关闭 UDP 9004(端口不可达)", isOn: model.fault(\.udpClosed))
            }

            Section("控制命令(参数 / 云台, 只控制链路)") {
                Stepper("控制命令回包再晚 \(model.faults.controlReplyDelayMs) ms", value: model.fault(\.controlReplyDelayMs), in: 0...10000, step: 500)
                    .help("叠加在上面的命令回包延迟之上; App 只控制模式的命令超时是 3 秒, 心跳查询 2 秒")
                Stepper("接下来 \(model.faults.controlDropReplies) 个控制回包丢掉(命令照样执行)",
                        value: model.fault(\.controlDropReplies), in: 0...20)
                Picker("控制命令回错误码(不执行)", selection: model.fault(\.controlErrorCode)) {
                    Text("正常").tag(0)
                    Text("E0(不支持)").tag(0xE0)
                    Text("E3(未开 Pro)").tag(0xE3)
                    Text("01").tag(0x01)
                }
                Toggle("相机模块卡住: 发给 0x01 的命令不执行不回, APP 声明照回(App 重建会话后自动解除)", isOn: model.fault(\.controlStuck))
                Button("相机参数 / 云台复位到机型默认值") { model.camera.resetControl() }
            }

            Section("网络劣化") {
                SliderRow(title: "丢包", value: model.fault(\.lossPercent), range: 0...100, unit: "%")
                SliderRow(title: "重复", value: model.fault(\.duplicatePercent), range: 0...50, unit: "%")
                SliderRow(title: "乱序", value: model.fault(\.reorderPercent), range: 0...50, unit: "%")
                SliderRow(title: "固定延迟", value: intBinding(model.fault(\.delayMs)), range: 0...2000, unit: "ms")
                SliderRow(title: "抖动", value: intBinding(model.fault(\.jitterMs)), range: 0...1000, unit: "ms")
                SliderRow(title: "上行丢包", value: model.fault(\.uplinkLossPercent), range: 0...100, unit: "%")
                Text("前五项作用于相机发出的 UDP; 上行丢包作用于 App 发来的握手、命令和 ACK").font(.caption).foregroundStyle(.secondary)
            }

            Section("码流") {
                HStack {
                    Button("转屏(横竖互换)") { model.rotate() }
                    Button("请求关键帧") { model.camera.requestKeyframe() }
                    Spacer()
                    Text("\(model.config.width)x\(model.config.height)").monospacedDigit()
                }
                Picker("帧率", selection: model.configBinding(\.fps)) {
                    ForEach([15.0, 24, 25, 29, 30, 31, 50, 60], id: \.self) { Text("\(Int($0)) fps").tag($0) }
                }
                SliderRow(title: "码率", value: intBinding(model.configBinding(\.bitrateKbps)), range: 500...30000, unit: "kbps")
                SliderRow(title: "坏帧比例", value: model.fault(\.corruptPercent), range: 0...100, unit: "%")
                Toggle("去掉 SPS/PPS", isOn: model.fault(\.dropParameterSets))
                SliderRow(title: "畸形包", value: model.fault(\.garbagePercent), range: 0...100, unit: "%")
                    .help("每发一帧按这个比例夹带一个畸形包: 超大声明长度、残包、未知类型、别的会话号、序号回跳等")
            }

            Section {
                Button("清掉全部故障", role: .destructive) { model.camera.resetFaults() }
            }
        }
        .formStyle(.grouped)
    }

    private func intBinding(_ b: Binding<Int>) -> Binding<Double> {
        Binding(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = Int($0) })
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let unit: String

    var body: some View {
        HStack {
            Text(title).frame(width: 70, alignment: .leading)
            Slider(value: $value, in: range)
            Text("\(Int(value)) \(unit)").monospacedDigit().frame(width: 90, alignment: .trailing)
        }
    }
}

// MARK: - 控制命令

struct ControlCommandsView: View {
    @EnvironmentObject var model: SimModel

    var body: some View {
        let s = model.snapshot
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(s.control.summaryLines, id: \.self) { Text($0).font(.system(.callout, design: .monospaced)) }
                }
                .textSelection(.enabled)
                Spacer()
                Button("复位相机参数 / 云台") { model.camera.resetControl() }
            }
            Text("最近 50 条(连续相同的心跳查询、摇杆连发合并成一条); 全部见 GET /control")
                .font(.caption).foregroundStyle(.secondary)
            Table(s.recentControl.reversed()) {
                TableColumn("时间") { r in
                    Text(EventLog.timeFormatter.string(from: r.time)).foregroundStyle(.secondary)
                }
                .width(min: 80, ideal: 90)
                TableColumn("命令") { r in Text("\(r.command) → \(r.receiver)\(r.count > 1 ? " ×\(r.count)" : "")") }
                    .width(min: 90, ideal: 120)
                TableColumn("载荷") { r in Text(r.payload).textSelection(.enabled) }
                    .width(min: 80, ideal: 150)
                TableColumn("含义") { r in
                    VStack(alignment: .leading) {
                        Text(r.meaning)
                        if let note = r.note { Text(note).font(.caption).foregroundStyle(.orange) }
                    }
                    .textSelection(.enabled)
                }
                .width(min: 160, ideal: 280)
                TableColumn("回包") { r in Text(r.reply).textSelection(.enabled) }
                    .width(min: 80, ideal: 150)
            }
            .font(.system(.callout, design: .monospaced))
        }
    }
}

// MARK: - 自动场景

struct ScenarioView: View {
    @EnvironmentObject var model: SimModel
    @State private var selection: String? = BuiltinScenarios.all.first?.name
    @State private var custom: Scenario?

    var body: some View {
        HSplitView {
            VStack(alignment: .leading) {
                List(selection: $selection) {
                    Section("内置场景") {
                        ForEach(BuiltinScenarios.all, id: \.name) { s in
                            VStack(alignment: .leading) {
                                Text(s.name)
                                if let d = s.description { Text(d).font(.caption).foregroundStyle(.secondary) }
                            }
                            .tag(s.name)
                        }
                    }
                    if let custom {
                        Section("自定义") { Text(custom.name).tag(custom.name) }
                    }
                }
                HStack {
                    Button("打开 JSON…") { openScenario() }
                    Button("导出所选为 JSON…") { exportScenario() }.disabled(selected == nil)
                }
            }
            .frame(minWidth: 260)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button("运行") { if let s = selected { model.runner.run(s) } }
                        .keyboardShortcut(.return).disabled(selected == nil || model.scenario.running)
                    Button("停止") { model.runner.stop() }.disabled(!model.scenario.running)
                    Spacer()
                    statusBadge
                }
                if let current = model.scenario.current, model.scenario.running {
                    Text("进行中: \(current)").foregroundStyle(.secondary)
                }
                List(model.scenario.results) { r in
                    HStack(alignment: .top) {
                        Text(r.passed ? "✓" : "✗").foregroundStyle(r.passed ? .green : .red)
                        VStack(alignment: .leading) {
                            Text(r.title)
                            if !r.detail.isEmpty { Text(r.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        }
                        Spacer()
                        Text(String(format: "%.1fs", r.elapsed)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.leading, 8)
            .frame(minWidth: 360)
        }
    }

    private var selected: Scenario? {
        if let custom, custom.name == selection { return custom }
        return BuiltinScenarios.all.first { $0.name == selection }
    }

    @ViewBuilder private var statusBadge: some View {
        let s = model.scenario
        if s.running {
            Label(s.name ?? "", systemImage: "play.circle").foregroundStyle(.blue)
        } else if let passed = s.passed {
            Label(passed ? "通过" : "失败", systemImage: passed ? "checkmark.circle" : "xmark.circle")
                .foregroundStyle(passed ? .green : .red)
        }
    }

    private func openScenario() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        do {
            let s = try JSONDecoder().decode(Scenario.self, from: data)
            custom = s
            selection = s.name
        } catch {
            model.camera.events.add(.error, "场景 JSON 解析失败: \(error)")
        }
    }

    private func exportScenario() {
        guard let s = selected else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(s.name).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? encoder.encode(s).write(to: url)
    }
}

// MARK: - 事件

struct EventsView: View {
    @EnvironmentObject var model: SimModel
    @State private var hidden: Set<EventKind> = []
    @State private var follow = true

    private let kinds: [(EventKind, String)] = [(.session, "会话"), (.command, "命令"), (.video, "视频"),
                                                 (.fault, "故障"), (.scenario, "场景"), (.net, "网络"), (.error, "错误")]

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                ForEach(kinds, id: \.0) { kind, title in
                    Toggle(title, isOn: Binding(get: { !hidden.contains(kind) },
                                                set: { on in
                                                    if on { hidden.remove(kind) } else { hidden.insert(kind) }
                                                }))
                        .toggleStyle(.checkbox)
                }
                Spacer()
                Toggle("跟随最新", isOn: $follow).toggleStyle(.checkbox)
                Button("复制全部") { copyAll() }
                Button("清空") { model.clearEvents() }
            }
            ScrollViewReader { proxy in
                List(filtered) { e in
                    HStack(alignment: .top) {
                        Text(EventLog.timeFormatter.string(from: e.time)).foregroundStyle(.secondary)
                        Text(e.kind.rawValue).foregroundStyle(color(e.kind)).frame(width: 64, alignment: .leading)
                        Text(e.text).textSelection(.enabled)
                    }
                    .font(.system(.callout, design: .monospaced))
                    .id(e.id)
                }
                .onChange(of: model.events.last?.id) { _, id in
                    if follow, let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
    }

    private var filtered: [SimEvent] { model.events.filter { !hidden.contains($0.kind) } }

    private func color(_ kind: EventKind) -> Color {
        switch kind {
        case .error: return .red
        case .fault: return .orange
        case .scenario: return .purple
        case .session: return .blue
        case .video: return .teal
        default: return .secondary
        }
    }

    private func copyAll() {
        let text = filtered.map { "\(EventLog.timeFormatter.string(from: $0.time)) [\($0.kind.rawValue)] \($0.text)" }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - 联调设置

struct SetupView: View {
    @EnvironmentObject var model: SimModel

    var body: some View {
        Form {
            Section("相机") {
                Picker("机型", selection: model.configBinding(\.model)) {
                    ForEach(CameraModel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Pocket 3 不发开预览 09/A8 就没有视频; Pocket 4 / Action 5 Pro 注册后就自己推预览(只控制链路上也停不掉)。变焦 1× 原始值与有无云台也按机型。")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("相机名(热点 SSID, 即身份)", text: model.configBinding(\.name))
                Text("蓝牙身份 07/07 自动跟着改; 走启动参数时 App 侧的 -TVUIRLDUMLSimIdentity 也要同步改。").font(.caption).foregroundStyle(.secondary)
                Stepper("分片载荷 \(model.config.fragmentPayload) 字节", value: model.configBinding(\.fragmentPayload), in: 200...1400, step: 100)
                Stepper(String(format: "IDR 间隔 %.1f 秒", model.config.keyframeIntervalSeconds),
                        value: model.configBinding(\.keyframeIntervalSeconds), in: 0.5...10, step: 0.5)
            }

            Section("App 怎么连到这台假相机(Debug 包, 走蓝牙)") {
                Text("1. 手机和这台 Mac 在同一个局域网。")
                Text("2. 在「蓝牙」页启动蓝牙; App 扫到 \(model.bleSnapshot.advertisedName) 后添加设备(按名字认成 \(model.config.model.title))。")
                Text("3. 接入方式选默认(相机推 RTMP + DUML 只控制)或低延迟(DUML 720p 预览)。App 发来哪个 Wi-Fi 相机就\"加入\"哪个, 不真的入网。")
            }

            Section("备用: 不走蓝牙, 用启动参数直连(只 iOS Debug 包)") {
                Text("设备列表里会出现一台虚拟 Pocket 3, 接入方式为 Direct, 蓝牙阶段被跳过。用下面的启动参数启动 TVU Go:")
                ForEach(model.snapshot.localAddresses, id: \.self) { addr in
                    let ip = addr.components(separatedBy: " ").first ?? addr
                    let args = "-TVUIRLDUMLSimHost \(ip) -TVUIRLDUMLSimIdentity \(model.config.name)"
                    HStack {
                        Text(args).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button("复制") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(args, forType: .string)
                        }
                    }
                }
                Text("devicectl 启动示例: xcrun devicectl device process launch --device <UDID> --console --terminate-existing com.tvunetworks.tvuirl -- -TVUIRLDUMLSimHost <IP> -TVUIRLDUMLSimIdentity \(model.config.name)")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }

            Section("自动化") {
                Text("控制口只监听本机: http://127.0.0.1:\(model.server.port)").textSelection(.enabled)
                Text("curl -s localhost:\(model.server.port)/status").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("curl -s -XPOST localhost:\(model.server.port)/pulse -d '{\"fault\":\"blackhole\",\"seconds\":8}'")
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("curl -s localhost:\(model.server.port)/rtmp/status")
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("无界面: OsmoSim --headless --scenario \"混沌 20 轮\"(退出码 0 = 通过); 加 --ble 同时起蓝牙")
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }
}
