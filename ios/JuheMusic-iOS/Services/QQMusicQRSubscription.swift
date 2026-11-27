import Foundation

/// 最小 MQTT v5 客户端（QQ 音乐扫码状态推送专用），走 URLSessionWebSocketTask。
/// v11：安卓用 Eclipse Paho MQTTv5 订阅 `wss://mu.y.qq.com:443/ws/handshake` 收扫码状态；
/// iOS 工程无第三方库，为保持改动最小，这里只实现登录扫码需要的最小子集：
/// CONNECT（带用户属性）→ SUBSCRIBE → 收 PUBLISH（cookies → 授权）→ PING 保活。
/// 注意：本机无 Xcode，无法编译验证；也未经真机联调。风险见 V11-NOTES.md：
/// （1）URLSessionWebSocketTask 不保证发 `Sec-WebSocket-Protocol: mqtt`，服务端若强制要求
/// 子协议会拒连；（2）服务端推送的非授权事件格式未在 smali 里核实，一律当“已扫码”处理，
/// 过期靠 5 分钟超时兜底。
final class QQMusicQRSubscription {
    enum SubscriptionError: Error {
        case connectFailed
        case subscribeFailed
        case disconnected
        case timedOut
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

    /// 连接并等待授权。onScanned 在收到非授权推送（通常是已扫码）时回调。
    /// 超时未授权抛 SubscriptionError.timedOut；连接/订阅失败抛对应错误。
    func waitForAuthorization(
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
        // CONNECT（clientId 与 topic 同名，见 QqMusicQrSubscription.smali）。
        try await socket.send(.data(Self.buildCONNECT(clientId: topic, qrcodeID: qrcodeID)))
        let connack = try await nextPacket(socket: socket)
        guard Self.isConnackSuccess(connack) else { throw SubscriptionError.connectFailed }
        // SUBSCRIBE（QoS 0）。
        try await socket.send(.data(Self.buildSUBSCRIBE(packetId: 1, topic: topic)))
        let suback = try await nextPacket(socket: socket)
        guard Self.isSubackSuccess(suback) else { throw SubscriptionError.subscribeFailed }
        // PING 保活（Keep Alive 60 秒，每 30 秒发一次）。
        let pingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { return }
                try? await socket.send(.data(Data([0xC0, 0x00])))
            }
        }
        defer { pingTask.cancel() }
        // 收 PUBLISH 循环。
        while true {
            try Task.checkCancellation()
            let packet = try await nextPacket(socket: socket)
            guard let publish = Self.parsePUBLISH(packet) else { continue }
            if let auth = Self.parseAuthorizationPayload(publish.payload) { return auth }
            onScanned()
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

    /// CONNECT：协议 MQTT/等级 5、Clean Start、Keep Alive 60 秒；认证方式 pass；
    /// 用户属性 tmeAppID/business/hashTag/clientTag/userID（值见 V11-NOTES.md）。
    private static func buildCONNECT(clientId: String, qrcodeID: String) -> Data {
        var body = Data()
        appendUTF8("MQTT", to: &body)
        body.append(0x05)
        body.append(0x02)
        body.append(0x00)
        body.append(0x3C)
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

    /// SUBSCRIBE：包 id + 空属性 + topic（QoS 0）。
    private static func buildSUBSCRIBE(packetId: UInt16, topic: String) -> Data {
        var body = Data()
        body.append(UInt8(packetId >> 8))
        body.append(UInt8(packetId & 0xFF))
        body.append(0x00)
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

    /// CONNACK：type 0x20 且原因码（第 4 字节）为 0。
    private static func isConnackSuccess(_ packet: Data) -> Bool {
        packet.count >= 4 && packet[packet.startIndex] == 0x20
            && packet[packet.startIndex + 3] == 0x00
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

    /// PUBLISH：解析 topic 与 payload（QoS 0 无包 id，QoS 1/2 有 2 字节包 id；属性段跳过）。
    private static func parsePUBLISH(_ packet: Data) -> (topic: String, payload: Data)? {
        guard packet.count >= 2, (packet[packet.startIndex] & 0xF0) == 0x30 else { return nil }
        let qos = (packet[packet.startIndex] >> 1) & 0x03
        var reader = ByteReader(data: packet, offset: 1)
        guard reader.varInt() != nil,
              let topic = reader.utf8() else { return nil }
        if qos > 0 { guard reader.uint16() != nil else { return nil } }
        guard let propsLen = reader.varInt(),
              reader.bytes(propsLen) != nil else { return nil }
        let payload = Data(packet[packet.startIndex + reader.offset..<packet.endIndex])
        return (topic, payload)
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
        return data[offset]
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
        let sub = data[offset..<offset + Int(len)]
        offset += Int(len)
        return String(bytes: sub, encoding: .utf8)
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard offset + count <= data.count else { return nil }
        let sub = data[offset..<offset + count]
        offset += count
        return Data(sub)
    }
}
