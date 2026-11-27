import Foundation

/// 最小 MQTT v5 客户端（QQ 音乐扫码状态推送专用），走 URLSessionWebSocketTask。
/// v11：安卓用 Eclipse Paho MQTTv5 订阅 `wss://mu.y.qq.com:443/ws/handshake` 收扫码状态；
/// iOS 工程无第三方库，为保持改动最小，这里只实现登录扫码需要的最小子集：
/// CONNECT（带用户属性）→ SUBSCRIBE → 收 PUBLISH（cookies → 授权）→ PING 保活。
/// v18：事件类型在 MQTT v5 用户属性 "type" 里（安卓 smali 核实），之前
/// 一律当“已扫码”处理，导致 loginFailed/canceled/timeout 推送也被误读成
/// 已扫码、卡到 5 分钟超时。见 V18-NOTES.md Step 0。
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
    /// v14：CONNACK 0x9C/0x9D 时按安卓原样重试连接最多 3 次（每次换一条新
    /// WebSocket——非零 CONNACK 后服务端会断开连接，旧 socket 不能复用）。
    /// v15 加固（录屏：码出来后等授权时闪退，根因未定位，见 V15-NOTES.md Step 0）：
    /// 每次重试前先判取消，并等 300ms 让上一条 WebSocket 完全拆掉再建下一条，
    /// 避免新旧 socket 重叠；取消时抛 CancellationError，不拿旧 lastError 顶替。
    func waitForAuthorization(
        qrcodeID: String, timeout: TimeInterval,
        onScanned: @escaping () -> Void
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
                    qrcodeID: qrcodeID, timeout: timeout, onScanned: onScanned)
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
        onScanned: @escaping () -> Void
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
                    try await self.run(socket: socket, qrcodeID: qrcodeID, onScanned: onScanned)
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
        onScanned: @escaping () -> Void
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
        while true {
            try Task.checkCancellation()
            let packet = try await nextPacket(socket: socket)
            guard let publish = Self.parsePUBLISH(packet) else { continue }
            switch publish.userProperties["type"] {
            case "cookies":
                // 只有 cookies 事件才解析授权；解析失败也不当已扫码，继续等。
                if let auth = Self.parseAuthorizationPayload(publish.payload) { return auth }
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
    /// v18：属性标识符按 OASIS MQTT 5.0 Table 2-4 跳过（0x26 用户属性是 UTF-8 键值对；
    /// 0x15 鉴权方式是 UTF-8 字符串，与 buildCONNECT 的用法一致）。
    /// 未知标识符或长度不足时放弃解析、返回已收集的，不让整条报文失败。
    /// PUBLISH 能带的属性只有 0x01/0x02/0x03/0x08/0x09/0x0B/0x26，其余分支为求稳妥。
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
            case 0x01, 0x17, 0x19, 0x24, 0x25, 0x28, 0x29, 0x2A: // 1 字节。
                guard propsReader.byte() != nil else { return result }
            case 0x13, 0x21, 0x22, 0x23: // 2 字节整数。
                guard propsReader.uint16() != nil else { return result }
            case 0x02, 0x11, 0x18, 0x27: // 4 字节整数。
                guard propsReader.bytes(4) != nil else { return result }
            case 0x0B: // 变长整数（订阅标识符）。
                guard propsReader.varInt() != nil else { return result }
            case 0x03, 0x08, 0x12, 0x15, 0x1A, 0x1C, 0x1F: // UTF-8 字符串。
                guard propsReader.utf8() != nil else { return result }
            case 0x09, 0x16: // 二进制数据（2 字节长度 + 内容）。
                guard let len = propsReader.uint16(), propsReader.bytes(Int(len)) != nil else { return result }
            default:
                return result
            }
        }
        return result
    }

    /// 授权 payload：{"cookies": {"qqmusic_uin": "<uin>", "qqmusic_key": "<key>"}}。
    private static func parseAuthorizationPayload(_ payload: Data) -> Authorization? {
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let cookies = json["cookies"] as? [String: Any],
              let key = cookies["qqmusic_key"] as? String, !key.isEmpty else { return nil }
        let uin: Int64?
        if let s = cookies["qqmusic_uin"] as? String {
            uin = Int64(s)
        } else if let n = cookies["qqmusic_uin"] as? Int64 {
            uin = n
        } else if let n = cookies["qqmusic_uin"] as? Int {
            uin = Int64(n)
        } else {
            uin = nil
        }
        guard let musicId = uin else { return nil }
        return Authorization(musicId: musicId, token: key)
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
