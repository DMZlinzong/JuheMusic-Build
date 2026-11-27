# iOS v17 NOTES

## 目标
修用户 2026-11-27 23:25 在 v16 上报的两个问题（iPhone 17 Pro Max，iOS 27.3）。
- ① 搜索没有退出按钮：点开搜索后没有退出搜索的按钮。
- ② v16 还是闪退：用户 23:24:58 又发来一份崩溃日志。
只改代码 + 写笔记；不推 GitHub、不跑 CI（父代理负责推送与构建）。版本号统一改成“iOS 版 v17”。

## Step 0 — 崩溃日志核实（v16 日志，已读）

### 日志
`~/workspace/user/files/JuheMusic-iOS-2026-11-27-232458.ips`（23:24:58）。
- 切片 UUID `a211ec05-cee5-3c9c-bf77-03d38bcbcb20` 与 v16 IPA 二进制完全一致——这就是 v16 在崩。
- 异常 EXC_BREAKPOINT / SIGTRAP（Swift 运行时 trap），崩在协作池后台线程（com.apple.root.user-initiated-qos.cooperative），主线程在 run loop 空闲。
- 启动后约 4 秒崩（procLaunch 23:24:54，崩 23:24:58）。
- 故障帧（imageIndex 0）：0x3c0e8、0x3de90、0x3b1d0、0x3a4a1、0x39c95、0x1a79d，然后 libswift_Concurrency completeTaskWithClosure。
- 与 v15 的崩（0x3bf3c、0x3dce4、0x3b024、0x3a2f5、0x39ae9、0x1a5f1）是同一形状，只是整体平移约 0x1AC（v16 代码变长了）。v16 的 SessionStore NSLock、嵌套 Button 拆除、.searchable 去掉——**三处都没治住**，与父代理的判断一致。

### 反汇编定位（capstone，v16 二进制）
- trap 点 0x3c0e8 在一串 `brk #1` 指令块里，紧跟一个函数尾（ret 在 0x3c0dc）。这是一个 Swift trap 块。
- 含 trap 的函数从 0x3beb4 开始：逐字节读入、每字节取低 7 位、左移累加（shift 从 -7 起，每轮 +7，`cmp x25, #0x15; b.lo` 即最多 4 字节）、看延续位（bit 7）决定是否继续——这是 **LEB128 / varint 解码器**，对应源码 `while shift < 28`（shift 取 0、7、14、21 四轮）。
- 调用方 0x3dde8：先判数据长度 ≥ 2，再调 varint 解码，取回后做溢出检查与越界检查——是“读变长长度前缀、再读若干字节”的二进制报文解析。
- 全工程 grep：**全 App 唯一的 varint 代码就是 `Services/QQMusicQRSubscription.swift` 里的 `ByteReader.varInt()`**（MQTT 报文解析用）。二进制里的 varint 解码器只能是它。
- 结论：崩溃点就是 MQTT 的 `ByteReader.varInt()` → `byte()` → `data[offset]`。父代理任务里“MQTT 已排除”的判断不成立——反汇编证据直接指向 MQTT；启动后 4 秒崩与用户打开扫码登录页后 MQTT 开始收包的时间吻合（CONNACK 收到后解析第二条报文时崩）。

### 根因：ByteReader 假设 Data 的下标从 0 开始，但 rxBuffer 的 startIndex 会变
- `ByteReader.byte()`：
  ```swift
  guard offset < data.count else { return nil }
  defer { offset += 1 }
  return data[offset]
  ```
  `guard` 用 `data.count` 判断，但 `data[offset]` 要求 offset 落在 `data.startIndex..<data.endIndex` 里。
- `Data` 的子序列（slice）会保留原下标空间：`buffer[range]` 得到的 Data 的 `startIndex` 不是 0。
- `extractPacket` 里 `buffer.removeFirst(total)` 之后，`rxBuffer` 的 `startIndex` 前进（Data 的 removeFirst 是调内部偏移，不是搬数据）。下一条报文再进 `extractPacket` 时，`ByteReader(data: buffer, offset: 1)` 的 `guard 1 < count` 能过，但 `data[1]` 落在 `startIndex`（已 > 1）之下 → 下标越界 precondition → `brk #1` trap。
- 时序吻合：第一条报文（CONNACK，buffer.startIndex == 0）解析正常；`removeFirst` 后 startIndex 前进；第二条报文（SUBACK）一解析就崩。v15 两次崩（启动后 4 秒与 63 秒）也是同一位置——都是扫码页上 MQTT 收到第二条报文时。
- 同理，`packet = Data(buffer[...])` 若保留 slice 的 startIndex，`connackReason` / `isSubackSuccess` / `parsePUBLISH` 里的 ByteReader 也会中招。`parsePUBLISH` 的 payload 切片与 `connackReason` 的 `packet[packet.startIndex]` 本身已用 startIndex，唯独 ByteReader 用裸 Int 下标——它是唯一假设 0 起始的地方。

### 修法（Step 2）
- ByteReader 全部下标改成 `data.startIndex + offset`（byte / utf8 / bytes 三处），不再假设 0 起始。`guard offset < data.count` 不变（count 与 startIndex 无关，仍有效）。
- 不动 MQTT 握手/重试/登录流程，不动网易登录。
- 未验证：本机无 Xcode/真机，靠反汇编 + 源码语义核对；等用户装 v17 打开 QQ 扫码、等授权确认还闪不闪；若仍闪，拿新日志对比帧偏移是否还在 varint 解码器里。

## Step 1 — Bug 1 搜索加“取消”按钮（已做）
- `JuheMusic-iOS/Views/HomeView.swift`：
  - 新增 `@FocusState private var searchFocused: Bool`，TextField 绑 `.focused($searchFocused)`。
  - 搜索框右侧：聚焦中（或关键词非空）时显示“取消”文字按钮；点按 → 清空 `viewModel.keyword` + `searchFocused = false`（收键盘），回到推荐列表。原 × 清除按钮保留（只清文字，不收键盘）。
  - 位置不变：搜索框仍在内容区顶部（标题 → 搜索框 → 音源切换 → 推荐/搜索结果）；底部仍只有播放卡片 + 一个导航栏。400ms 防抖搜索不动。
- 未验证：本机无 Xcode/真机，靠布局语义核对；等用户装 v17 确认点搜索框出现“取消”、点“取消”收键盘回推荐。

## Step 2 — Bug 2 ByteReader 下标改 startIndex 相对（已做）
- `JuheMusic-iOS/Services/QQMusicQRSubscription.swift`（`ByteReader`）：
  - `byte()`：`data[offset]` → `data[data.startIndex + offset]`。
  - `utf8()`：切片起止改成 `data.startIndex + offset ..< data.startIndex + offset + Int(len)`。
  - `bytes(_:)`：切片起止改成 `data.startIndex + offset ..< data.startIndex + offset + count`。
  - `guard offset < data.count` / `offset + count <= data.count` 等边界判断不动（count 与 startIndex 无关）。
  - 其余不动：extractPacket / connackReason / isSubackSuccess / parsePUBLISH / parseAuthorizationPayload / waitForAuthorization / run / nextPacket 全不动；MQTT 重试（v14/v15）不动；网易登录不动。
- 未验证：本机无 Xcode/真机；等用户装 v17 打开 QQ 扫码、等授权确认还闪不闪（见 Step 0 末）。

## Step 3 — 版本号（已做）
- `JuheMusic-iOS/Views/SettingsView.swift`：两处 “iOS 版 v16” → “iOS 版 v17”（顶部版本号行 + 关于文案，关于文案同步写了 v17 改动）。其余 v16 内容（手动切换导航栏、液态玻璃、MQTT 0x9C/0x9D 重试、QQ ptlogin 兜底、顶部自定义搜索框）未动。网易登录未动。

## 未验证清单（等真机）
1. 搜索：点搜索框应出现“取消”；点“取消”应收键盘、清空关键词、回到推荐列表；× 只清文字。
2. 闪退：打开 QQ 扫码、码出来后等授权，不应再闪退（本次是按反汇编定位的根因修法，不是防御性加固；若仍闪，拿新崩溃日志对比帧偏移是否还在 varint 解码器里）。
3. QQ 音乐码：扫码页应先出 QQ 音乐码（v14/v15 的 MQTT 重试未动），用 QQ 音乐扫应进确认页；若仍兜底 ptlogin，状态文案会明说原因。
4. 网易登录：2026-11-28 12:30 限流解除后按原计划测（与 v17 无关，未动）。
