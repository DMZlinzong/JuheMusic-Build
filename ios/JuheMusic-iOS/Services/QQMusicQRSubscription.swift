import Foundation

/// 最小 MQTT v5 客户端（QQ 音乐扫码状态推送专用），走 URLSessionWebSocketTask。
/// v11：安卓用 Eclipse Paho MQTTv5 订阅 `wss://mu.y.qq.com:443/ws/handshake` 收扫码状态；
/// iOS 工程无第三方库，为保持改动最小，这里只实现登录扫码需要的最小子集：
/// CONNECT（带用户属性）→ SUBSCRIBE → 收 PUBLISH（cookies → 授权）→ PING 保活。
/// v18：事件类型在 MQTT v5 用户属性 "type" 里（安卓 smali 核实），之前
/// 一律当“已扫码”处理，导致 loginFailed/canceled/timeout 推送也被误读成
/// 已扫码、卡到 5 分钟超时。见 V18-NOTES.md Step 0。
/// v19：v18 真机确认后仍卡“已扫码”——修正 parseUserProperties 跳表
/// （v18 多处错分类/漏项会把 type 静默丢掉）+ onDebug 把每条推送打到
/// 扫码页 + payload 完整 cookies 先于 type 分流认账。见 V19-NOTES.md。
/// v20：v19 真机证实 type=cookies 推送确实到达，但 payload 以
/// {"commConf":…} 开头、不是经典 {"cookies":…} 形状，旧解析器不认、
/// 仍不登录——parseAuthorizationPayload 改容错递归提取（凭证藏在任意
/// 嵌套里都找）+ cookies 提取诊断上屏。见 V20-NOTES.md。
/// v14（本机实测 + smali 核实）：CONNACK 原因码 0x9C（Server unavailable）/0x9D
/// （Server moved）是该端点的固定行为——首次连接必被重定向。安卓 `connect()`
/// 对这两码**重试连接最多 3 次**才成功；iOS 之前把任意非零 CONNACK 都当
/// connectFailed 立刻兜底 ptlogin，所以 QQ 音乐码永远走不到订阅那一步。
/// v14 按安卓原样：0x9C/0x9D 各重试一次 CONNECT（每次换一条新 WebSocket，
/// 因非零 CONNACK 后服务端会断开连接），3 次都失败才算 connectFailed。
/// 另按安卓改齐三处：clientId 用随机 UUID（不是 topic）、keepAlive 45 秒、
/// SUBSCRIBE 带用户属性 authorization=tmelogin + pubsub=unicast。
final class QQMusicQRSubscription {
    enum SubscriptionError: Error {
        case connectFailed
        /// CONNACK 0x9C：服务端不可用（安卓 connect() 会重试，最多 3 次）。
        case useAnotherServer
        /// CONNACK 0x9D：服务端已迁移（安卓 connect() 会重试，最多 3 次）。
        case serverMoved
        case subscribeFailed
        case disconnected
        case timedOut
        /// v18：服务端发了 type=loginFailed 的 PUBLISH——QQ 音乐拒绝了扫码确认。
        case authorizationFailed
    }

    struct Authorization {
        let musicId: Int64
        let token: String
    }

    private let session: URLSession
    /// 收到的 WebSocket 字节缓冲（一条 WS 消息可能含半条或多条 MQTT 报文）。
    private var rxBuffer = Data()

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// 连接并等待授权。onScanned 只在收到 type=scanned 的推送时回调。
    /// 超时未授权抛 SubscriptionError.timedOut；连接/订阅失败抛对应错误；
    /// 服务端拒绝确认（type=loginFailed）抛 authorizationFailed。
    /// v19：新增可选 onDebug 诊断回调——订阅成功与每条 PUBLISH 都回一行摘要
    /// （见 run()），LoginService 把它显示在扫码页上，定位“确认后没反应”。
    /// v14：CONNACK 0x9C/0x9D 时按安卓原样重试连接最多 3 次（每次换一条新
    /// WebSocket——非零 CONNACK 后服务端会断开连接，旧 socket 不能复用）。
    /// v15 加固（录屏：码出来后等授权时闪退，根因未定位，见 V15-NOTES.md Step 0）：
    /// 每次重试前先判取消，并等 300ms 让上一条 WebSocket 完全拆掉再建下一条，
    /// 避免新旧 socket 重叠；取消时抛 CancellationError，不拿旧 lastError 顶替。
    func waitForAuthorization(
        qrcodeID: String, timeout: TimeInterval,
        onScanned: @escaping () -> Void,
        onDebug: ((String) -> Void)? = nil
    ) async throws -> Authorization {
        var lastError: Error = SubscriptionError.connectFailed
        // 安卓 connect()：attempt 从 1 数到 3，0x9C/0x9D 时继续，否则抛错。
        for attempt in 1...3 {
            try Task.checkCancellation()
            if attempt > 1 {
                // 上一条 socket 的底层连接未必立刻拆干净，等 300ms 再建下一条；
                // 取消时 sleep 直接抛 CancellationError，立即退出。
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            do {
                return try await waitForAuthorizationOnce(
                    qrcodeID: qrcodeID, timeout: timeout, onScanned: onScanned, onDebug: onDebug)
            } catch SubscriptionError.useAnotherServer {
                lastError = SubscriptionError.connectFailed
            } catch SubscriptionError.serverMoved {
                lastError = SubscriptionError.connectFailed
            }
        }
        try Task.checkCancellation()
        throw lastError
    }

    /// 一次连接尝试（建一条新 WebSocket → CONNECT → SUBSCRIBE → 等 PUBLISH）。
    private func waitForAuthorizationOnce(
        qrcodeID: String, timeout: TimeInterval,
        onScanned: @escaping () -> Void,
        onDebug: ((String) -> Void)? = nil
    ) async throws -> Authorization {
        guard let wsURL = URL(string: "wss://mu.y.qq.com:443/ws/handshake") else {
            throw SubscriptionError.connectFailed
        }
        var request = URLRequest(url: wsURL)
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Authorization.self) { group in
                group.addTask {
                    try await self.run(socket: socket, qrcodeID: qrcodeID, onScanned: onScanned, onDebug: onDebug)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    throw SubscriptionError.timedOut
                }
                guard let result = try await group.next() else {
                    throw SubscriptionError.disconnected
                }
                group.cancelAll()
                return result
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func run(
        socket: URLSessionWebSocketTask, qrcodeID: String,
        onScanned: @escaping () -> Void,
        onDebug: ((String) -> Void)? = nil
    ) async throws -> Authorization {
        rxBuffer = Data()
        let topic = "management.qrcode_login/\(qrcodeID)"
        // CONNECT：v14 clientId 改随机 UUID（安卓 Paho 用 UUID.randomUUID().toString()，
        // topic 只用于 SUBSCRIBE）；keepAlive 45 秒（安卓同款）。
        // v15：发包前先判取消，取消的任务不碰 socket。
        try Task.checkCancellation()
        try await socket.send(.data(Self.buildCONNECT(clientId: UUID().uuidString, qrcodeID: qrcodeID)))
        let connack = try await nextPacket(socket: socket)
        // v14：CONNACK 原因码 0x9C/0x9D 按安卓原样重试（见 waitForAuthorization），
        // 其他非零原因才算 connectFailed；原因码位置用变长解析，不再假设在第 3 字节。
        guard let reason = Self.connackReason(connack) else { throw SubscriptionError.connectFailed }
        switch reason {
        case 0x00: break
        case 0x9C: throw SubscriptionError.useAnotherServer
        case 0x9D: throw SubscriptionError.serverMoved
        default: throw SubscriptionError.connectFailed
        }
        // SUBSCRIBE（QoS 0）。
        try Task.checkCancellation()
        try await socket.send(.data(Self.buildSUBSCRIBE(packetId: 1, topic: topic)))
        let suback = try await nextPacket(socket: socket)
        guard Self.isSubackSuccess(suback) else { throw SubscriptionError.subscribeFailed }
        // v19 诊断：订阅成功先回一行，之后每条 PUBLISH 回一行摘要。
        onDebug?("已订阅，等待推送")
        // PING 保活（Keep Alive 45 秒，每 30 秒发一次）。
        let pingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { return }
                try? await socket.send(.data(Data([0xC0, 0x00])))
            }
        }
        defer { pingTask.cancel() }
        // 收 PUBLISH 循环。
        // v18：事件类型在 MQTT v5 用户属性 "type" 里（安卓 smali 核实），不在 payload：
        // "cookies" → 授权；"scanned" → 已扫码；"loginFailed" → 授权失败；
        // "canceled"/"timeout" → 换码；无 type → 整条忽略（安卓同款）。
        // v19：每条 PUBLISH 先经 onDebug 回一行摘要（编号/type/长度/payload 前 80 字），
        // 再走 type 分流；分流之前先做稳健性预检——payload 能解析出完整 cookies
        // 授权就直接返回（偏离安卓，理由见 V19-NOTES.md Step 4）。
        var publishCount = 0
        while true {
            try Task.checkCancellation()
            let packet = try await nextPacket(socket: socket)
            guard let publish = Self.parsePUBLISH(packet) else { continue }
            publishCount += 1
            let typeValue = publish.userProperties["type"]
            let preview = String(String(decoding: publish.payload, as: UTF8.self).prefix(80))
            onDebug?("推送#\(publishCount) type=\(typeValue ?? "无") 长度=\(publish.payload.count) \(preview)")
            // v19 稳健性：完整 cookies payload 只会在真授权时到达，先于 type 分流认账。
            // v20：type=cookies 时把提取诊断（键路径/候选/结果）一并打到扫码页；
            // 其余推送仍走静默预检，不刷屏。
            let extractDebug: ((String) -> Void)? = typeValue == "cookies" ? onDebug : nil
            if let auth = Self.parseAuthorizationPayload(publish.payload, debug: extractDebug) { return auth }
            switch typeValue {
            case "cookies":
                // type 说是 cookies、但 payload 没解析出授权（不完整）：不当已扫码，继续等。
                break
            case "scanned":
                onScanned()
            case "loginFailed":
                throw SubscriptionError.authorizationFailed
            case "canceled", "timeout":
                throw SubscriptionError.timedOut
            default:
                // 无 type 属性：忽略整条报文（安卓 messageArrived 同款）。
                continue
            }
        }
    }

    /// 从缓冲里取一整条 MQTT 报文；不够则继续收 WS 消息。
    private func nextPacket(socket: URLSessionWebSocketTask) async throws -> Data {
        while true {
            if let packet = Self.extractPacket(from: &rxBuffer) { return packet }
            let message = try await socket.receive()
            switch message {
            case .data(let data):
                rxBuffer.append(data)
            case .string(let text):
                rxBuffer.append(Data(text.utf8))
            @unknown default:
                break
            }
        }
    }

    // MARK: - MQTT v5 报文

    private static func appendVarInt(_ value: Int, to data: inout Data) {
        var v = value
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v > 0 { b |= 0x80 }
            data.append(b)
        } while v > 0
    }

    private static func appendUTF8(_ string: String, to data: inout Data) {
        let bytes = [UInt8](string.utf8)
        data.append(UInt8(bytes.count >> 8))
        data.append(UInt8(bytes.count & 0xFF))
        data.append(contentsOf: bytes)
    }

    /// CONNECT：协议 MQTT/等级 5、Clean Start、Keep Alive 45 秒（v14：安卓同款，
    /// 之前是 60 秒）；认证方式 pass；
    /// 用户属性 tmeAppID/business/hashTag/clientTag/userID（值见 V11-NOTES.md）。
    private static func buildCONNECT(clientId: String, qrcodeID: String) -> Data {
        var body = Data()
        appendUTF8("MQTT", to: &body)
        body.append(0x05)
        body.append(0x02)
        body.append(0x00)
        body.append(0x2D)
        var props = Data()
        props.append(0x15)
        appendUTF8("pass", to: &props)
        for (key, value) in [
            ("tmeAppID", "qqmusic"),
            ("business", "management"),
            ("hashTag", qrcodeID),
            ("clientTag", "management.user"),
            ("userID", qrcodeID),
        ] {
            props.append(0x26)
            appendUTF8(key, to: &props)
            appendUTF8(value, to: &props)
        }
        appendVarInt(props.count, to: &body)
        body.append(props)
        appendUTF8(clientId, to: &body)
        var packet = Data()
        packet.append(0x10)
        appendVarInt(body.count, to: &packet)
        packet.append(body)
        return packet
    }

    /// SUBSCRIBE：包 id + 用户属性（v14：安卓 connect() 带 authorization=tmelogin
    /// + pubsub=unicast，之前是空属性）+ topic（QoS 0）。
    private static func buildSUBSCRIBE(packetId: UInt16, topic: String) -> Data {
        var body = Data()
        body.append(UInt8(packetId >> 8))
        body.append(UInt8(packetId & 0xFF))
        var props = Data()
        for (key, value) in [
            ("authorization", "tmelogin"),
            ("pubsub", "unicast"),
        ] {
            props.append(0x26)
            appendUTF8(key, to: &props)
            appendUTF8(value, to: &props)
        }
        appendVarInt(props.count, to: &body)
        body.append(props)
        appendUTF8(topic, to: &body)
        body.append(0x00)
        var packet = Data()
        packet.append(0x82)
        appendVarInt(body.count, to: &packet)
        packet.append(body)
        return packet
    }

    /// 从缓冲取一整条报文（定长头 type/flags + 变长 Remaining Length + 体）。
    private static func extractPacket(from buffer: inout Data) -> Data? {
        guard buffer.count >= 2 else { return nil }
        var reader = ByteReader(data: buffer, offset: 1)
        guard let remaining = reader.varInt() else { return nil }
        let total = reader.offset + remaining
        guard buffer.count >= total else { return nil }
        let packet = Data(buffer[buffer.startIndex..<buffer.startIndex + total])
        buffer.removeFirst(total)
        return packet
    }

    /// CONNACK 原因码：跳过变长 Remaining Length 后取第 1 个标志字节后的原因字节。
    /// v14：之前假设原因码在第 3 字节（packet[3]），只有 Remaining Length 为 1 字节
    /// 时才成立；实测报文里 Remaining Length 是 1 字节（0x58）所以当时没错，但
    /// 0x9D 报文里原因码 0x9D 确实在第 3 字节——真正的问题是调用方把非零都当
    /// connectFailed。改成返回原因码，由 run() 按 0x9C/0x9D/其他分流。
    /// 报文结构：0x20 + Remaining Length（变长）+ flags（1 字节）+ reason（1 字节）。
    private static func connackReason(_ packet: Data) -> UInt8? {
        guard packet.count >= 2, packet[packet.startIndex] == 0x20 else { return nil }
        var reader = ByteReader(data: packet, offset: 1)
        guard reader.varInt() != nil,
              reader.byte() != nil,
              let reason = reader.byte() else { return nil }
        return reason
    }

    /// SUBACK：type 0x90 且原因码 < 0x80（0x00 已授权 QoS 0）。
    private static func isSubackSuccess(_ packet: Data) -> Bool {
        guard packet.count >= 4, packet[packet.startIndex] == 0x90 else { return false }
        var reader = ByteReader(data: packet, offset: 1)
        guard reader.varInt() != nil,
              reader.uint16() != nil,
              let propsLen = reader.varInt(),
              reader.bytes(propsLen) != nil,
              let reason = reader.byte() else { return false }
        return reason < 0x80
    }

    /// PUBLISH：解析 topic、payload 与用户属性（QoS 0 无包 id，QoS 1/2 有 2 字节包 id）。
    /// v18：之前属性段整段跳过，不知道事件类型；现在解析它——事件类型在用户属性
    /// "type" 里（安卓 smali 核实）。属性解析失败只丢属性、不丢整条报文。
    private static func parsePUBLISH(_ packet: Data) -> (topic: String, payload: Data, userProperties: [String: String])? {
        guard packet.count >= 2, (packet[packet.startIndex] & 0xF0) == 0x30 else { return nil }
        let qos = (packet[packet.startIndex] >> 1) & 0x03
        var reader = ByteReader(data: packet, offset: 1)
        guard reader.varInt() != nil,
              let topic = reader.utf8() else { return nil }
        if qos > 0 { guard reader.uint16() != nil else { return nil } }
        guard let propsLen = reader.varInt() else { return nil }
        let userProperties = Self.parseUserProperties(&reader, length: propsLen)
        let payload = Data(packet[packet.startIndex + reader.offset..<packet.endIndex])
        return (topic, payload, userProperties)
    }

    /// 解析 MQTT v5 属性段，返回其中的用户属性（key → value）。
    /// v19：跳表按 OASIS MQTT 5.0 Table 2-4 修正——v18 有多处错分类
    /// （0x1F 误作 UTF-8、0x24 误作 1 字节、0x22/0x23 误作 2 字节、0x27 误作
    /// 4 字节）且漏了 0x1D（Reason String）与 0x20；遇到这些标识符会提前
    /// 放弃解析、返回残缺字典，若它们排在 0x26 type 之前，type 就被静默
    /// 丢掉、报文被当“无 type”忽略（v18 确认后仍卡“已扫码”的嫌疑之一）。
    /// 未知标识符或长度不足时放弃解析、返回已收集的，不让整条报文失败。
    private static func parseUserProperties(_ reader: inout ByteReader, length propsLen: Int) -> [String: String] {
        guard let propsData = reader.bytes(propsLen) else { return [:] }
        var propsReader = ByteReader(data: propsData)
        var result: [String: String] = [:]
        while propsReader.offset < propsData.count {
            guard let id = propsReader.byte() else { return result }
            switch id {
            case 0x26: // 用户属性：UTF-8 键 + UTF-8 值。
                guard let key = propsReader.utf8(), let value = propsReader.utf8() else { return result }
                result[key] = value
            case 0x01, 0x17, 0x19, 0x22, 0x23, 0x25, 0x27, 0x28: // Byte（1 字节）。
                guard propsReader.byte() != nil else { return result }
            case 0x13, 0x1F, 0x20, 0x21: // Two Byte Integer（2 字节）。
                guard propsReader.uint16() != nil else { return result }
            case 0x02, 0x11, 0x18, 0x24: // Four Byte Integer（4 字节）。
                guard propsReader.bytes(4) != nil else { return result }
            case 0x0B: // Variable Byte Integer（变长整数，订阅标识符）。
                guard propsReader.varInt() != nil else { return result }
            case 0x03, 0x08, 0x12, 0x15, 0x1A, 0x1C, 0x1D: // UTF-8 Encoded String。
                guard propsReader.utf8() != nil else { return result }
            case 0x09, 0x16: // Binary Data（变长长度 + 内容）。
                guard let len = propsReader.varInt(), propsReader.bytes(len) != nil else { return result }
            default:
                return result
            }
        }
        return result
    }

    /// 授权 payload 解析（v20 容错化，单点：payload 预检与 type=cookies 分支共用）。
    /// v19 及之前只认经典形状 {"cookies": {"qqmusic_uin": …, "qqmusic_key": …}}；
    /// v19 真机证实服务端实际推的是以 {"commConf": {…cookie 属性…}} 开头的
    /// 1202 字节 payload，凭证藏在结构深处、经典形状对不上，所以不登录。
    /// 现在按顺序提取：
    /// a. 经典形状：只在顶层 "cookies" 字典内收集候选；
    /// b. 递归提取：没集齐的凭证再对整棵 JSON 树递归收集（任意深度，含
    ///    commConf 内部与数组元素）。收集规则与值的取法见 collectCredentials /
    ///    scalarValue。成功条件不变：uin 解析为 Int64 且 > 0、key 非空字符串；
    /// 成功即返回 Authorization，走原有 Login 换会话（LoginService 未动）。
    /// debug 非 nil 时（调用方仅对 type=cookies 推送传入）回诊断行：键路径
    /// 摘要、每个候选的来源步骤/路径与值长（绝不回值本身）、成功或失败原因。
    private static func parseAuthorizationPayload(_ payload: Data, debug: ((String) -> Void)? = nil) -> Authorization? {
        guard let root = try? JSONSerialization.jsonObject(with: payload) else {
            debug?("提取失败: 非JSON 长度=\(payload.count)")
            return nil
        }
        if debug != nil {
            debug?("解析 cookies 长度=\(payload.count) 键: \(String(Self.keyPathSummary(root).prefix(220)))")
        }
        var uin: (value: Any, path: String, step: String)?
        var key: (value: Any, path: String, step: String)?
        // a. 经典形状：先只在顶层 cookies 字典里找。
        if let cookies = (root as? [String: Any])?["cookies"] as? [String: Any] {
            Self.collectCredentials(cookies, path: "cookies", step: "a", uin: &uin, key: &key)
        }
        // b. 递归提取：缺哪个再整棵树找哪个（先到先得，只填空缺）。
        if uin == nil || key == nil {
            Self.collectCredentials(root, path: "", step: "b", uin: &uin, key: &key)
        }
        if let u = uin { debug?("候选 uin 步骤\(u.step)@\(u.path) 值长=\(Self.valueLength(u.value))") }
        if let k = key { debug?("候选 key 步骤\(k.step)@\(k.path) 值长=\(Self.valueLength(k.value))") }
        guard let u = uin else {
            debug?("提取失败: 未找到uin")
            return nil
        }
        guard let musicId = Self.int64Value(u.value), musicId > 0 else {
            debug?("提取失败: uin不大于0")
            return nil
        }
        guard let k = key else {
            debug?("提取失败: 未找到key")
            return nil
        }
        guard let token = k.value as? String, !token.isEmpty else {
            debug?("提取失败: key为空")
            return nil
        }
        debug?("提取成功 uin位数=\(String(musicId).count) key长=\(token.count)")
        return Authorization(musicId: musicId, token: token)
    }

    /// 递归收集 qqmusic_uin / qqmusic_key 候选（只填空缺，先到先得）。
    /// 命中方式：① 字典中直接以 qqmusic_uin / qqmusic_key 为键；
    /// ② cookie 条目对象 {"name": "qqmusic_uin", "value": …}（数组元素或
    /// 字典嵌套都算）。命中后仍继续下钻其余子树，找另一个凭证。
    private static func collectCredentials(
        _ node: Any, path: String, step: String,
        uin: inout (value: Any, path: String, step: String)?,
        key: inout (value: Any, path: String, step: String)?
    ) {
        if let dict = node as? [String: Any] {
            if let name = dict["name"] as? String, let raw = dict["value"], let v = Self.scalarValue(raw) {
                if name == "qqmusic_uin", uin == nil { uin = (v, path, step) }
                if name == "qqmusic_key", key == nil { key = (v, path, step) }
            }
            for (k, v) in dict {
                let childPath = path.isEmpty ? k : "\(path).\(k)"
                if k == "qqmusic_uin", uin == nil, let s = Self.scalarValue(v) { uin = (s, childPath, step) }
                if k == "qqmusic_key", key == nil, let s = Self.scalarValue(v) { key = (s, childPath, step) }
                Self.collectCredentials(v, path: childPath, step: step, uin: &uin, key: &key)
            }
        } else if let array = node as? [Any] {
            for (index, element) in array.enumerated() {
                Self.collectCredentials(element, path: "\(path)[\(index)]", step: step, uin: &uin, key: &key)
            }
        }
    }

    /// 凭证值的取法：字符串/数字直接用；对象取其 "value" 字段（仍须是字符串
    /// 或数字）——覆盖 cookie 名→属性对象映射 {"qqmusic_key": {"value": "…",
    /// "domain": …}} 与 commConf 形态；扁平 name→字符串映射即标量情形。
    private static func scalarValue(_ raw: Any) -> Any? {
        if raw is String || raw is NSNumber { return raw }
        if let dict = raw as? [String: Any], let v = dict["value"], v is String || v is NSNumber { return v }
        return nil
    }

    /// uin 原始值 → Int64：字符串按十进制解析，数字直接取。
    private static func int64Value(_ raw: Any) -> Int64? {
        if let s = raw as? String { return Int64(s) }
        if let n = raw as? NSNumber { return n.int64Value }
        return nil
    }

    /// 候选值的“长度”（诊断用，绝不输出值本身）：字符串按字符数，数字按位数。
    private static func valueLength(_ raw: Any) -> Int {
        if let s = raw as? String { return s.count }
        if let n = raw as? NSNumber { return String(n.int64Value).count }
        return 0
    }

    /// JSON 键路径摘要（诊断用）：只列键名、不列任何值；字典递归到第 3 层，
    /// 数组记 [×n] 并下钻第一个元素。例：commConf{value,domain,expires,httpOnly}。
    private static func keyPathSummary(_ root: Any) -> String {
        guard let dict = root as? [String: Any] else { return "(顶层非对象)" }
        return dict.keys.sorted().map { name in
            Self.keySummaryEntry(key: name, value: dict[name]!, depth: 1)
        }.joined(separator: " ")
    }

    private static func keySummaryEntry(key: String, value: Any, depth: Int) -> String {
        if let dict = value as? [String: Any] {
            guard depth < 3 else { return "\(key){…}" }
            let inner = dict.keys.sorted().map {
                Self.keySummaryEntry(key: $0, value: dict[$0]!, depth: depth + 1)
            }.joined(separator: ",")
            return "\(key){\(inner)}"
        }
        if let array = value as? [Any] {
            if depth < 3, let firstDict = array.first as? [String: Any] {
                let inner = firstDict.keys.sorted().map {
                    Self.keySummaryEntry(key: $0, value: firstDict[$0]!, depth: depth + 1)
                }.joined(separator: ",")
                return "\(key)[×\(array.count){\(inner)}]"
            }
            return "\(key)[×\(array.count)]"
        }
        return key
    }
}

/// MQTT 报文的字节读取器（Data 上的游标）。
/// v17：Data 可能是子序列（startIndex 非 0）——rxBuffer 经 removeFirst 后
/// startIndex 前进，packet 也是从 slice 建的。旧代码用裸 Int 下标
/// data[offset]，guard 只用 data.count 判断；offset < count 能过，
/// 但 offset 落在 startIndex 之下时下标越界 → precondition trap（brk #1，
/// v15/v16 两次崩溃日志同位置）。全部下标改成 startIndex 相对。
private struct ByteReader {
    let data: Data
    var offset: Int

    init(data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    mutating func byte() -> UInt8? {
        guard offset < data.count else { return nil }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func uint16() -> UInt16? {
        guard let high = byte(), let low = byte() else { return nil }
        return (UInt16(high) << 8) | UInt16(low)
    }

    /// 变长整数（每字节低 7 位 + 延续位，最多 4 字节）。
    mutating func varInt() -> Int? {
        var value = 0
        var shift = 0
        while shift < 28 {
            guard let b = byte() else { return nil }
            value |= Int(b & 0x7F) << shift
            if b & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    mutating func utf8() -> String? {
        guard let len = uint16(), offset + Int(len) <= data.count else { return nil }
        let start = data.startIndex + offset
        let sub = data[start..<start + Int(len)]
        offset += Int(len)
        return String(bytes: sub, encoding: .utf8)
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard offset + count <= data.count else { return nil }
        let start = data.startIndex + offset
        let sub = data[start..<start + count]
        offset += count
        return Data(sub)
    }
}
