# OsmoSim — 在 Mac 上伪装 DJI 相机（蓝牙 + RTMP + DUML）

给手机上的**真 App** 做断连、卡顿、重建、整场重来、劣化网络、码流异常等测试。真相机很难按需复现这些情况，OsmoSim 可以随时制造，而且每次都一样。

原则：被测的永远是装进手机的那份代码，OsmoSim 只扮演相机和网络。

## 它扮演什么

| 链路 | 行为 |
|---|---|
| TCP 7001 | 接受连接，读配对帧 `07/45`，每秒发 1 字节保活 |
| UDP 9004 | 回握手；发 34 字节窗口包（约 60 次/秒）；回 `07/07` 身份（`00 + 长度 + SSID`）、`00/88`、`02/68`、`09/A8`；收到开预览后出视频 |
| 视频 | VideoToolbox 实时编 H.264。画面带毫秒时钟、帧号和移动竖条：竖条停住就是定格，手机上的时钟与 Mac 屏幕对比就是端到端延迟。分片格式与真机一致：16 字节帧头 `00 00 01 FF` + 声明长度，12 字节分片头，序号每包 +8 |
| 蓝牙 | Mac 当 BLE 外设，广播 `OsmoSim-<P3\|P4\|A5P>-<编号>` + 服务 FFF0（FFF4 通知、FFF5 写）。按真机回包走配对、RTMP 推流链（停流清残留 → 准备直播 → 配网 → 启动推流 → confirm）、低延迟入网、Wi-Fi 扫描 |
| RTMP | App 经蓝牙下发 `rtmp://<手机IP>:<端口>/live/<key>` 后往这个地址推：H.264 测试画面（同样带毫秒时钟）+ AAC 每秒一响，分辨率 / 帧率 / 码率按 App 下发的参数。断线约 3 秒重连 |

三样共用一份事件日志，联动由 `SimRig` 统一做：机型只有一个（「联调设置」或「蓝牙」页改哪边都两边一起变），蓝牙身份 `07/07` 永远等于 DUML 的相机名；蓝牙收到开始推流就开推 RTMP，收到停止就停。不开蓝牙时与以前完全一样，只有 DUML 假相机。

协议细节按 2026-12-02 Pocket 3 真机日志与 OpenCine 对齐。`Tests/` 里用真机报文校验了 CRC、帧头和身份格式。

## 运行

```bash
cd /Users/tvum4pro/Documents/github/OsmoSim
scripts/make-app.sh          # 生成 dist/OsmoSim.app，双击打开
# 或者直接
swift run OsmoSim            # 带界面
swift run OsmoSim --headless --scenario "混沌 20 轮"   # 无界面跑场景，退出码 0 = 通过
swift run OsmoSim --headless --ble                     # 无界面 + 蓝牙外设（RTMP 跟着蓝牙走）
```

第一次运行时 macOS 防火墙会问是否允许 OsmoSim 接受入站连接，**必须点允许**。弹窗没点之前，手机发来的 UDP 会被扣住，表现为 App 日志里 `handshake never acked`。每次重新签名（重新打包）都可能再问一次。

第一次启动蓝牙时系统会问蓝牙权限，也要允许（`.app` 记在 OsmoSim 名下，`swift run` 记在终端名下）。`make-app.sh` 生成的 Info.plist 带蓝牙与本地网络用途说明；缺了蓝牙用途说明，`.app` 一碰 CoreBluetooth 就会被系统杀掉，所以 OsmoSim 这时拒绝启动蓝牙并在事件里报错。

## App 怎么连过来（走蓝牙，Android / iOS Debug 包）

1. 手机与 Mac 在同一个局域网（界面左下角列出了本机地址）。
2. OsmoSim「蓝牙」页点"启动蓝牙"（无界面用 `--ble`），机型在「蓝牙」或「联调设置」页选。
3. App 的 Debug 包把广播名 `OsmoSim-<P3|P4|A5P>-<编号>` 认成对应机型（Pocket 3 / Pocket 4 / Action 5 Pro）。在 App 里像真相机一样扫到并添加这台设备。
4. 接入方式二选一：
   - **默认**：相机推 RTMP + App 另开一条只控制的 DUML 链路。App 经蓝牙配网、下发推流地址，OsmoSim 收到后往手机推 RTMP；App 再在局域网上找到 DUML 假相机（身份 `07/07` = 相机名）调参数、动云台。
   - **低延迟**：App 经蓝牙让相机入网，然后走 DUML 720p 预览（就是下面"手动测试"里那条链路）。
5. App 发来哪个 Wi-Fi，相机就"加入"哪个：OsmoSim 按设置回入网结果，不真的入网，因为 Mac 本来就在局域网上。

**备用（只 iOS Debug 包）：不走蓝牙，用启动参数直连 DUML。** App 会在设备列表里放一台虚拟 Pocket 3（名字与 `-TVUIRLDUMLSimIdentity` 相同，接入方式 Direct，视为"已被蓝牙扫到"，没有别的设备开着时启动即连）：

```bash
xcrun devicectl device process launch --device <UDID> --console --terminate-existing com.tvunetworks.tvuirl -- -TVUIRLDUMLSimHost <Mac IP> -TVUIRLDUMLSimIdentity OsmoSim-0001
```

- `-TVUIRLDUMLSimIdentity` 必须与「联调设置」里的相机名一致，否则身份校验不过。
- `-TVUIRLDUMLSimHost` 可以填 `scan`：App 不连固定地址，走真机的找相机流程（解析相机名 → 扫子网 7001 → 身份校验）。测"相机换 IP"必须用这种方式。
- 入口代码只在 DEBUG 编译：`TVUIRLDJIStreamModule.m` 的 `installSimulatedDeviceIfRequested`（注入虚拟设备）、`TVUIRLDUMLSession.m` 的 `startSimulatedJoinToHost:`（跳过蓝牙入网，直连假相机）。

## 手动测试

界面「手动故障」页：

- **一键故障**：全静默、视频停、窗口包停、关 TCP、关 UDP、不回握手、相机重启，持续 N 秒后自动恢复。
- **相机换 IP**：离网 N 秒后只在 Mac 同一块网卡的另一个地址上监听。需要先给 Mac 加一个同网段的空闲地址（`sudo ifconfig en0 alias <IP> 255.255.255.255`，用完 `sudo ifconfig en0 -alias <IP>`），App 要用 `-TVUIRLDUMLSimHost scan` 启动。
- **相机行为**：
  - 身份冒充 / 不回。
  - 忽略接下来 K 次开预览。
  - 接下来 K 个新会话不出视频。
  - 回包延迟。
  - **故障结束后怎样才恢复**：自动恢复 / 须补发开预览 / 须新握手 / 须重连 TCP / 不再出视频（手动复位前一直不出）。全静默、视频停结束时自动生效；关 TCP、丢包这类故障结束后点"按恢复条件结束故障"。
  - **UDP 晚 N 秒就绪**：故障结束后 TCP 照常，UDP 这 N 秒不收不发。
  - **按 ACK 控速**：已发未确认的视频包超过 N 个就停发，等 App 的 ACK 追上。真相机是否控速未知，所以两种都要测。
- **网络劣化**：丢包、重复、乱序、固定延迟、抖动（作用于相机发出的 UDP）；上行丢包（作用于 App 发来的握手、命令和 ACK）。
- **码流**：转屏（横竖分辨率互换，App 会收到新 SPS）、帧率、码率、坏帧比例、去掉 SPS/PPS、畸形包。
  - 畸形包每帧按比例夹带一个，种类随机：超大声明长度、声明长度卡在 4MB 上限、残包、未知包类型、长度字段不符、分片位置越界、别的会话号、序号回跳、回包 CRC 错、长度不对的窗口包、整包随机字节。

左栏实时显示 App 这一侧的表现：

- 会话号（变了就是 App 重建了会话）。
- 开预览次数（多了就是 App 补发了开预览）。
- TCP 连接数（多了就是 App 整场重来）。
- ACK 速率、未 ACK 的视频包数。
- "App 收流中"的判定。

## 自动测试

**场景**：界面「自动场景」页，或控制口 `POST /scenario`。内置场景：

- 冒烟
- 短断 2 秒
- 视频停 8 秒
- 只认新握手
- 长断 25 秒
- 相机重启
- 关 UDP
- 连续转屏
- 劣化网络
- 序号回绕
- 混沌 20 轮
- 表现矩阵：两两组合（见下）
- 相机换 IP
- 不再出视频：放弃后复位接回

**表现矩阵**：真相机遇到某个事件（重启、进回放、被别的手机占用、过热……）在网络上表现成什么，不上真机测不知道。但 App 扛不扛得住只取决于网络上的表现，所以不按事件逐个模拟，而是把表现拆成 6 个维度，按两两组合生成用例：

| 维度 | 取值 |
|---|---|
| 故障形态 | 全静默、视频停、视频+窗口包停、只断 TCP、关 UDP、相机重启、被占用、上行全丢、下行丢 60%、畸形包 40%、码流突变 |
| 时长 | 2 / 8 / 25 秒 |
| 怎样才能恢复 | 自动、须补发开预览、须新握手、须重连 TCP、UDP 晚 15 秒就绪 |
| 节奏 | 单次 / 时断时通（6 轮） |
| 相机对 ACK | 不看 / 按 ACK 控速 |
| 背景网络 | 干净 / 下行轻度劣化 / 上行丢 15% |

任意两个维度的任意取值组合都至少出现一次，seed=1 共 55 例，约 1 小时。每例：先等收流 → 施加故障 → 故障结束后 120 秒内须恢复收流。失败不停，跑完汇总。`OsmoSim --list-matrix` 列出用例；场景 JSON 里 `{"do":"matrix","seed":1,"only":[12,37]}` 可以只重跑指定编号。

没放进矩阵的两项：
- 帧头里的毫秒时间戳：App 的 PTS 用的是包到达时间，不读这个字段。
- 旧会话残留：App 每次重建会话都换新的 UDP 套接字（随机本地端口），旧会话的包到不了新套接字。"别的会话号的包"放进了畸形包。

场景是 JSON，格式见 `Sources/OsmoSimCore/Scenario.swift` 顶部注释。示例：

```json
{
  "name": "短断 5 秒应自愈",
  "steps": [
    { "do": "waitFor", "condition": "streaming", "timeout": 90 },
    { "do": "mark" },
    { "do": "pulse", "fault": "blackhole", "seconds": 5 },
    { "do": "wait", "seconds": 5 },
    { "do": "waitFor", "condition": "streaming", "timeout": 20 }
  ]
}
```

可用条件：

- `streaming` / `notStreaming`
- `clientAlive` / `clientGone`
- `newSession` / `noNewSession`
- `enableAgain`
- `tcpReconnect`
- `rtmpStreaming` / `rtmpRepublished`（见"RTMP"一节）

除上面例子里的步骤外，还有 `matrix`（表现矩阵）、`endOutage`（按恢复条件结束一次故障）、`moveIp`（相机换 IP），以及 `rtmpPulse`、`rtmpDrop`、`rtmpBitrate`（见"RTMP"一节）。

`newSession`、`enableAgain`、`tcpReconnect`、`rtmpRepublished` 都是相对最近一个 `mark` 判断的。

**控制口**：只监听 `127.0.0.1:8730`，JSON 进、JSON 出。

```bash
curl -s localhost:8730/status
curl -s "localhost:8730/events?since=0"
curl -s -XPOST localhost:8730/pulse  -d '{"fault":"blackhole","seconds":8}'
curl -s -XPOST localhost:8730/faults -d '{"lossPercent":5,"jitterMs":40}'
curl -s -XPOST localhost:8730/faults/reset
curl -s -XPOST localhost:8730/action -d '{"name":"rotate"}'
curl -s -XPOST localhost:8730/action -d '{"name":"endOutage"}'
curl -s -XPOST localhost:8730/action -d '{"name":"moveIp","seconds":5}'   # 不带 address = 同网卡另一个地址; "*" = 所有地址
curl -s "localhost:8730/matrix?seed=1"
curl -s -XPOST localhost:8730/scenario/builtin -d '{"name":"混沌 20 轮"}'
curl -s localhost:8730/scenario
```

## 蓝牙

界面「蓝牙」页：

- **启停 / 相机复位**：停止蓝牙不停 RTMP（真相机断了蓝牙也照推）；相机复位 = 忘掉配对、回到 AP 角色、停止推流（RTMP 跟着停），蓝牙连接保持。
- **实时状态**：系统蓝牙开关与权限、广播名、连着的手机数、协商出的可用通知长度（MTU − 3，小于 256 标红）、是否配对、是否在推流及推流地址、Wi-Fi 角色与最近的 SSID、收发帧计数。
- **相机设置**（即时生效）：机型、编号（回车生效，改了会重新广播）、配对方式（已配对 / 首次需在相机上确认 / 每次都要确认 / 一直不确认）、配网与入网结果（成功 `00 00` / 已在网上 `00 00 00` / 密码错 / 找不到网络 / 不回）、推流中状态包电量、AP 列表强制拆 2 片、启动推流载荷格式须与机型相符（Pocket 4 JSON，其它二进制）、各条回包延迟（默认取自真机日志，可一键置 0）。

```bash
curl -s localhost:8730/ble                                              # 外设 + 状态机 + 当前设置
curl -s -XPOST localhost:8730/ble/config -d '{"model":"P4","wifiJoinResult":"wrongPassword","delays":{"pairMs":0}}'
curl -s -XPOST localhost:8730/ble/start                                 # /ble/stop、/ble/reset(相机复位)
```

`/ble/config` 只改带了的字段（`delays` 逐字段合并），机型两边一起变；`cameraName` 不能单独改，一律取相机名（改相机名走 `POST /config {"name":...}`）。

## RTMP

蓝牙流程里 App 下发推流地址后自动开推、停推。界面「RTMP」页：

- **状态**：推流状态、地址、连接 / 重连 / publish 次数、实际帧率与码率、丢掉的音视频帧、最近错误、推流画面预览。
- **手动推流**：填地址点开始，不走蓝牙也能测 App 的 RTMP 接收端。
- **故障**（持续 N 秒后自动恢复）：卡住（TCP 不断、音视频停，超过 15 秒 App 会判接收超时）、扣住后突发、只丢音频、只丢视频、拒绝重连；断开 TCP（FIN）/ 拆掉 TCP（RST），之后按约 3 秒的节奏重连。
- **码流**：码率（编码器即时生效、不重建会话）、发送抖动（每条消息随机晚 0~N 毫秒但不乱序，表现为一阵一阵的突发）、画面噪点开关。

```bash
curl -s localhost:8730/rtmp/status
curl -s -XPOST localhost:8730/rtmp/start  -d '{"url":"rtmp://192.168.1.20:1935/live/test"}'
curl -s -XPOST localhost:8730/rtmp/stop
curl -s -XPOST localhost:8730/rtmp/pulse  -d '{"fault":"stall","seconds":8}'    # stall / hold / dropAudio / dropVideo / refuseReconnect
curl -s -XPOST localhost:8730/rtmp/action -d '{"name":"drop"}'                  # drop = FIN, abort = RST
curl -s -XPOST localhost:8730/rtmp/action -d '{"name":"bitrate","kbps":3000}'
curl -s -XPOST localhost:8730/rtmp/action -d '{"name":"jitter","ms":200}'       # 0 = 关
curl -s -XPOST localhost:8730/rtmp/faults/reset
curl -s -XPOST localhost:8730/rtmp/config -d '{"noise":false}'                  # RtmpStreamConfig 的字段, 只改带了的
```

场景里的 RTMP 步骤与条件：

```json
{
  "name": "RTMP 断开后应重新 publish",
  "steps": [
    { "do": "waitFor", "condition": "rtmpStreaming", "timeout": 120 },
    { "do": "mark" },
    { "do": "rtmpDrop", "abort": true },
    { "do": "waitFor", "condition": "rtmpRepublished", "timeout": 30 },
    { "do": "rtmpPulse", "fault": "stall", "seconds": 5 },
    { "do": "rtmpBitrate", "kbps": 2000 }
  ]
}
```

`rtmpRepublished` 相对最近一个 `mark` 判断（RTMP 又成功 publish 过；App 停了再开推也算）。`GET /status` 里多了 `ble`、`rtmp` 两段摘要。

## 相机控制命令(只控制链路)

产品默认方式是"相机推 RTMP + App 对同一台相机另开一条只控制的 DUML 链路"调参数、动云台。OsmoSim 的 DUML 一侧按 2026-12-03 / 12-04 真机命令表回这些命令，并记下收到了什么：

- **参数**（发给 `0x01`）：白平衡 `02/2C`、EV `02/2E`、Pro 开关与查询 `02/8E`（参数 `0x0000`）、曝光模式 `02/1E`、ISO `02/2A`、快门 `02/28`、变焦 `02/B8`、对焦模式 `02/24`、点按对焦四连发 `02/22 → 02/30 → 02/68 → 02/32`。
- **Pro 门控**：曝光模式、ISO、快门、对焦模式在 Pro 关时回 `E3`、状态不变；白平衡、EV、变焦、点按对焦不需要 Pro。`02/8E` 查询回真实的 Pro 状态（App 的相机模块心跳就是它）。Pocket 3 开关 Pro 的回包按真机晚约 0.4 秒。
- **云台**（发给 `0x04`）：模式 `04/4C`（含 `FE 08` 回中、`FE 09` 翻转）、参数 `04/50`（俯仰锁定、跟随速度，可设可读）、转角 `04/14` 与摇杆 `04/01` 是通知帧不回。相对转角偏航正值 Pocket 3 右转、Pocket 4 左转，OsmoSim 已按机型换算成"从机身后方看"的朝向。Action 5 Pro 没有云台，云台命令不回。
- **机型**（「联调设置」或 `POST /config {"model":"pocket4"}`）：`pocket3`（默认，不发 `09/A8` 就没有视频）、`pocket4` / `action5Pro`（注册后不等 `09/A8` 自己推预览）。变焦 1× 原始值 Pocket 217、Action 126。
- **看得见**：画面色条下方三行叠字是相机当前状态（Pro、曝光、EV、白平衡、变焦、对焦、云台朝向），第四行是最近一条控制命令和回包，手机上看画面就知道命令生效没有。界面左栏「相机控制」、「控制命令」页列出最近 50 条（心跳查询、摇杆连发合并成一条）。
- **控制故障**（「手动故障」页或 `POST /faults`）：`controlReplyDelayMs` 回包再晚 N 毫秒；`controlDropReplies` 接下来 K 个回包丢掉（命令照样执行）；`controlErrorCode` 一律回这个错误码、不执行；`controlStuck` 相机模块卡住（发给 `0x01` 的命令不执行不回、APP 声明照回，App 重建会话后自动解除，对应真机 Pocket 3 / 4 各出现过一次的卡住）。

```bash
curl -s "localhost:8730/control?since=0"            # 相机状态 + 收到的控制命令
curl -s -XPOST localhost:8730/control/reset          # 参数 / 云台回到机型默认值
curl -s -XPOST localhost:8730/control/adjust -d '{"evThirds":3,"whiteBalanceKelvin":5600,"zoom":2}'   # 在相机上直接调(不经 App)
curl -s -XPOST localhost:8730/config -d '{"model":"pocket4"}'
curl -s -XPOST localhost:8730/faults -d '{"controlStuck":true}'
```

- **状态推送**（00/99，2026-12-10 起）：App 订阅了哪个键就记下，模拟了的三个键立刻推当前值，之后控制命令改了参数、或在相机上直接调了（`POST /control/adjust`）再推变了的那个，同一个值不重推（同真机）。新会话重新订阅时全部重推。
  - `cam_lens_state`（66 字节）：偏移 14 是变焦原始值。
  - `cam_expo_param`（46 字节）：偏移 6 是 EV（与 `02/2E` 同编码），7 是曝光模式。
  - `cam_image_effect`（16 字节）：偏移 4 是白平衡模式（0 自动 / 6 自定义），自定义时 5~6 是 K/100，自动时 5 是"实测色温"55。
  - 布局取自 OpenCine / Osmosis，没有我们自己的抓包；推送走 `0x01` 数据包（26 字节前缀 + 帧长 + 相机 `0x28` 发出的 `00/99` 请求帧）。其余订阅键不推。

没模拟的：Pocket 4 的预览实为 H.265，这里仍出 H.264。

## 判定从哪一侧看

场景判定只看假相机这一侧能观察到的事。其中"App 收流中"要同时满足三条：视频在发、App 的 ACK 在跟、App 6 秒内没有恢复动作（补发开预览、重建会话、重连 TCP）。第三条是必需的：帧拼不出来时 App 照样回 ACK，但 App 只在收不到帧时才做这些恢复动作；收不到帧时两次恢复动作最多隔约 4 秒，所以门槛取 6 秒。表现矩阵另外要求判到收流后再连续保持 5 秒。

判定看的是：

- App 有没有握手、开预览、重建会话、重连 TCP。
- App 的 ACK 是否跟进。

它看不到 App 内部的事，比如接收端有没有接管画面、capture-guard 有没有切回本机相机。这些要看手机日志（`[TVU-DJI]` 前缀）。

## 局限

- 测不了相机固件自己的行为，例如断网后会不会回到同一个 SSID、IP 是否保持。这类问题仍要靠真机。假相机的行为要拿真机日志校准，不能凭想象写。
- Mac 当 BLE 外设时广播里放不了厂商数据，只有本地名和服务 UUID，所以只有认 `OsmoSim-<机型>-<编号>` 的 Debug 包能用。
- macOS 外设协商出的 MTU 必须 ≥ 256（可用通知长度 ≥ 256）App 才能用，偏小时 Android 端会以 MTU 不足放弃连接；「蓝牙」页会标红。
- RTMP 流程里 Android App 不应答相机首次配对时发的 `07/46`，真相机约 6 秒后会断开蓝牙；外设断不了中心，OsmoSim 只在事件里记一条。
- RTMP 在 1080p 开着画面噪点时码率压不到约 5 Mbps 以下（噪点块不可压缩），要测更低码率先关噪点。
- 真 Pocket 4 的预览是 H.265，OsmoSim 的 DUML 预览和 RTMP 都只出 H.264（App 经蓝牙要 HEVC 时事件里会提示）。
- 真 Pocket 3 不出 IDR、靠帧内刷新；VideoToolbox 做不到，这里用 2 秒 GOP 近似。
- 换 IP 需要先给 Mac 加别名地址（要 sudo），OsmoSim 只负责在两个地址之间切换监听。
