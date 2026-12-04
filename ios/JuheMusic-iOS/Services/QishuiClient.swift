import CommonCrypto
import CryptoKit
import Foundation
import Security
import UIKit
import WebKit

/// 汽水音乐（v28，第三音源）：按 V28-AUDIT + 安卓 smali
/// （smali_classes4/io/github/currencortex/music/data/qishui/）逐项复现。
/// 登录 = 抖音开放平台 OAuth 扫码（抖音 App 扫码确认，符合用户
/// 「只走本机 App 扫码确认」规则）；凭证 = bd-ticket-guard 一套
/// （EC-P256 密钥对 + 手工 DER 拼 CSR + 服务端签发 cert/ticket/ts_sign），
/// 落盘 record 只在登录成功那一刻写（SessionStore/Keychain）。
/// ticket 无续期（安卓同缺陷）：失效时明示「登录已过期，请重新扫码」，
/// 绝不静默失败（见 QishuiClient.ticketExpired 与首页诊断行）。

// MARK: - JSON 容错取数（对标 QishuiRepositoryKt 的 access$obj/str/num/bool/arr）

enum QishuiJSON {
    static func obj(_ dict: [String: Any]?, _ key: String) -> [String: Any] {
        (dict?[key] as? [String: Any]) ?? [:]
    }

    static func arr(_ dict: [String: Any]?, _ key: String) -> [[String: Any]] {
        (dict?[key] as? [[String: Any]]) ?? []
    }

    /// 字符串取数：String 原样；NSNumber 取其字符串形（整数不带小数点）。
    static func str(_ dict: [String: Any]?, _ key: String) -> String {
        guard let value = dict?[key] else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    static func num(_ dict: [String: Any]?, _ key: String) -> Int64 {
        guard let value = dict?[key] else { return 0 }
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) ?? 0 }
        return 0
    }

    static func bool(_ dict: [String: Any]?, _ key: String) -> Bool {
        guard let value = dict?[key] else { return false }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let string = value as? String {
            return ["true", "1", "yes"].contains(string.lowercased())
        }
        return false
    }

    static func parse(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

// MARK: - DER 工具（对标 QishuiRepositoryKt.der：标签 + 长度 + 内容）

enum QishuiDER {
    /// der(tag, parts)：content = 各 part 拼接；长度 <0x80 一字节、
    /// <0x100 为 0x81+一字节、否则 0x82+两字节大端（与安卓逐字节一致）。
    static func encode(tag: UInt8, parts: [Data]) -> Data {
        var content = Data()
        for part in parts { content.append(part) }
        var out = Data([tag])
        if content.count < 0x80 {
            out.append(UInt8(content.count))
        } else if content.count < 0x100 {
            out.append(0x81)
            out.append(UInt8(content.count))
        } else {
            out.append(0x82)
            out.append(UInt8((content.count >> 8) & 0xff))
            out.append(UInt8(content.count & 0xff))
        }
        out.append(content)
        return out
    }

    static func oid(_ contentBytes: [UInt8]) -> Data {
        encode(tag: 0x06, parts: [Data(contentBytes)])
    }

    /// 极简 DER 读子（只给自检与 PKCS#8 取私钥标量用）：
    /// 读一个 TLV，返回 (tag, content, 剩余)。
    static func readTLV(_ data: Data) -> (tag: UInt8, content: Data, rest: Data)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        let tag = bytes[0]
        var offset = 1
        let first = bytes[offset]
        offset += 1
        var length = 0
        if first < 0x80 {
            length = Int(first)
        } else if first == 0x81 {
            guard bytes.count > offset else { return nil }
            length = Int(bytes[offset])
            offset += 1
        } else if first == 0x82 {
            guard bytes.count > offset + 1 else { return nil }
            length = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
            offset += 2
        } else {
            return nil
        }
        guard bytes.count >= offset + length else { return nil }
        let content = Data(bytes[offset..<(offset + length)])
        let rest = offset + length < bytes.count
            ? Data(bytes[(offset + length)...]) : Data()
        return (tag, content, rest)
    }

    /// 把一个 SEQUENCE 的 content 拆成子 TLV 列表（原样保留每个 TLV 全字节）。
    static func children(ofContent content: Data) -> [Data] {
        var result: [Data] = []
        var rest = content
        while !rest.isEmpty {
            guard let tlv = readTLV(rest) else { break }
            let consumed = rest.count - tlv.rest.count
            result.append(Data([UInt8](rest).prefix(consumed)))
            rest = tlv.rest
        }
        return result
    }

    static func content(ofTLV tlv: Data) -> Data? {
        readTLV(tlv)?.content
    }
}

// MARK: - bd-ticket-guard（QishuiRepositoryKt.createQishuiGuard / guard 的签名部分）

/// 逐字节移植安卓实现：
/// - 密钥对 EC secp256r1；subject 三个 RDN（CN=bd-ticket-guard、OU=""、O=""）；
/// - CRI = SEQ(version INTEGER 0, subject, SPKI, [0] 空)；
/// - SHA256withECDSA 签 CRI（Java 输出 DER 签名；CryptoKit 输出 P1363，
///   在此做 P1363→DER 转换，逐字节对齐）；
/// - CSR = SEQ(CRI, algId(SEQ(OID ecdsa-with-SHA256)), BIT STRING(0x00 || 签名))；
/// - 返回 (b64(PKCS#8 私钥), b64(PEM 串 UTF-8))，与安卓 Pair 顺序一致。
enum QishuiGuard {
    /// ecdsa-with-SHA256 OID 内容字节（1.2.840.10045.4.3.2）。
    private static let ecdsaSHA256OID: [UInt8] =
        [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]
    /// id-ecPublicKey / prime256v1 OID 内容字节。
    private static let ecPublicKeyOID: [UInt8] =
        [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]
    private static let prime256v1OID: [UInt8] =
        [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]

    struct KeyMaterial {
        var privateKey: P256.Signing.PrivateKey
        var spkiDER: Data
        var pkcs8DER: Data
    }

    static func makeKeyMaterial() -> KeyMaterial {
        let key = P256.Signing.PrivateKey()
        return keyMaterial(from: key)
    }

    static func keyMaterial(from key: P256.Signing.PrivateKey) -> KeyMaterial {
        let algID = QishuiDER.encode(tag: 0x30, parts: [
            QishuiDER.oid(ecPublicKeyOID), QishuiDER.oid(prime256v1OID),
        ])
        let x963 = key.publicKey.x963Representation
        let spki = QishuiDER.encode(tag: 0x30, parts: [
            algID,
            QishuiDER.encode(tag: 0x03, parts: [Data([0x00]), x963]),
        ])
        // SEC1 ECPrivateKey：SEQ(version 1, 私钥八位组串, [1] 公钥 BIT STRING)。
        let sec1 = QishuiDER.encode(tag: 0x30, parts: [
            QishuiDER.encode(tag: 0x02, parts: [Data([0x01])]),
            QishuiDER.encode(tag: 0x04, parts: [key.rawRepresentation]),
            QishuiDER.encode(tag: 0xa1, parts: [
                QishuiDER.encode(tag: 0x03, parts: [Data([0x00]), x963]),
            ]),
        ])
        let pkcs8 = QishuiDER.encode(tag: 0x30, parts: [
            QishuiDER.encode(tag: 0x02, parts: [Data([0x00])]),
            algID,
            QishuiDER.encode(tag: 0x04, parts: [sec1]),
        ])
        return KeyMaterial(privateKey: key, spkiDER: spki, pkcs8DER: pkcs8)
    }

    /// 从 b64(PKCS#8) 恢复私钥（guard 签名时用，安卓 KeyFactory 同路）：
    /// 外层 SEQ → 第三个元素 OCTET STRING 内是 SEC1 → 第二个元素是私钥标量。
    static func privateKey(fromPKCS8Base64 b64: String) -> P256.Signing.PrivateKey? {
        guard let der = Data(base64Encoded: b64),
              let outer = QishuiDER.readTLV(der), outer.tag == 0x30 else { return nil }
        let parts = QishuiDER.children(ofContent: outer.content)
        guard parts.count == 3, let sec1Wrapped = QishuiDER.content(ofTLV: parts[2]),
              let sec1 = QishuiDER.readTLV(sec1Wrapped), sec1.tag == 0x30
        else { return nil }
        let sec1Parts = QishuiDER.children(ofContent: sec1.content)
        guard sec1Parts.count >= 2,
              let scalar = QishuiDER.content(ofTLV: sec1Parts[1]),
              scalar.count == 32 else { return nil }
        return try? P256.Signing.PrivateKey(rawRepresentation: scalar)
    }

    /// attribute(type, value)：SET(SEQ(OID 2.5.4.<type>, UTF8String value))。
    private static func attribute(type: UInt8, value: String) -> Data {
        let oid = QishuiDER.oid([0x55, 0x04, type])
        let string = QishuiDER.encode(tag: 0x0c, parts: [Data(value.utf8)])
        let sequence = QishuiDER.encode(tag: 0x30, parts: [oid, string])
        return QishuiDER.encode(tag: 0x31, parts: [sequence])
    }

    /// P1363（r||s 各 32 字节）→ DER ECDSA 签名（Java Signature.sign() 的输出形）。
    static func derSignature(fromP1363 raw: Data) -> Data? {
        guard raw.count == 64 else { return nil }
        func derInteger(_ bytes: Data) -> Data {
            var trimmed = [UInt8](bytes)
            while trimmed.count > 1, trimmed[0] == 0 { trimmed.removeFirst() }
            if let first = trimmed.first, first & 0x80 != 0 {
                trimmed.insert(0, at: 0)
            }
            return QishuiDER.encode(tag: 0x02, parts: [Data(trimmed)])
        }
        let r = derInteger(Data([UInt8](raw).prefix(32)))
        let s = derInteger(Data([UInt8](raw).suffix(32)))
        return QishuiDER.encode(tag: 0x30, parts: [r, s])
    }

    /// DER ECDSA 签名 → P1363（自检验签用）。
    static func p1363Signature(fromDER der: Data) -> Data? {
        guard let outer = QishuiDER.readTLV(der), outer.tag == 0x30 else { return nil }
        let parts = QishuiDER.children(ofContent: outer.content)
        guard parts.count == 2 else { return nil }
        var out = Data()
        for part in parts {
            guard var bytes = QishuiDER.content(ofTLV: part).map([UInt8].init)
            else { return nil }
            while bytes.count > 1, bytes[0] == 0 { bytes.removeFirst() }
            guard bytes.count <= 32 else { return nil }
            out.append(Data(repeating: 0, count: 32 - bytes.count))
            out.append(Data(bytes))
        }
        return out
    }

    /// SHA256withECDSA 签名（输入/输出均与 Java Signature 对齐：DER 形）。
    static func signDER(
        _ content: Data, key: P256.Signing.PrivateKey
    ) -> Data? {
        guard let signature = try? key.signature(for: content) else { return nil }
        return derSignature(fromP1363: signature.rawRepresentation)
    }

    /// createQishuiGuard()：返回 (keyB64, csrB64)，顺序与安卓 Pair 一致。
    static func createGuard() -> (keyBase64: String, csrBase64: String)? {
        let material = makeKeyMaterial()
        guard let csrDER = buildCSR(material: material) else { return nil }
        let csrB64 = csrDER.base64EncodedString()
        let chunks = stride(from: 0, to: csrB64.count, by: 64).map {
            let start = csrB64.index(csrB64.startIndex, offsetBy: $0)
            let end = csrB64.index(start, offsetBy: min(64, csrB64.count - $0))
            return String(csrB64[start..<end])
        }
        let pem = "-----BEGIN CERTIFICATE REQUEST-----\n"
            + chunks.joined(separator: "\n")
            + "\n-----END CERTIFICATE REQUEST-----\n"
        return (
            material.pkcs8DER.base64EncodedString(),
            Data(pem.utf8).base64EncodedString()
        )
    }

    private static func buildCSR(material: KeyMaterial) -> Data? {
        let subject = QishuiDER.encode(tag: 0x30, parts: [
            attribute(type: 3, value: "bd-ticket-guard"),
            attribute(type: 11, value: ""),
            attribute(type: 10, value: ""),
        ])
        let cri = QishuiDER.encode(tag: 0x30, parts: [
            QishuiDER.encode(tag: 0x02, parts: [Data([0x00])]),
            subject,
            material.spkiDER,
            QishuiDER.encode(tag: 0xa0, parts: []),
        ])
        guard let signature = signDER(cri, key: material.privateKey) else { return nil }
        let algID = QishuiDER.encode(tag: 0x30, parts: [
            QishuiDER.oid(ecdsaSHA256OID),
        ])
        let signatureValue = QishuiDER.encode(tag: 0x03, parts: [
            Data([0x00]), signature,
        ])
        return QishuiDER.encode(tag: 0x30, parts: [cri, algID, signatureValue])
    }

    // MARK: 自检（v28 阶段 1：先自证密码学移植无误，再接登录）

    /// 自检三件事（全在本地，不发网络）：
    /// 1. CSR 结构回读：外层 SEQ 三元素；CRI 四元素、version=0、subject 三个
    ///    SET 且 CN == "bd-ticket-guard"、SPKI 与独立构造逐字节一致、[0] 为空；
    ///    算法 OID 字节 == ecdsa-with-SHA256；签名 BIT STRING 首字节 0。
    /// 2. 签名回路：用私钥对 guard 同款签名串签 DER → 转 P1363 → 公钥验签通过。
    /// 3. PKCS#8 回路：编码 → 取回标量 → 重建私钥 → 公钥与原公钥逐字节一致。
    /// 返回一行结论（进登录诊断区显示；失败时带具体哪一步）。
    static func selfCheck() -> String {
        let material = makeKeyMaterial()
        // 3. PKCS#8 回路
        let keyB64 = material.pkcs8DER.base64EncodedString()
        guard let restored = privateKey(fromPKCS8Base64: keyB64) else {
            return "guard 自检失败：PKCS#8 回读不出私钥"
        }
        guard restored.publicKey.x963Representation
                == material.privateKey.publicKey.x963Representation else {
            return "guard 自检失败：PKCS#8 回读公钥不一致"
        }
        // 1. CSR 结构
        guard let csr = buildCSR(material: material),
              let outer = QishuiDER.readTLV(csr), outer.tag == 0x30 else {
            return "guard 自检失败：CSR 外层解析失败"
        }
        let top = QishuiDER.children(ofContent: outer.content)
        guard top.count == 3 else { return "guard 自检失败：CSR 元素数 \(top.count)≠3" }
        guard let cri = QishuiDER.readTLV(top[0]), cri.tag == 0x30 else {
            return "guard 自检失败：CRI 不是 SEQUENCE"
        }
        let criParts = QishuiDER.children(ofContent: cri.content)
        guard criParts.count == 4 else {
            return "guard 自检失败：CRI 元素数 \(criParts.count)≠4"
        }
        guard QishuiDER.content(ofTLV: criParts[0]) == Data([0x00]) else {
            return "guard 自检失败：CRI version 不是 0"
        }
        guard let subject = QishuiDER.readTLV(criParts[1]), subject.tag == 0x30 else {
            return "guard 自检失败：subject 不是 SEQUENCE"
        }
        let rdns = QishuiDER.children(ofContent: subject.content)
        guard rdns.count == 3 else {
            return "guard 自检失败：subject RDN 数 \(rdns.count)≠3"
        }
        // 第一个 RDN：SET(SEQ(OID 2.5.4.3, UTF8 "bd-ticket-guard"))
        guard let firstRDN = QishuiDER.readTLV(rdns[0]), firstRDN.tag == 0x31,
              let rdnInner = QishuiDER.children(ofContent: firstRDN.content).first,
              let rdnSeq = QishuiDER.readTLV(rdnInner), rdnSeq.tag == 0x30
        else { return "guard 自检失败：CN RDN 结构不对" }
        let rdnParts = QishuiDER.children(ofContent: rdnSeq.content)
        guard rdnParts.count == 2,
              QishuiDER.content(ofTLV: rdnParts[0]) == Data([0x55, 0x04, 0x03]),
              QishuiDER.content(ofTLV: rdnParts[1])
                == Data("bd-ticket-guard".utf8) else {
            return "guard 自检失败：CN 值不是 bd-ticket-guard"
        }
        guard criParts[2] == material.spkiDER else {
            return "guard 自检失败：CRI 内 SPKI 与独立构造不一致"
        }
        guard let attrs = QishuiDER.readTLV(criParts[3]),
              attrs.tag == 0xa0, attrs.content.isEmpty else {
            return "guard 自检失败：CRI [0] 属性区不为空或标签不对"
        }
        guard let alg = QishuiDER.readTLV(top[1]), alg.tag == 0x30,
              let algInner = QishuiDER.children(ofContent: alg.content).first,
              QishuiDER.content(ofTLV: algInner) == Data(ecdsaSHA256OID) else {
            return "guard 自检失败：签名算法 OID 不对"
        }
        guard let bitString = QishuiDER.readTLV(top[2]), bitString.tag == 0x03,
              bitString.content.first == 0x00 else {
            return "guard 自检失败：签名 BIT STRING 首字节不是 0"
        }
        // 2. 签名回路（guard 同款签名串形状）
        let probe = Data(
            "ticket=selfcheck&path=/api/luna/v1/platform/me/info/&timestamp=1700000000".utf8
        )
        guard let derSig = signDER(probe, key: material.privateKey),
              let p1363 = p1363Signature(fromDER: derSig),
              let ecdsa = try? P256.Signing.ECDSASignature(rawRepresentation: p1363),
              material.privateKey.publicKey.isValidSignature(ecdsa, for: probe)
        else { return "guard 自检失败：签名/验签回路不通" }
        return "guard 自检通过（CSR 结构 + 签名回路 + PKCS#8 回读）"
    }
}

// MARK: - 汽水错误（对标安卓 http() 的 fail 文案与登录失效码集）

enum QishuiError: LocalizedError {
    /// 服务端明确的登录失效码（28000011/28000015/28000016/10007）。
    /// v37（ITEM Q2）：关联值带服务端原始 err code + message 摘要——
    /// 此前抛错时把 code 丢了，上层一律映射成「登录失效」一句，
    /// 真因（到底哪个码、服务端原文说什么）全被吞掉，无从定因。
    case loginExpired(String)
    /// client_token 换证失败（多半是存着的 ticket 已被服务端作废）。
    case tokenExchangeFailed(String)
    /// v34（ITEM 4）：err 28001003 access_token 无效——可恢复错误：
    /// platform() 捕获后作废内存里的 client_token、重新换证并重试
    /// 一次；重试仍中才转 loginExpired。此前该码不被识别、直接落
    /// 泛化 .server：不刷新、不重试、不置过期标记，播放取址当场死、
    /// 首页收藏被吞成 0（真机实证）。
    case accessTokenInvalid(Int64)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .loginExpired(let detail):
            return detail.isEmpty
                ? "汽水音乐登录失效，请重新登录"
                : "汽水音乐登录失效，请重新登录（\(detail)）"
        case .tokenExchangeFailed(let detail):
            return "汽水登录已过期，请重新扫码（换证失败：\(detail)）"
        case .accessTokenInvalid(let code): return "汽水音乐访问令牌无效或过期（\(code)）"
        case .server(let message): return message
        }
    }
}

/// v86：汽水网页登录收割的会话候选——一枚带域名的
/// sessionid / sessionid_ss。旧收割把 cookie 按名扁平进
/// 字典（跨域同名只剩一枚、可能存错域那枚），原生拉回
/// 106 字节空信封（v85 设备定界）；候选制按 (domain,
/// name, value) 全量留存、逐个试到真数据为止。meProfile
/// = 登录验证时 /luna/pc/me 是否见到真档案（随候选落盘，
/// 原生拉探针据此标「·me有档」）。
struct QishuiSessionCandidate: Codable, Equatable {
    var domain: String
    var name: String
    var value: String
    var meProfile: Bool = false
}

/// v88：网页登录验证逐发记录——候选身份（域名 / 名 /
/// 值长，绝不记值本体）、头形状、主机、HTTP、字节数、
/// 顶层键、判读、时刻。逐发落盘（qishui.weblogin.
/// lastAttempts），登录页诊断小字照此渲染；回包原文
/// 另存 lastMeRaw（见 QishuiClient 的 v88 诊断段）。
struct QishuiMeAttemptRecord: Codable, Equatable {
    var domain: String
    var name: String
    var valueLength: Int
    var shape: String
    var host: String
    var httpStatus: Int
    var byteCount: Int
    var topKeys: [String]
    var verdict: String
    var at: String
}

/// 汽水 vault record（安卓落盘 JSON 的同名字段）：
/// {device, key, ticket, ts(=服务端 ts_sign), cert, uid, nickname}。
struct QishuiRecord {
    var device: String
    var key: String
    var ticket: String
    var tsSign: String
    var cert: String
    var uid: String
    var nickname: String

    init(session: MusicSession) {
        device = session.qishuiDevice ?? ""
        key = session.qishuiGuardKey ?? ""
        ticket = session.qishuiTicket ?? ""
        tsSign = session.qishuiTsSign ?? ""
        cert = session.qishuiCert ?? ""
        uid = session.qishuiUid ?? session.accountID
        nickname = session.displayName ?? ""
    }

    init(device: String, key: String, ticket: String, tsSign: String,
         cert: String, uid: String, nickname: String) {
        self.device = device
        self.key = key
        self.ticket = ticket
        self.tsSign = tsSign
        self.cert = cert
        self.uid = uid
        self.nickname = nickname
    }

    var isUsable: Bool {
        !ticket.isEmpty && !key.isEmpty && !cert.isEmpty
    }

    func makeSession() -> MusicSession {
        MusicSession(
            source: .qishui,
            accountID: uid,
            server: nil,
            provider: nil,
            revision: 0,
            credential: ticket,
            expiresAt: nil,
            displayName: nickname.isEmpty ? nil : nickname,
            qishuiUid: uid,
            qishuiTicket: ticket,
            qishuiGuardKey: key,
            qishuiCert: cert,
            qishuiTsSign: tsSign,
            qishuiDevice: device
        )
    }
}

// MARK: - 汽水客户端（换证 / 平台信封 / guard 签名 / 登录链 / 数据面）

final class QishuiClient: ObservableObject {
    static let shared = QishuiClient()

    // 仅供用户主动导出。记录计数、曲目短哈希与结果，不包含会话或原始回包。
    private var favoriteReadReport = "尚未读取收藏"
    private var favoriteWriteReport = "尚未操作收藏"
    private var favoriteDetailReport = ""
    private var playbackRouteReport = "尚未尝试播放"

    var favoriteDiagnosticReport: String {
        """
        汽水诊断 · v126
        导出时间 \(Date().ISO8601Format())

        \(favoriteReadReport)

        \(favoriteWriteReport)

        \(playbackRouteReport)
        """
    }


    /// v28（审计风险 3）：存着的 ticket 换 client_token 失败、或服务端回
    /// 登录失效码时置位——设置页汽水行与首页诊断据此明示
    /// 「登录已过期，请重新扫码」，绝不静默失败。登录成功清零。
    @Published private(set) var ticketExpired = false
    /// v30（B 审计④）：最近一次歌单拉取（accountPlaylists / playlistSongs）
    /// 失败的错误原文（含 HTTP 状态 + 服务端 message 摘要）。调用方拉空时
    /// 据此把原因显示到界面，不再只剩一句「拉取失败」。
    private(set) var lastPlaylistError: String?
    /// v39（ITEM S1）：最近一次「我喜欢」拉取的原始回话探针——只记
    /// 键名与计数（uid 只记有/空），不记任何 token/uid 值。静态对照
    /// 两轮（v30/v38）已对齐安卓、设备仍拉 0，靠这条探针进首页
    /// 诊断行拿原始回话定因（见 V39-NOTES S1 的判读表）。
    private(set) var lastCollectionProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastCollectionProbe,
                forKey: Self.lastCollectionProbeDefaultsKey)
        }
    }
    /// v96：PC 码型探针结论（probePcQrCodeType 写；设置页汽水
    /// 区就地显示）。与收藏探针同规矩：didSet 落盘、init 读回，
    /// 重启不丢——用户点完切走核对回来还能看到判读行。
    @Published private(set) var lastPcCodeProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastPcCodeProbe,
                forKey: Self.lastPcCodeProbeDefaultsKey)
        }
    }
    /// v42 探针前缀（请求事实部分，likedSongs 拼接用；
    /// 存储属性必须在类主体声明，不能放扩展）。
    private var collectionProbePrefix: String = ""
    /// v51：喜欢歌单详情响应里服务端自报的曲目数与更新时间
    /// （likedPlaylistSongs 首页抓、likedSongs 拼探针用）：
    /// 自报与实拉不一致 = 服务端生成滞后；自报与实拉一致
    /// 而与官方 App 不一致 = 缺的歌不在歌单系统里。
    private var playlistSelfCount: Int?
    private var playlistSelfUpdated: String?
    /// v63（任务一）：喜欢歌单详情首页响应里服务端自报计数
    /// 的全量转储——playlist 的 base_info / stats /
    /// resource_cnt 与详情顶层、playlist 顶层的数值型键逐个
    /// 「k=v」记下（整段截 120 字）。v51 起的自报只认一张候
    /// 选键表、首中即停（track_count 类），真实计数字段名若
    /// 不在表里就整段缺席；本转储不认表、见数值就记，官方
    /// 8 首与详情 7 条之间到底哪边在撒谎，看自报总数定论。
    private var playlistSelfCountDump: String = ""
    /// v63（任务一）：喜欢详情逐页转储——每页一段「页N[数
    /// M 标题…]」（实体数 + 本页解析出曲目的前 5 标题各截
    /// 6 字），has_more 说谎（假却给了游标、实际翻到后页）
    /// 时段尾注「has假但有页2」。likedPlaylistSongs 写、
    /// likedSongs 拼（口径同 playlistPageProbe：主单/胜出
    /// 者为准，快照恢复覆盖候选与并集调用的值）。
    private var playlistPagesDetail: String = ""
    /// v52：喜欢歌单详情首页响应里的 ID 全集数组（track_ids
    /// 类，likedPlaylistSongs 首页抓）：不可用曲目会被服务端
    /// 从 media_entities 里剔除但 ID 常留在全集里——ID 集与
    /// 实拉 tracks 对差即可定位「歌在册、条目被剔」型缺歌。
    /// playlistIDCompleted = 对差后经 /media/mget/ 补回的数。
    private var playlistTrackIDs: [String] = []
    private var playlistIDCompleted: Int = 0
    /// v57：ID 全集的来源（容器.键名，泛扫命中带「(泛扫)」）
    /// ——探针 ID 集段以「@来源」拼出，抓到/抓错都可判读。
    private var playlistTrackIDSource: String = ""
    /// v53：喜欢歌单详情首页响应的顶层键名清单（只键名、
    /// likedPlaylistSongs 首页抓）：v52 的自报/ID集/列表报
    /// 三段探针全军覆没（计数字段与 ID 数组都没认出），先
    /// 把真实字段名打出来，下一版按名对症。
    private var playlistDetailKeys: String = ""
    /// v54：喜欢歌单详情的页级探针（页数 / 每页原始条数 /
    /// has_more 末值 / 停因，likedPlaylistSongs 写、likedSongs
    /// 拼）：v53 的逐页中间探针会被最终拼装覆盖，设备只看
    /// 得到总数，翻页过程（拉了几页、为何停）无从判读。
    private var playlistPageProbe: String = ""
    /// v56：/me/collection/mixed/ 响应形状探针（data 层顶层
    /// 键名 + total/count 类字段原值，likedSongs 每轮第一发
    /// 首页抓一次）——收藏集恒 0 到底是真 0 还是解析丢了，
    /// 靠它一锤定音。mixedShapeCaptured 为本轮已抓标记。
    private var lastMixedShapeProbe: String = ""
    private var mixedShapeCaptured = false
    /// v59（任务五）：喜欢歌单详情第一页第一条条目的
    /// create_time 原始形态（类型名 + 值前 20 字符，只记形
    /// 态）——v58 提取全灭（覆盖率 0/5），靠它定 create_time
    /// 到底是微秒/小数秒/ISO 哪种形状，对症修提取。
    private var firstEntryCreateTimeForm: String = ""
    /// v60（任务二）：喜欢详情首条条目的 create_time 递归键
    /// 路径清单（深度 ≤3、逗号连接、截断）与主路径命中统计
    /// ——v59 设备实证顶层无 create_time（首条ct[无]）、提取
    /// 仍 0/7，本版把嵌套层级摊开定真实路径。likedSongs 每
    /// 轮重置、likedPlaylistSongs 写、likedSongs 拼进探针。
    private var firstEntryCreateTimePaths: String = ""
    private var createTimePathHitNote: String = ""
    /// v62（任务三）：最近一次 likedPlaylistSongs 调用里
    /// 「任意条目侧路径有 create_time」的条目数 / 总条目数
    /// ——v60 的主路径命中只认首条定标的那一条路径，首条
    /// 无 ct 时（设备实证「ct径:无」）整轮计数无从谈起；
    /// 本计数逐条递归扫（深度 ≤3、实体层不算），likedSongs
    /// 把本轮参与并集的各次调用累加成「ct命中 a/N」。
    private var lastDetailCtAnyHits: Int = 0
    private var lastDetailCtAnyTotal: Int = 0
    /// v60（任务三）：喜欢歌单原始解析（去重前）中同 track
    /// id 出现 ≥2 次的首个曲目标题（截断）——判「少一首」
    /// 是否被重复条目顶替。likedPlaylistSongs 每轮写。
    private var playlistDuplicateTitle: String = ""
    /// v61（任务三）：喜欢详情逐条转储——原始 media_entities
    /// 总数 vs 解析成功数 + 已接受条目的 media/type 类字段
    /// 值序列 + 未接受条目（前 3 条）的顶层键名与疑似 id/
    /// 标题。官方 8 首聚合只拉到 7 首、名单点名独缺《遇
    /// 见》：它到底是被解析拒了、还是原始响应根本没下发，
    /// 靠本探针一屏定论。likedPlaylistSongs 写、likedSongs
    /// 拼进探针（口径同 playlistPageProbe：多次调用以最后
    /// 一次为准）。
    private var playlistEntryDump: String = ""
    /// v43（ITEM W1）：最近一次取消收藏实际发了什么（只记发数与
    /// 第二发的 key 类型，不记任何 id 值）。由 setCollected 写、
    /// MusicSourceAPI.qishuiLikedSongs 读后清空并拼进首页诊断行，
    /// 下张设备截图即可核对取消的发法。
    /// v64（汽水附记）：扩为收/取消都记——每发回包摘要（err 类
    /// 键值 + 顶层键名）+ 实际发数与各类 id 发法 + 取消后的写后
    /// 复查结论（已变/未变/未知），仍不记任何 id 原值。
    var lastUncollectProbe: String = "" {
        didSet {
            UserDefaults.standard.set(
                lastUncollectProbe,
                forKey: Self.lastUncollectProbeDefaultsKey)
        }
    }
    /// v69（任务一）：底层 http() 在回包正文 JSON 解析失败
    /// （抛「汽水音乐数据格式有误」）时留下的原始回包摘要
    /// （HTTP 状态 + 正文字节数 + 正文前段，见 rawPeek-
    /// Summary）。只写不清：取消接力每发前自行清零、抛错
    /// 后立即取走拼进该发探针。静态暂存，不影响任何解析
    /// 与判错逻辑。
    static var lastRawPeek: String = ""
    /// v101：nativeGET 最近一发回包的原文摘录（前 600
    /// 字 + 顶层键，见 rawExcerptText）。nativeGET 只
    /// 写、search(keyword:) 入口按次清零：搜索解析失
    /// 败 / 0 结果时取走附进错误文案。静态暂存，不影
    /// 响任何解析与判读。
    static var lastNativeRawExcerpt: String = ""
    /// v70（任务一）：最近一次选中的「我喜欢」歌单 id 原值
    /// （likedSongs / likedFingerprint / verifyUncollectGone
    /// 选单成功时写，完整值不截断）。取消接力 v5 的歌单路
    /// 删除发要带 playlist_id——开放面没有收藏删除口，歌
    /// 单路是最后候选。从未成功选单时为空串。
    var lastLikedPlaylistID: String = ""
    /// v66（任务二）：喜欢歌单详情第一条 media_entity 的 id 空间
    /// 转储——全部顶层键名 + 一切名字含 id 的字段（顶层与嵌套
    /// 一层）的值摘要（只记尾 4 位/类型，不记全值）。定版一首
    /// 歌在歌单上下文里到底有几种 id、取消该用哪个。likedPlay-
    /// listSongs 首页写、likedSongs 拼「条目键[…]」（并集快照
    /// 口径同 playlistEntryDump：主单为准）。
    private var firstEntryIDSpace: String = ""
    /// v66（任务四）：收藏集（/me/collection/mixed/）首页第一条
    /// 条目的顶层键名清单（只键名）——收藏记录自身的 id 若藏
    /// 在收藏集条目里，看键名即可定字段。collectedSongsVariant
    /// 首页随 v56 形状抓取同轮写一次、likedSongs 拼探针尾段
    /// 「收藏集条[…]」，只读不解析不发布。
    private var lastMixedEntryKeys: String = ""
    /// guard 自检结论（首次登录时跑一次，登录页诊断区显示）。
    @Published private(set) var guardSelfCheckResult: String?

    private let urlSession: URLSession
    /// client_token 只存内存（安卓 accessToken 同规矩），不落盘。
    private var clientToken: String = ""
    private var selfCheckDone = false

    private static let userAgent = "LunaOpenSDK/1.0.10"
    private static let platformBase = "https://open.douyin.com/api/luna/v1/platform"
    private static let tokenBase = "https://open.qishui.com/api/luna/v1/platform"

    /// v36（ITEM P3）：与 MusicSourceAPI 同款的专用会话——.shared
    /// 的 resource 超时是 7 天，汽水搜索是多页串行（≤3 页）+ 换证
    /// + 28001003 整段重试，每发只有 URLRequest 的 20 秒空闲超时
    /// 兜底，整链合法时长可达数分钟且无总闸。专用配置给每发请求
    /// 加 30 秒总时长硬顶。
    static let apiSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// v71：探针落盘键——探针原本只存内存，进程重启即丢账
    /// （v70 实测：点完取消切去官方 App 核对、进程被回收，
    /// 回来页脚已无「上次取消」行）。两探针的 didSet 每次
    /// 赋值同步写 UserDefaults、init 时读回一次；赋值点与
    /// 读取点行为不变，空串赋值同样落盘。
    private static let lastCollectionProbeDefaultsKey =
        "juhe.qishui.lastCollectionProbe"
    private static let lastUncollectProbeDefaultsKey =
        "juhe.qishui.lastUncollectProbe"
    private static let lastPcCodeProbeDefaultsKey =
        "juhe.qishui.lastPcCodeProbe"

    init(urlSession: URLSession = QishuiClient.apiSession) {
        self.urlSession = urlSession
        // v71：探针读回（只在初始化时读一次，不覆盖运行期
        // 新值；init 内赋值不触发 didSet，不会反写落盘值）。
        lastCollectionProbe = UserDefaults.standard.string(
            forKey: Self.lastCollectionProbeDefaultsKey) ?? ""
        lastUncollectProbe = UserDefaults.standard.string(
            forKey: Self.lastUncollectProbeDefaultsKey) ?? ""
        lastPcCodeProbe = UserDefaults.standard.string(
            forKey: Self.lastPcCodeProbeDefaultsKey) ?? ""
        // v72：原生登录状态初值 = Keychain 里有无 passport
        // Cookie（init 内直写存储属性，不经发布通道）。
        passportLoggedIn = Self.loadPassportCookie() != nil
        // v86：昵称初值从存储读回（无值即 nil，设置行退
        // 「已登录」，补拉走 refreshPassportProfileIfNeeded）。
        passportNickname = UserDefaults.standard.string(
            forKey: Self.passportNicknameDefaultsKey)
        // v87：原生登录即汽水唯一登录——存量设备只有
        // passport Cookie、SessionStore 无会话时补一枚标
        // 记会话，让既有以 session(for:.qishui) 为闸的装
        // 配（推荐装配等）认得原生登录态（见
        // syncNativeSessionMarker）。
        if passportLoggedIn {
            Self.syncNativeSessionMarker(nickname: passportNickname)
        }
    }

    // MARK: 设备串（record.device；无则生成并持久化，安卓同语义）

    private static let deviceDefaultsKey = "qishui.device"

    var deviceID: String {
        if let stored = UserDefaults.standard.string(forKey: Self.deviceDefaultsKey),
           !stored.isEmpty {
            return stored
        }
        // 安卓：record 里没有 device 时现造 "1" + 18 位随机数字，随 record 落盘。
        let digits = (0..<18).map { _ in String(Int.random(in: 0...9)) }.joined()
        let device = "1" + digits
        UserDefaults.standard.set(device, forKey: Self.deviceDefaultsKey)
        return device
    }

    // MARK: - v72 passport 原生登录（独立于开放面 OAuth；配方照 ly-music-source）

    /// passport 会话 Cookie 的 Keychain 坐标：新 service、
    /// 新 account，与开放面 record 的 SessionStore 项完全
    /// 分开——原生登录的存/退一概不碰开放面登录态。
    private static let passportCookieService =
        "com.example.juhemusic.ios.qishui-passport"
    private static let passportCookieAccount = "qishuiPassportCookie"
    private static let passportDeviceDefaultsKey = "qishui.passport.device"
    /// v84：passport Cookie 的 UserDefaults 备份键——重签
    /// 重装后 Keychain 项可能读不到（访问组丢失），故存时
    /// 同值双写一份到此键，load 时 Keychain 读空才回落
    /// 读它；内容与 Keychain 完全同值。
    private static let passportCookieDefaultsKey =
        "qishui.passport.cookieBackup"
    /// passport 会话判据键（任一非空即算登录成功，照 ly
    /// http.js 的 SESSION_COOKIE_KEYS）。
    private static let passportSessionKeys =
        ["sessionid", "sessionid_ss", "sid_tt", "sid_guard"]

    // MARK: v86 候选制存储（候选表 + 胜者，UserDefaults）

    private static let sessionCandidatesDefaultsKey =
        "qishui.passport.sessionCandidates"
    private static let sessionWinnerDefaultsKey =
        "qishui.passport.sessionWinner"
    /// v93：集合端点 PC 形状优先记——PC 轮转拉通后
    /// 落盘，之后每轮同步先跑 PC 轮转、Web 轮转只作
    /// 兜底（见 nativeLikedSongs(candidates:)）。
    private static let pcAppPreferredDefaultsKey =
        "qishui.collection.pcAppPreferred"

    static var pcAppPreferred: Bool {
        get {
            UserDefaults.standard.bool(
                forKey: pcAppPreferredDefaultsKey)
        }
        set {
            UserDefaults.standard.set(
                newValue, forKey: pcAppPreferredDefaultsKey)
        }
    }
    /// v97：Mineradio 安卓版 Web 呈现拉通记——安卓形
    /// （裸 sessionid + 四 web 参数 + Electron UA、
    /// api5-lq 先行，见 mineradioAndroidLikedSongs）
    /// 一旦成集即落盘；写路（nativeAddRequest /
    /// nativeDeleteRequest）见此记改走同呈现（裸
    /// sessionid 一枚，不用胜者形状头）。
    private static let mineradioWebPreferredDefaultsKey =
        "qishui.collection.mineradioWebPreferred"

    /// v105：网页轮转短探针（指纹对账）与上轮仓内
    /// cookie 名字清单的持久键（见 V105-NOTES）。
    private static let webRotationProbeDefaultsKey =
        "qishui.web.rotationProbe"
    private static let webStoreNamesDefaultsKey =
        "qishui.web.storeNames"
    private static let webWinnerSourceDefaultsKey =
        "qishui.web.winnerSource"
    /// v109：网页登录整罐（现登现收）独立存键——与
    /// passport 罐、网页候选表分开存、互不覆盖；探针
    /// 行（网罐名 + 网罐指）另存一键（见 V109-NOTES）。
    private static let webFullJarDefaultsKey =
        "qishui.web.fullJar"
    private static let webFullJarProbeDefaultsKey =
        "qishui.web.fullJarProbe"
    /// v112：网页登录候选表（带域名）独立存键——与
    /// passport 候选表（qishui.passport.sessionCand-
    /// idates）分开存、互不覆盖；网页通道「裸发」的
    /// 候选来源（见 V112-NOTES）。
    private static let webSessionCandidatesDefaultsKey =
        "qishui.web.sessionCandidates"

    static var mineradioWebPreferred: Bool {
        get {
            UserDefaults.standard.bool(
                forKey: mineradioWebPreferredDefaultsKey)
        }
        set {
            UserDefaults.standard.set(
                newValue, forKey: mineradioWebPreferredDefaultsKey)
        }
    }

    /// v99：auth-v6 扫码会话罐优先记——adoptAuthV6-
    /// PassportCookie 落盘时置真；原生拉见此记且存量
    /// 罐在场时，先以罐摘裸 sessionid 跑「罐·安卓形」
    /// 「罐·PC」两发（passport 罐此前从未以这两形拉
    /// 过），再落既有轮转兜底（见 V99-NOTES）。
    private static let authV6JarPreferredDefaultsKey =
        "qishui.authv6.jarPreferred"

    static var authV6JarPreferred: Bool {
        get {
            UserDefaults.standard.bool(
                forKey: authV6JarPreferredDefaultsKey)
        }
        set {
            UserDefaults.standard.set(
                newValue, forKey: authV6JarPreferredDefaultsKey)
        }
    }
    /// v86（汽水合并一行）：原生档案昵称存储键——设置页
    /// 合并行显示它（无则退「已登录」）。
    private static let passportNicknameDefaultsKey =
        "qishui.passport.nickname"

    static func candidateID(_ candidate: QishuiSessionCandidate)
        -> String {
        "\(candidate.domain)|\(candidate.name)"
    }

    static func loadSessionCandidates()
        -> [QishuiSessionCandidate] {
        guard let data = UserDefaults.standard.data(
                forKey: sessionCandidatesDefaultsKey),
              let decoded = try? JSONDecoder().decode(
                [QishuiSessionCandidate].self, from: data)
        else { return [] }
        return decoded
    }

    static func saveSessionCandidates(
        _ candidates: [QishuiSessionCandidate]
    ) {
        if let data = try? JSONEncoder().encode(candidates) {
            UserDefaults.standard.set(
                data, forKey: sessionCandidatesDefaultsKey)
        }
    }

    static var sessionWinnerID: String? {
        get {
            UserDefaults.standard.string(
                forKey: sessionWinnerDefaultsKey)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(
                    newValue, forKey: sessionWinnerDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: sessionWinnerDefaultsKey)
            }
        }
    }

    /// v88：胜者头形状（"S1" / "S2" / "S3"）——网页登
    /// 录验证胜出那一发的头形状；原生面取头
    /// （nativeWinningCookieHeader）按它复刻同一形状。
    /// nil = 未知（按 S1 旧口径）。
    private static let sessionWinnerShapeDefaultsKey =
        "qishui.passport.sessionWinnerShape"

    static var sessionWinnerShape: String? {
        get {
            UserDefaults.standard.string(
                forKey: sessionWinnerShapeDefaultsKey)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(
                    newValue,
                    forKey: sessionWinnerShapeDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: sessionWinnerShapeDefaultsKey)
            }
        }
    }

    /// 同域 sessionid_ss 取值（S2 头拼装用）：候选本人
    /// 就是 sessionid_ss 时用本人值，否则同域名下首枚
    /// 非空 sessionid_ss 候选；无则 nil（该候选不试
    /// S2）。
    static func sessionSSValue(
        for candidate: QishuiSessionCandidate,
        in all: [QishuiSessionCandidate]
    ) -> String? {
        if candidate.name == "sessionid_ss",
           !candidate.value.isEmpty {
            return candidate.value
        }
        return all.first {
            $0.name == "sessionid_ss"
                && $0.domain == candidate.domain
                && !$0.value.isEmpty
        }?.value
    }

    // MARK: v88 网页登录验证诊断（逐发落盘，登录页读）

    private static let webLoginAttemptsDefaultsKey =
        "qishui.weblogin.lastAttempts"
    private static let webLoginRawDefaultsKey =
        "qishui.weblogin.lastMeRaw"
    private static let webLoginRawMetaDefaultsKey =
        "qishui.weblogin.lastMeRawMeta"
    private static let webLoginCensusDefaultsKey =
        "qishui.weblogin.cookieCensus"

    static func persistWebLoginAttempts(
        _ records: [QishuiMeAttemptRecord]
    ) {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(
                data, forKey: webLoginAttemptsDefaultsKey)
        }
    }

    static func loadWebLoginAttempts()
        -> [QishuiMeAttemptRecord] {
        guard let data = UserDefaults.standard.data(
                forKey: webLoginAttemptsDefaultsKey),
              let decoded = try? JSONDecoder().decode(
                [QishuiMeAttemptRecord].self, from: data)
        else { return [] }
        return decoded
    }

    /// 登录页诊断小字逐发行：时刻 候选域/名 len值长
    /// 形状 主机 HTTP 字节 键[顶层键] 判读。
    /// v90：最新在前（落盘记录仍是时序正序、只改显示
    /// 序）——v89 设备实证逐发行被排在普查长文之下、
    /// 滑不到底等于没记。
    static func webLoginAttemptLines() -> [String] {
        loadWebLoginAttempts().reversed().map { record in
            let http = record.httpStatus >= 0
                ? "\(record.httpStatus)" : "—"
            return "\(record.at) \(record.domain)/"
                + "\(record.name) len\(record.valueLength)"
                + " \(record.shape) \(record.host)"
                + " HTTP\(http) \(record.byteCount)B"
                + " 键[\(record.topKeys.joined(separator: ","))]"
                + " \(record.verdict)"
        }
    }

    /// 收割普查落盘（域名 → cookie 名数组，JSON；只记
    /// 名与域、绝不记值）。登录页在每次验证前调用。
    static func saveWebLoginCensus(
        _ census: [String: [String]]
    ) {
        if let data = try? JSONEncoder().encode(census) {
            UserDefaults.standard.set(
                data, forKey: webLoginCensusDefaultsKey)
        }
    }

    /// 普查摘要一行（域名 → [名,…]，域名序）。
    /// v90：每域只列前 12 个名、余数记「+N」（落盘原件
    /// 不动）——v89 设备 .douyin.com 一域近 40 个名把
    /// 诊断块撑爆、逐发判读被埋。
    static func webLoginCensusSummary() -> String? {
        guard let data = UserDefaults.standard.data(
                forKey: webLoginCensusDefaultsKey),
              let census = try? JSONDecoder().decode(
                [String: [String]].self, from: data),
              !census.isEmpty else { return nil }
        let parts = census.keys.sorted().map { domain in
            let names = census[domain, default: []]
            var text = names.prefix(12).joined(separator: ",")
            if names.count > 12 {
                text += ",+\(names.count - 12)"
            }
            return "\(domain)→[" + text + "]"
        }
        return "普查 " + parts.joined(separator: " ")
    }

    /// 诊断时刻格式（逐发行用 HH:mm:ss；原包元信息用
    /// 全日期）。
    static func webLoginTimeText(
        _ date: Date, full: Bool = false
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = full
            ? "yyyy-MM-dd HH:mm:ss" : "HH:mm:ss"
        return formatter.string(from: date)
    }

    /// 候选域名优先级：music.douyin.com 本尊先，douyin.com
    /// 家族次之，qishui.com 再次，其余垫底（登录弹窗跨
    /// music.douyin.com / douyin 系域名，sessionid 以本尊
    /// 域签发的为准）。
    static func sessionDomainPriority(_ domain: String) -> Int {
        let lowered = domain.lowercased()
        let bare = lowered.hasPrefix(".")
            ? String(lowered.dropFirst()) : lowered
        if bare == "music.douyin.com" { return 0 }
        if bare == "douyin.com"
            || bare.hasSuffix(".douyin.com") { return 1 }
        if bare == "qishui.com"
            || bare.hasSuffix(".qishui.com") { return 2 }
        return 3
    }

    /// 候选定序：去重（domain+name+value）与空值剔除后，
    /// 胜者（上轮胜出者）置顶，其余按域名优先级、同级
    /// 保收割原序。
    static func orderedSessionCandidates(
        _ candidates: [QishuiSessionCandidate]
    ) -> [QishuiSessionCandidate] {
        var seen: Set<String> = []
        var unique: [QishuiSessionCandidate] = []
        for candidate in candidates {
            guard !candidate.value.isEmpty else { continue }
            let key = candidateID(candidate)
                + "|" + candidate.value
            if seen.insert(key).inserted {
                unique.append(candidate)
            }
        }
        // v92：胜者 meProfile 兜底补标——验证胜出时已随
        // 候选表落盘，但表若被旧版写过、标记丢失，定序
        // 这里按 sessionWinnerID 再补一次：胜者置顶且
        // meProfile 为真，原生拉探针的「·me有档」才名
        // 副其实（v91 设备：探针收口候选无此标记）。
        if let winnerID = sessionWinnerID {
            for idx in unique.indices
            where candidateID(unique[idx]) == winnerID {
                unique[idx].meProfile = true
            }
        }
        let winner = sessionWinnerID
        return unique.enumerated().sorted { a, b in
            let aWin = winner != nil
                && candidateID(a.element) == winner
            let bWin = winner != nil
                && candidateID(b.element) == winner
            if aWin != bWin { return aWin }
            let aPri = sessionDomainPriority(a.element.domain)
            let bPri = sessionDomainPriority(b.element.domain)
            if aPri != bPri { return aPri < bPri }
            return a.offset < b.offset
        }.map { $0.element }
    }

    /// 设置页汽水原生登录行据此显示状态（init 按 Keychain
    /// 有无 Cookie 定初值，登录成功/退出时同步更新）。
    @Published private(set) var passportLoggedIn: Bool = false

    /// v86（汽水合并一行）：原生档案昵称（/luna/pc/me 的
    /// nickname），设置页合并行优先显示它；init 从存储
    /// 读回，登录验证通过时随档案一并落盘，老会话缺失时
    /// 由 refreshPassportProfileIfNeeded 补拉一次。
    @Published private(set) var passportNickname: String?

    /// 本次登录流程的 Cookie 罐（取码响应起收，逐轮合并；
    /// 手动收 Set-Cookie，不依赖系统罐）。
    private var passportJar: [String: String] = [:]
    /// 本次登录流程的 X-Tt-Passport-Trace-Id（取码时生成
    /// 一次，整轮复用）。
    private var passportTraceID: String = ""

    /// v73：原生拉最近一轮的探针段（原生拉[…]）——粘性：
    /// 只在真发过原生拉时更新；likedSongs 组装页脚探针时
    /// 拼进 lastCollectionProbe 尾，随其 didSet 一起落盘。
    private var nativeFetchProbeSegment = ""

    /// v93：原生拉逐发轨迹——每一发一段紧凑记录（候
    /// 选域·形（网/PC)·主机短名：判读/字节），按发序
    /// 累积，recordFetchAttempt 每发后即发布进
    /// nativeFetchProbeSegment（粘性落盘口径不变）。
    /// v92 的探针只留最后一发的段、全轮试了哪些候
    /// 选/形状无从定界，靠这条轨迹补齐。
    private var fetchAttemptTrail: [String] = []

    /// v105：网页轮转逐源判读账（源名 → verdict，与
    /// 轨迹段同口径）——recordWebAttempt 记段时同步
    /// 存入，轮转结束组装持久短探针（指纹对账）。
    /// nativeLikedSongs 每轮开始时重置。
    private var webSourceVerdicts: [String: String] = [:]
    /// v112：裸发逐候选探针段（「裸指[fp]:判读」，
    /// 发射序）——writeWebRotationProbe 组装时拼在
    /// 「网页轨」之后、网罐段之前（轮转次序同）；
    /// nativeLikedSongs 每轮重置（见 V112-NOTES）。
    private var webBareProbeSegments: [String] = []

    /// v81：原生拉探针段幂等拼尾——段为空、或
    /// lastCollectionProbe 已含该段时不重复拼。
    /// likedSongs 每条出口（原生成功 / 开放面成功 /
    /// 无喜欢单抛出 / accountPlaylists 等抛出）都经此
    /// 收口，保证该段恰好出现一次（v79 设备现场：
    /// accountPlaylists 先抛错时旧三处拼点都到不了，
    /// 原生拉失败原因被吞）。
    private func appendNativeFetchProbeSegmentOnce() {
        if !nativeFetchProbeSegment.isEmpty,
           !lastCollectionProbe.contains(nativeFetchProbeSegment) {
            lastCollectionProbe += " \(nativeFetchProbeSegment)"
        }
        // v105：网页轮转短探针（持久、短串，见
        // V105-NOTES）同口径拼尾——它在轨迹
        // cappedTrailText 的 380 字上限之外，不会
        // 被省略吃掉；本轮没跑网页轮转时拼的是上轮
        // 落盘值（与 nativeFetchProbeSegment 的存量
        // 口径一致）。
        if let rotation = UserDefaults.standard.string(
            forKey: Self.webRotationProbeDefaultsKey),
           !rotation.isEmpty,
           !lastCollectionProbe.contains(rotation) {
            lastCollectionProbe += " \(rotation)"
        }
    }

    /// 轨迹段的候选域短名（去前导点、小写，与
    /// probeWithCandidate 同口径）；旧罐路无候选记
    /// 「罐」。
    private static func trailDomainText(
        _ candidate: QishuiSessionCandidate?
    ) -> String {
        guard let candidate else { return "罐" }
        var domain = candidate.domain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        return domain
    }

    /// 主机短名：api5-lq 记 lq、api 记 api。
    private static func trailHostText(
        _ host: String?
    ) -> String {
        guard let host else { return "?" }
        return host.contains("api5-lq") ? "lq" : "api"
    }

    /// v93：逐发记段 + 发布——段式「域·形·主机：判
    /// 读/字节」（判读 空 / 回N / 码X），全轨迹以
    /// 「原生拉[…]」包裹与旧格式同壳。总长上限约
    /// 380 字：超限时保首段与末段，中间自最旧起丢
    /// 弃并以「…」占位（见 cappedTrailText）。
    /// v101：可选 raw（回包原文摘录，见 rawExcerpt-
    /// Text）——非 nil 时段尾附「〔原文:…〕」，默认
    /// nil 不影响既有调用点。
    private func recordFetchAttempt(
        domain: String, shape: String, host: String?,
        verdict: String, bytes: Int,
        raw: String? = nil
    ) {
        var segment =
            "\(domain)·\(shape)·\(Self.trailHostText(host))"
            + ":\(verdict)/\(bytes)"
        if let raw {
            segment += "〔原文:\(raw)〕"
        }
        fetchAttemptTrail.append(segment)
        nativeFetchProbeSegment =
            "原生拉[\(Self.cappedTrailText(fetchAttemptTrail))]"
    }

    /// v104：轨迹纯注记段（非一发请求，如 WebView 仓内
    /// cookie 名字清单）——与 recordFetchAttempt 同发布
    /// 口径（追加后重发 nativeFetchProbeSegment），不
    /// 拼「域·形·主机:判读/字节」段式，原文照记。
    private func recordTrailNote(_ note: String) {
        fetchAttemptTrail.append(note)
        nativeFetchProbeSegment =
            "原生拉[\(Self.cappedTrailText(fetchAttemptTrail))]"
    }

    /// v105：会话值指纹（只进探针，绝不记原值、绝不
    /// 进任何请求）——SHA-256 前 4 个十六进制 + 「·」
    /// + 值长度，`s=3f9a·32` 式；无值记「-」。
    private static func sessionFingerprint(
        _ value: String?
    ) -> String {
        guard let value, !value.isEmpty else { return "-" }
        let hex = SHA256.hex(of: value)
        return "s=\(hex.prefix(4))·\(value.count)"
    }

    /// v105：仓内 sessionid 指纹——同名多枚且值不同
    /// 时各值指纹排序后以「+」连接（多枚并存本身就
    /// 是混串证据）；无值记「-」。
    private static func storeSessionFingerprint(
        _ values: [String]
    ) -> String {
        let distinct = Set(values.filter { !$0.isEmpty })
        guard !distinct.isEmpty else { return "-" }
        return distinct
            .map { Self.sessionFingerprint($0) }
            .sorted().joined(separator: "+")
    }

    /// v105：网页通道一发的记段口——与 recordFetch-
    /// Attempt 同段式同发布口径，另把 verdict 存进
    /// webSourceVerdicts[源名] 供轮转结束组装短探针。
    private func recordWebAttempt(
        shape: String, host: String?,
        verdict: String, bytes: Int,
        raw: String? = nil
    ) {
        webSourceVerdicts[shape] = verdict
        recordFetchAttempt(
            domain: "网页", shape: shape, host: host,
            verdict: verdict, bytes: bytes, raw: raw)
    }

    /// v105：网页轮转短探针组装落盘（UserDefaults
    /// `qishui.web.rotationProbe`，覆盖写、短串）——
    /// 三源指纹 + 各源本轮判读（未打的源不拼判读）。
    /// 本轮一源未打（无凭证上下文）时不写，免把上轮
    /// 对账值冲成全「-」。
    private func writeWebRotationProbe(
        jarFP: String, netFP: String, storeFP: String,
        fullJarFP: String = "-"
    ) {
        guard !webSourceVerdicts.isEmpty else { return }
        var text = "网页轨"
        // v112：裸发段紧随其后（轮转次序同：裸发先于
        // 网罐两发）——逐候选一段「裸指[fp]:判读」，
        // 见 webBareProbeSegments。
        for segment in webBareProbeSegments {
            text += " " + segment
        }
        // v109：网罐段居首（轮转次序同：网罐两发先于
        // 既有源）——指纹在场才拼段，打过的两发各缀
        // 判读（见 V109-NOTES）。
        if fullJarFP != "-" {
            text += " 网罐指[\(fullJarFP)]"
            if let verdict = webSourceVerdicts["网罐网"] {
                text += " 网罐网:\(verdict)"
            }
            if let verdict = webSourceVerdicts["网罐安"] {
                text += " 网罐安:\(verdict)"
            }
        }
        text += " 罐指[\(jarFP)]"
        if let verdict = webSourceVerdicts["罐"] {
            text += ":\(verdict)"
        }
        // v108：罐网发打过才拼段（指纹同罐 sessionid，
        // 差异在 cookie 集与主机，不另算指纹）。
        if let verdict = webSourceVerdicts["罐网"] {
            text += " 罐网指[\(jarFP)]:\(verdict)"
        }
        text += " 网指[\(netFP)]"
        if let verdict = webSourceVerdicts["网"] {
            text += ":\(verdict)"
        }
        text += " 仓指[\(storeFP)]"
        if let verdict = webSourceVerdicts["仓"] {
            text += ":\(verdict)"
        }
        UserDefaults.standard.set(
            text, forKey: Self.webRotationProbeDefaultsKey)
    }

    /// v105：罐源 cookie 整集（jarPreferred 且罐在
    /// 时）——sessionid / sessionid_ss / sid_tt /
    /// sid_guard / uid_tt 有哪枚摘哪枚，至少摘得
    /// sessionid 或 sessionid_ss 才成集；否则 nil。
    /// 收藏轮转与搜索通道共用同一组装口径。
    private func webJarCookies()
        -> [(name: String, value: String)]? {
        guard Self.authV6JarPreferred,
              let jar = Self.loadPassportCookie(),
              !jar.isEmpty else { return nil }
        let names = ["sessionid", "sessionid_ss", "sid_tt",
                     "sid_guard", "uid_tt"]
        let cookies = names.compactMap {
            name -> (name: String, value: String)? in
            guard let value = Self.cookieValue(
                in: jar, name: name) else { return nil }
            return (name: name, value: value)
        }
        guard cookies.contains(where: {
            $0.name == "sessionid" || $0.name == "sessionid_ss"
        }) else { return nil }
        return cookies
    }

    /// v108：罐全集——罐整串 parse 后**全名**成集
    /// （与 webJarCookies 的五名子集相对：passport
    /// 整串里的伴随名一枚不落），按名排序定序。门槛
    /// 同罐源（jarPreferred ∧ 罐在 ∧ 含 sessionid /
    /// sessionid_ss）。供网页轮转「罐网」发与搜索赢
    /// 家组合（罐网）直打。
    private func webJarFullCookies()
        -> [(name: String, value: String)]? {
        guard Self.authV6JarPreferred,
              let jar = Self.loadPassportCookie(),
              !jar.isEmpty else { return nil }
        let dict = QishuiAuthV6.parseCookieString(jar)
        guard !(dict["sessionid"] ?? "").isEmpty
                || !(dict["sessionid_ss"] ?? "").isEmpty
        else { return nil }
        return dict.keys.sorted().compactMap {
            name -> (name: String, value: String)? in
            guard let value = dict[name], !value.isEmpty
            else { return nil }
            return (name: name, value: value)
        }
    }

    /// v109：网页登录整罐落盘——网页登录页收割的扁平
    /// 字典（douyin.com / qishui.com 两域全部名值，现
    /// 登现收）过滤空值后以 JSON 字典存
    /// `qishui.web.fullJar`，与 passport 罐、网页候
    /// 选表分开存、互不覆盖（扫码路与退出均不清它）。
    /// 同拍把探针行「网罐名[排序名集] 网罐指[指纹]」
    /// 存 `qishui.web.fullJarProbe`（指纹口径同
    /// sessionFingerprint：sessionid 优先、缺失退
    /// sessionid_ss；只记名与指纹、绝不记值）。
    /// v111：census 在时探针行在网罐名与网罐指之间插
    /// 「网罐域 douyin[…] qishui[…]」分域在场段（扁
    /// 平字典跨域同名覆盖、分不清会话落哪个域，而
    /// WKWebView fetch 按域名规则发 cookie——落错域
    /// 等于没会话，见 V111-NOTES）；census 缺省 nil
    /// 时行为与 v109 逐字同。
    static func saveWebFullJar(
        _ jar: [String: String],
        census: [String: [String]]? = nil
    ) {
        let clean = jar.filter { !$0.value.isEmpty }
        guard !clean.isEmpty else { return }
        if let data = try? JSONSerialization.data(
            withJSONObject: clean) {
            UserDefaults.standard.set(
                data, forKey: webFullJarDefaultsKey)
        }
        let names = clean.keys.sorted()
            .joined(separator: ",")
        let sessionValue = !(clean["sessionid"] ?? "")
            .isEmpty
            ? clean["sessionid"] : clean["sessionid_ss"]
        var line = "网罐名[\(names)] "
        if let census {
            line += webFullJarDomainLine(census) + " "
        }
        line += "网罐指["
            + "\(sessionFingerprint(sessionValue))]"
        UserDefaults.standard.set(
            line, forKey: webFullJarProbeDefaultsKey)
    }

    /// v111：分域在场表——census（域名 → 名单普查）
    /// 按域名后缀归 douyin / qishui 两组名集，对六个
    /// 会话键各记在场 ✓/✗（只记名不记值）。判读只需
    /// 看 qishui 组里 sessionid / sid_guard 是否 ✓：
    /// ✓ = 会话落对域、通道 fetch 发得出去；✗ = 落在
    /// douyin 域、qishui.com 主机收不到（v110 病灶）。
    static func webFullJarDomainLine(
        _ census: [String: [String]]
    ) -> String {
        let keys = ["sessionid", "sessionid_ss",
                    "sid_guard", "sid_tt",
                    "ttwid", "uid_tt"]
        func groupNames(_ suffix: String) -> Set<String> {
            var names: Set<String> = []
            for (domain, list) in census
            where domain.contains(suffix) {
                names.formUnion(list)
            }
            return names
        }
        func groupText(_ suffix: String) -> String {
            let names = groupNames(suffix)
            return keys.map {
                "\($0)\(names.contains($0) ? "✓" : "✗")"
            }.joined(separator: " ")
        }
        return "网罐域 douyin[\(groupText("douyin.com"))]"
            + " qishui[\(groupText("qishui.com"))]"
    }

    /// v109：整罐收割探针行读回（登录页诊断小字用）。
    static func webFullJarProbeLine() -> String? {
        UserDefaults.standard.string(
            forKey: webFullJarProbeDefaultsKey)
    }

    /// v109：网罐整集读回——`qishui.web.fullJar` 的
    /// JSON 字典按名排序成集；门槛同罐源（含
    /// sessionid / sessionid_ss 任一非空），否则
    /// nil（轮转不入列、搜索不直打）。
    private func webFullJarCookies()
        -> [(name: String, value: String)]? {
        guard let data = UserDefaults.standard.data(
                forKey: Self.webFullJarDefaultsKey),
              let dict = try? JSONSerialization
                .jsonObject(with: data)
                as? [String: String]
        else { return nil }
        guard !(dict["sessionid"] ?? "").isEmpty
                || !(dict["sessionid_ss"] ?? "").isEmpty
        else { return nil }
        return dict.keys.sorted().compactMap {
            name -> (name: String, value: String)? in
            guard let value = dict[name], !value.isEmpty
            else { return nil }
            return (name: name, value: value)
        }
    }

    /// v112：网页登录候选表落盘——登录页 check()
    /// 收割同拍调用，入参即 readSessionCandidates
    /// 的结果（domain+name+value，仅 sessionid /
    /// sessionid_ss）；存前再过滤一遍（同名两名、
    /// 非空值）防调用方口径漂移。存键
    /// `qishui.web.sessionCandidates`，与 passport
    /// 候选表分开存、互不覆盖（见 V112-NOTES）。
    static func saveWebSessionCandidates(
        _ candidates: [QishuiSessionCandidate]
    ) {
        let clean = candidates.filter {
            ($0.name == "sessionid"
                || $0.name == "sessionid_ss")
                && !$0.value.isEmpty
        }
        if let data = try? JSONEncoder().encode(clean) {
            UserDefaults.standard.set(
                data, forKey: webSessionCandidatesDefaultsKey)
        }
    }

    /// v112：网页候选表读回（存取口径与 passport
    /// 候选表 loadSessionCandidates 同构）。
    static func loadWebSessionCandidates()
        -> [QishuiSessionCandidate] {
        guard let data = UserDefaults.standard.data(
                forKey: webSessionCandidatesDefaultsKey),
              let decoded = try? JSONDecoder().decode(
                [QishuiSessionCandidate].self, from: data)
        else { return [] }
        return decoded
    }

    /// v112：裸发候选值——网页候选表中 name ==
    /// sessionid 的值，douyin 域优先（网页会话本
    /// 出身，其值即 Mineradio 收割口径的那枚）、
    /// 按值去重保序、最多 2 枚依次试。无候选回空
    /// 数组（裸发不入轮转）。
    private func webBareCandidateValues() -> [String] {
        let sessionIDs = Self.loadWebSessionCandidates()
            .filter { $0.name == "sessionid"
                && !$0.value.isEmpty }
        let ordered = sessionIDs.filter {
            $0.domain.contains("douyin.com")
        } + sessionIDs.filter {
            !$0.domain.contains("douyin.com")
        }
        var seen: Set<String> = []
        var values: [String] = []
        for candidate in ordered
        where seen.insert(candidate.value).inserted {
            values.append(candidate.value)
            if values.count == 2 { break }
        }
        return values
    }

    /// v105：搜索网页通道的源选择——持久赢家优先
    /// （仓 = 不碰仓、罐 = 整集），赢家缺位 / 罐源不
    /// 可用时回落网源（nativeHeader 胜者头摘
    /// sessionid 一枚）；皆不可用回 nil（搜索不打
    /// 网页发）。搜索回数不写赢家（赢家只由收藏轮
    /// 转的回数定，见 nativeLikedSongs）。
    private func webSearchSource()
        -> (shape: String,
            cookies: [(name: String, value: String)]?)? {
        let winner = UserDefaults.standard.string(
            forKey: Self.webWinnerSourceDefaultsKey)
        // v112：赢家「裸」——首枚网页候选裸发（通道
        // 侧由 webChannelSearchRoot 对 shape「裸」转
        // 调 fetchCollectionBare：快照-清仓-单枚-
        // 发-恢复，见 V112-NOTES）；候选缺位回落下
        // 方既有源口径。
        if winner == "裸",
           let value = webBareCandidateValues().first {
            return (shape: "裸",
                    cookies: [(name: "sessionid",
                               value: value)])
        }
        if winner == "仓" {
            return (shape: "仓", cookies: nil)
        }
        if winner == "罐", let jarCookies = webJarCookies() {
            return (shape: "罐", cookies: jarCookies)
        }
        // v108：赢家组合「罐网」——罐全集直打（主机由
        // webChannelSearchRoot 按 shape 选
        // nativeFetchHosts[0]，与收藏罐网发同口径）。
        if winner == "罐网",
           let fullCookies = webJarFullCookies() {
            return (shape: "罐网", cookies: fullCookies)
        }
        // v109：赢家「网罐网」/「网罐安」——网罐整集
        // 直打（主机由 webChannelSearchRoot 按 shape
        // 选，与收藏网罐两发同口径，见 V109-NOTES）。
        if let winner,
           winner == "网罐网" || winner == "网罐安",
           let jarCookies = webFullJarCookies() {
            return (shape: winner, cookies: jarCookies)
        }
        guard let header = nativeHeader,
              let sessionID = Self.sessionIDValue(
                fromHeader: header) else { return nil }
        return (shape: "网",
                cookies: [(name: "sessionid",
                           value: sessionID)])
    }

    /// v105：搜索网页通道一页（与原生 search 同端点
    /// 同参数，只换通道）——经 QishuiWebChannel 同一
    /// 宿主 fetch /luna/pc/search/track，回包摘录同
    /// nativeGET 口径写 lastNativeRawExcerpt（供最终
    /// 错误文案附原文）；非 2xx / 不可解析 / 信封码
    /// 非 0 / 通道失败一律回 nil（由 search 收口）。
    private func webChannelSearchRoot(
        keyword: String, cursor: String,
        source: (shape: String,
                 cookies: [(name: String, value: String)]?)
    ) async -> [String: Any]? {
        // v108：赢家组合「罐网」的搜索发与收藏罐网发
        // 同口径走 nativeFetchHosts[0]（api 先行）；
        // 其余源逐字旧口径 nativeReadHosts[0]。
        // v109：赢家「网罐网」同走 nativeFetchHosts
        // [0]；「网罐安」走默认 nativeReadHosts[0]
        // （与收藏网罐安发同口径）。
        let host = source.shape == "罐网"
            || source.shape == "网罐网"
            ? Self.nativeFetchHosts[0]
            : Self.nativeReadHosts[0]
        guard let url = nativeWebURL(
            host: host,
            path: "/luna/pc/search/track",
            extra: [("q", keyword), ("cursor", cursor),
                    ("count", "50"),
                    ("search_method", "input")]) else {
            return nil
        }
        // v112：赢家「裸」的搜索发同收藏裸发口径——
        // cookies 只带候选 sessionid 一枚，转调通道
        // 裸发入口（快照-清仓-单枚-发-恢复，见
        // V112-NOTES）；摘不出值按通道失败收口。
        let outcome: QishuiWebFetchOutcome
        if source.shape == "裸" {
            if let sessionID = source.cookies?.first(
                where: { $0.name == "sessionid" })?.value,
               !sessionID.isEmpty {
                outcome = await QishuiWebChannel
                    .fetchCollectionBare(
                        sessionID: sessionID, target: url)
            } else {
                outcome = .failure("err:裸发候选缺位")
            }
        } else {
            outcome = await QishuiWebChannel.fetchCollection(
                cookies: source.cookies, target: url)
        }
        switch outcome {
        case .failure:
            return nil
        case .reply(let status, let body):
            let data = Data(body.utf8)
            let root = QishuiJSON.parse(data)
            Self.lastNativeRawExcerpt = Self.rawExcerptText(
                data: data, root: root)
            guard (200..<300).contains(status),
                  let root,
                  Self.nativeEnvelopeError(root) == 0 else {
                return nil
            }
            return root
        }
    }

    /// v101：回包原文摘录（诊断专用，只读不判读）——
    /// UTF-8 全文前 600 字（超出截断并注总字节数）+
    /// 顶层键列表（root 为 nil 记「顶键[-]」）。供收
    /// 藏轨迹段与搜索错误文案同口径附原文。
    private static func rawExcerptText(
        data: Data, root: [String: Any]?
    ) -> String {
        let full = String(decoding: data, as: UTF8.self)
        var text = String(full.prefix(600))
        if full.count > 600 {
            text += "…(共\(data.count)字节)"
        }
        let keys = root.map {
            $0.keys.sorted().joined(separator: ",")
        } ?? "-"
        return text + " 顶键[" + keys + "]"
    }

    private static func cappedTrailText(
        _ segments: [String]
    ) -> String {
        let joined = segments.joined(separator: " ")
        if joined.count <= 380 || segments.count <= 2 {
            return joined
        }
        var tail: [String] = []
        var length = segments[0].count + 2
        for segment in segments.dropFirst().reversed() {
            if length + segment.count + 1 > 380 { break }
            tail.insert(segment, at: 0)
            length += segment.count + 1
        }
        if tail.isEmpty, let last = segments.last {
            let room = max(0, 380 - segments[0].count - 2)
            tail = [String(last.prefix(room))]
        }
        return ([segments[0], "…"] + tail)
            .joined(separator: " ")
    }

    /// passport / 原生面用的本机 device_id：16 位数字串、
    /// 首次生成后持久化（与开放面 record.device 无关，更
    /// 不是 ly 库自带的默认设备号——严禁用他人设备标识）。
    var passportDeviceID: String {
        if let stored = UserDefaults.standard.string(
            forKey: Self.passportDeviceDefaultsKey), !stored.isEmpty {
            return stored
        }
        var digits = String(Int.random(in: 1...9))
        digits += (0..<15).map { _ in
            String(Int.random(in: 0...9))
        }.joined()
        UserDefaults.standard.set(
            digits, forKey: Self.passportDeviceDefaultsKey)
        return digits
    }

    /// iid = device_id + 1 的字符串形态（16 位数字在
    /// Int64 内，+1 安全）。
    var passportInstallID: String {
        String((Int64(passportDeviceID) ?? 0) + 1)
    }

    /// 已存的 passport 会话 Cookie 串（无则 nil）——原生删
    /// 第一发与设置页状态都读它。
    var passportCookie: String? { Self.loadPassportCookie() }

    private static func loadPassportCookie() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passportCookieService,
            kSecAttrAccount as String: passportCookieAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result)
                == errSecSuccess,
           let data = result as? Data,
           let cookie = String(data: data, encoding: .utf8),
           !cookie.isEmpty {
            return cookie
        }
        // v84：Keychain 读空回落 UserDefaults 备份（重签
        // 重装丢 Keychain 访问时会话不至于整段消失）。
        if let backup = UserDefaults.standard.string(
            forKey: passportCookieDefaultsKey), !backup.isEmpty {
            return backup
        }
        return nil
    }

    private func savePassportCookie(_ cookie: String) {
        let data = Data(cookie.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.passportCookieService,
            kSecAttrAccount as String: Self.passportCookieAccount,
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        // v84：同值再写一份 UserDefaults 备份（见 load 回落）。
        UserDefaults.standard.set(
            cookie, forKey: Self.passportCookieDefaultsKey)
        setPassportLoggedIn(true)
    }

    /// v87：原生登录的 SessionStore 标记会话——无 ticket
    /// 字段（QishuiRecord(session:) 解出 isUsable=false，
    /// 残留开放面调用只会如实失败、不会误用死票），纯作
    /// 「汽水已登录」的全 App 闸口令，provider 记
    /// qishui-native 以便区分。已有会话（含旧开放面记录）
    /// 不覆盖。
    static func syncNativeSessionMarker(nickname: String?) {
        let store = SessionStore.shared
        guard store.session(for: .qishui) == nil else { return }
        store.save(MusicSession(
            source: .qishui, accountID: "qishui-native",
            server: nil, provider: "qishui-native", revision: 0,
            credential: nil, expiresAt: nil,
            displayName: nickname
        ))
    }

    /// 退出原生登录：清 passport Cookie 键。
    /// v87：原生即唯一登录，SessionStore 标记会话一并清
    ///（v86 设置页退出本来也清 .qishui，双清无害）。
    func clearPassportLogin() {
        UserDefaults.standard.removeObject(forKey: Self.confirmedWebBindingKey)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.passportCookieService,
            kSecAttrAccount as String: Self.passportCookieAccount,
        ]
        SecItemDelete(query as CFDictionary)
        // v84：UserDefaults 备份一并清。
        UserDefaults.standard.removeObject(
            forKey: Self.passportCookieDefaultsKey)
        // v86：候选表与胜者一并清（候选即凭证，不留残档）。
        UserDefaults.standard.removeObject(
            forKey: Self.sessionCandidatesDefaultsKey)
        Self.sessionWinnerID = nil
        // v88：胜者头形状一并清（同胜者 ID 口径）。
        Self.sessionWinnerShape = nil
        // v86（汽水合并一行）：昵称一并清。
        UserDefaults.standard.removeObject(
            forKey: Self.passportNicknameDefaultsKey)
        setPassportNicknameValue(nil)
        // v87：标记会话一并清（见函数头注）。
        SessionStore.shared.clear(.qishui)
        setPassportLoggedIn(false)
    }

    /// v86：昵称发布（setPassportLoggedIn 同款主线程派发）。
    private func setPassportNicknameValue(_ value: String?) {
        if Thread.isMainThread {
            passportNickname = value
        } else {
            Task { @MainActor [weak self] in
                self?.passportNickname = value
            }
        }
    }

    /// v86：昵称落盘 + 发布（登录验证见档案时调用）。
    private func savePassportNickname(_ nickname: String?) {
        guard let nickname, !nickname.isEmpty else { return }
        UserDefaults.standard.set(
            nickname, forKey: Self.passportNicknameDefaultsKey)
        setPassportNicknameValue(nickname)
    }

    /// v86：老会话补拉昵称——已有 passport Cookie 但昵称
    /// 缺失（v85 及更早登录没存）时，用存量整罐摘头验一
    /// 次 /me，见档案就把昵称存下；设置页出现时调用，
    /// 有昵称后不再重复拉。失败静默。
    func refreshPassportProfileIfNeeded() async {
        guard passportNickname == nil,
              let cookie = Self.loadPassportCookie(),
              let header = Self.nativeSessionCookieHeader(
                from: cookie) else { return }
        let check = await nativeMeCheck(cookieHeader: header)
        if check.verdict == .ok, check.hasProfile {
            savePassportNickname(check.nickname)
        }
    }

    /// v74：官网页登录（QishuiWebLoginView 内嵌
    /// music.douyin.com 官方页）收割到的候选 Cookie 验证
    /// 保存——字典拼串存全罐，验证时按 v79 Web 形态
    /// （只摘 sessionid 一枚发）真发一发 GET /luna/pc/me
    /// 只判信封（2xx + 可解析 + 顶层/data 层 status_
    /// code / error_code 全 0，照 Mineradio 的验证口
    /// 径）。验证通才调 savePassportCookie 落 Keychain
    /// 同键并记探针「网页登录[验证通]」；未通记「网
    /// 页登录[未认 …]」（v80 起带服务器码/原话或网
    /// 络式，见 noteWebLoginProbe）——已存的
    /// passport Cookie 一概不覆盖。空串/无会话键直接
    /// false。
    /// v86：验证硬化 + 候选制——/me 只回 status_info 的
    /// 空信封（106 字节、无 data，v85 设备定界）不再算
    /// 认：落盘门槛改为信封 ok 且见真档案（nativeMe-
    /// HasProfile）；带域名候选时逐个验，首个双过者胜
    /// 出落盘（候选表 + 胜者 + 既有整罐照存），全败按
    /// 无档 > 被拒 > 不可达记探针、不落盘。旧签名保留
    /// 为空候选转发，调用面不变。
    /// v88：诊断版——每候选按 S1（sessionid 单枚）→
    /// S2（+ 同域 sessionid_ss）→ S3（整罐全量）三形
    /// 状逐个试（同头去重，S3 只发一遍记首个候选名
    /// 下），任一形状/主机见档案即胜出：落盘口径不变，
    /// 另记胜者形状供原生面取头复刻；每一发（候选 ×
    /// 形状 × 主机）经 nativeMeCapture 全量捕获、
    /// recordMeAttempt 逐发落盘，回包原文整存
    /// lastMeRaw。无候选旧路同理试 S1 → S3。
    func acceptWebLoginCookies(
        _ cookies: [String: String]
    ) async -> Bool {
        await acceptWebLoginCookies(cookies, candidates: [])
    }

    func acceptWebLoginCookies(
        _ cookies: [String: String],
        candidates rawCandidates: [QishuiSessionCandidate]
    ) async -> Bool {
        let hasSession = Self.passportSessionKeys.contains {
            !(cookies[$0] ?? "").isEmpty
        }
        let candidate = cookies
            .filter { !$0.value.isEmpty }
            .map { "\($0.key)=\($0.value)" }.sorted()
            .joined(separator: "; ")
        guard hasSession, !candidate.isEmpty else { return false }
        var diagRecords: [QishuiMeAttemptRecord] = []
        var attemptedHeaders: Set<String> = []
        let candidates = Self.orderedSessionCandidates(
            rawCandidates)
        if !candidates.isEmpty {
            var working = candidates
            var sawNoProfile = false
            var rejection: WebLoginVerdict?
            for idx in working.indices {
                let cand = working[idx]
                var shapes: [(String, String)] = [
                    ("S1", "sessionid=\(cand.value);")
                ]
                if let ss = Self.sessionSSValue(
                    for: cand, in: working) {
                    shapes.append((
                        "S2",
                        "sessionid=\(cand.value);"
                            + " sessionid_ss=\(ss);"))
                }
                shapes.append(("S3", candidate))
                for (shape, header) in shapes {
                    guard attemptedHeaders.insert(header)
                        .inserted else { continue }
                    let result = await nativeMeCapture(
                        cookieHeader: header)
                    for capture in result.captures {
                        recordMeAttempt(
                            domain: cand.domain,
                            name: cand.name,
                            valueLength: cand.value.count,
                            shape: shape, capture: capture,
                            into: &diagRecords)
                    }
                    if result.verdict == .ok,
                       result.hasProfile {
                        working[idx].meProfile = true
                        Self.saveSessionCandidates(working)
                        Self.sessionWinnerID =
                            Self.candidateID(working[idx])
                        Self.sessionWinnerShape = shape
                        noteWebLoginProbe(.ok)
                        savePassportCookie(candidate)
                        savePassportNickname(result.nickname)
                        Self.syncNativeSessionMarker(
                            nickname: result.nickname)
                        noteWebLoginSuccess(
                            nickname: result.nickname)
                        return true
                    }
                    if result.verdict == .ok {
                        sawNoProfile = true
                    }
                    if case .rejected = result.verdict,
                       rejection == nil {
                        rejection = result.verdict
                    }
                }
            }
            noteWebLoginProbe(
                sawNoProfile ? .noProfile
                    : (rejection ?? .unreachable))
            return false
        }
        // 无候选（旧路）：整罐摘 sessionid（S1）→ 整罐
        // 全量（S3）依次验，同样须见档案、逐发落盘。
        var flatShapes: [(String, String, Int)] = []
        if let header = Self.nativeSessionCookieHeader(
            from: candidate) {
            // 值长按摘出的值计（头 = "sessionid=" + 值 +
            // ";"，不记值本体）。
            let valueLength = max(
                0, header.count - "sessionid=".count - 1)
            flatShapes.append(("S1", header, valueLength))
        }
        flatShapes.append(("S3", candidate, candidate.count))
        var sawNoProfile = false
        var rejection: WebLoginVerdict?
        for (shape, header, valueLength) in flatShapes {
            guard attemptedHeaders.insert(header).inserted
            else { continue }
            let result = await nativeMeCapture(
                cookieHeader: header)
            for capture in result.captures {
                recordMeAttempt(
                    domain: "整罐", name: "sessionid",
                    valueLength: valueLength, shape: shape,
                    capture: capture, into: &diagRecords)
            }
            if result.verdict == .ok, result.hasProfile {
                Self.sessionWinnerShape = shape
                // v92：无候选旧路胜出也落胜者身份——存量
                // 候选表里值与本轮 sessionid 相同者即胜
                // 者，标 meProfile 并记胜者 ID，原生拉定
                // 序与探针标记有据可依（此前本支只记形
                // 状，候选身份无人落盘）。
                var savedCandidates = Self.loadSessionCandidates()
                if !savedCandidates.isEmpty,
                   let header = Self.nativeSessionCookieHeader(
                    from: candidate) {
                    let value = String(header
                        .dropFirst("sessionid=".count)
                        .dropLast())
                    if let idx = savedCandidates.firstIndex(
                        where: { $0.value == value }) {
                        savedCandidates[idx].meProfile = true
                        Self.saveSessionCandidates(
                            savedCandidates)
                        Self.sessionWinnerID = Self.candidateID(
                            savedCandidates[idx])
                    }
                }
                noteWebLoginProbe(.ok)
                savePassportCookie(candidate)
                savePassportNickname(result.nickname)
                Self.syncNativeSessionMarker(
                    nickname: result.nickname)
                noteWebLoginSuccess(nickname: result.nickname)
                return true
            }
            if result.verdict == .ok { sawNoProfile = true }
            if case .rejected = result.verdict,
               rejection == nil {
                rejection = result.verdict
            }
        }
        noteWebLoginProbe(
            sawNoProfile ? .noProfile
                : (rejection ?? .unreachable))
        return false
    }

    /// v90：网页登录成功全局提示——验证通即关页，页内
    /// 提示用户看不见，走 AppNotice 全局浮层（带昵称，
    /// 无昵称只报成功）。两条落盘成功支共用。
    private func noteWebLoginSuccess(nickname: String?) {
        if let nickname, !nickname.isEmpty {
            AppNotice.shared.show("汽水登录成功：\(nickname)")
        } else {
            AppNotice.shared.show("汽水登录成功")
        }
    }

    /// v106：用扁平字典重拼 passport 罐串——每名
    /// 一值（dict 本身即去重结果）；顺序：会话四名
    /// （sessionid、sessionid_ss、sid_tt、sid_guard）
    /// 优先在前，其余按名排序。原始 jar 串同名可重
    /// 复、parse 后写覆盖会让旧值盖住新会话，故存
    /// 罐只存这份重拼串。dict 为空回空串（调用方
    /// 回退原始 jar）。
    private static func rebuiltPassportJarString(
        from dict: [String: String]
    ) -> String {
        let priority = [
            "sessionid", "sessionid_ss", "sid_tt",
            "sid_guard",
        ]
        var names = priority.filter { dict[$0] != nil }
        names += dict.keys
            .filter { !priority.contains($0) }
            .sorted()
        return names
            .map { "\($0)=\(dict[$0] ?? "")" }
            .joined(separator: "; ")
    }

    /// v99：auth-v6 扫码登录收口——passport 会话无条件
    /// 落盘（设计见 V99-NOTES）。v98 设备实证：扫码全
    /// 程走通、session_cookie 已到手，却被 acceptWeb-
    /// LoginCookies 的网页口径 /me 验证（386088/web
    /// 呈现 S1/S2/S3）判无档而整段丢弃——/me 在 web
    /// 呈现认不认，与 passport 会话本身活不活是两回
    /// 事（Min 拿到 session_cookie 即并进 config 直
    /// 接用，从无见档门槛）。故本路落盘不设 /me 门
    /// 槛，逐项复用 accept 成功支同款调用：候选存表
    /// （meProfile 先置 false——本路未验过档，不许冒
    /// 充；候选为空不存，避免整表覆盖清空）、整罐存
    /// savePassportCookie、syncNativeSessionMarker、
    /// noteWebLoginSuccess，另置 authV6JarPreferred
    /// 记（原生拉据此先跑罐两发）。/me 只作诊断：落
    /// 盘后以罐摘裸 sessionid 一枚为头，web 呈现
    ///（nativeMeCapture）与 PC 呈现（nativeMe-
    /// CapturePc）各跑一轮，每发经 recordMeAttempt
    /// 逐发落盘（形状记「authv6网」/「authv6PC」），
    /// 任一见档案补落昵称并返回；皆无档回 nil，已落
    /// 盘不受影响。jar 空直接回 nil、不落盘。
    func adoptAuthV6PassportCookie(
        jar: String,
        dict: [String: String],
        candidates: [QishuiSessionCandidate]
    ) async -> String? {
        guard !jar.isEmpty else { return nil }
        // v106：存罐去毒——用入参 dict 重拼去重罐串
        // 后存（每名一值、新会话即 dict 里的值），不
        // 存原始 jar 串；重拼串同时供下方自动重试与
        // /me 诊断摘头，免得那两处仍从原始串读到旧
        // 值。dict 空（异常）才回退原始 jar。
        let rebuiltJar = Self.rebuiltPassportJarString(
            from: dict)
        let storedJar = rebuiltJar.isEmpty ? jar : rebuiltJar
        if !candidates.isEmpty {
            var stored = candidates
            for idx in stored.indices {
                stored[idx].meProfile = false
            }
            Self.saveSessionCandidates(stored)
        }
        savePassportCookie(storedJar)
        // v108：整串名单探针——最终罐内 cookie 名（入
        // 参 dict 键排序）记进 pollProbe（累积不覆盖，
        // 扫码页小字与重启后都可读）：sid_guard 在不
        // 在一眼见，供判读「整串是否真到手」。
        QishuiAuthV6.appendPollProbe(
            "罐名["
                + dict.keys.sorted()
                    .joined(separator: ",")
                + "]")
        Self.syncNativeSessionMarker(nickname: nil)
        noteWebLoginSuccess(nickname: nil)
        Self.authV6JarPreferred = true
        // v105：登录后自动重试——落盘一成即在后台先
        // 跑一遍原生收藏拉取（网页轮转在内）：常驻赢
        // 家当场学会、短探针当场刷新，用户回首页第
        // 一次同步即直达赢家源。回包歌曲本处不消费
        // （首页同步走正常路重拉）；不阻塞本函数的
        // /me 诊断与昵称返回，与之并发互不依赖。
        Task {
            _ = await self.nativeLikedSongs(cookie: storedJar)
        }
        // 诊断 /me：摘不到 sessionid 就跳过（落盘已成）。
        guard let header = Self.nativeSessionCookieHeader(
            from: storedJar) else { return nil }
        let recordDomain = candidates.first?.domain ?? "罐"
        let recordName = candidates.first?.name ?? "sessionid"
        let recordLength = candidates.first?.value.count
            ?? (dict["sessionid"]?.count
                ?? max(0, header.count
                    - "sessionid=".count - 1))
        var diagRecords: [QishuiMeAttemptRecord] = []
        var nickname: String?
        let webResult = await nativeMeCapture(
            cookieHeader: header)
        for capture in webResult.captures {
            recordMeAttempt(
                domain: recordDomain, name: recordName,
                valueLength: recordLength, shape: "authv6网",
                capture: capture, into: &diagRecords)
        }
        if webResult.hasProfile {
            nickname = webResult.nickname
        }
        let pcResult = await nativeMeCapturePc(
            cookieHeader: header)
        for capture in pcResult.captures {
            recordMeAttempt(
                domain: recordDomain, name: recordName,
                valueLength: recordLength, shape: "authv6PC",
                capture: capture, into: &diagRecords)
        }
        if nickname == nil, pcResult.hasProfile {
            nickname = pcResult.nickname
        }
        if let nickname {
            savePassportNickname(nickname)
            return nickname
        }
        return nil
    }

    /// v80：网页登录验证三态——ok = 信封全 0；
    /// rejected = 拿到信封但业务码非 0（留最后一次
    /// 的码与原话供探针定因）；unreachable = 两主机
    /// 都没拿到可用信封（摘不到 sessionid / 网络错 /
    /// 非 2xx / 不可解析）。
    /// v86：加 noProfile——信封 ok 但 /me 无真档案
    /// （空信封式回包），落盘门槛不认（见
    /// acceptWebLoginCookies）。
    private enum WebLoginVerdict: Equatable {
        case ok
        case rejected(code: Int64, message: String)
        case unreachable
        case noProfile
    }

    /// v79：候选 Cookie 信封验证——改 Mineradio 的验
    /// 证口（GET /luna/pc/me + Web 形态：只发
    /// sessionid 一枚、四项 web 参数、Electron UA）；
    /// 读双主机（api5-lq 先、api 退后）：网络失败 /
    /// 非 2xx / 不可解析 / 信封非 0 先退下一主机，两
    /// 主机都未通才算未认。只判信封不取歌。v80：结
    /// 论改回三态（见 WebLoginVerdict），请求形态与
    /// v79 逐项同。
    /// v86：函数体拆到 nativeMeCheck（按现成单枚头），
    /// 本函数只剩整罐摘头转发，判读逐字不变。
    private func nativeEnvelopeValid(
        cookie: String
    ) async -> WebLoginVerdict {
        guard let cookieHeader =
                Self.nativeSessionCookieHeader(from: cookie) else {
            return .unreachable
        }
        return await nativeMeCheck(
            cookieHeader: cookieHeader).verdict
    }

    /// v88：/me 单主机一发的全量捕获——HTTP 状态、字
    /// 节数、顶层键、回包原文、判读全留，供验证逐发落
    /// 盘定因（v87 设备现场：候选全试遍仍没认，但旧探
    /// 针只剩一句泛化结论，看不见每一发到底回了什么）。
    private struct MeHostCapture {
        var host: String
        var httpStatus: Int?
        var byteCount: Int
        var topKeys: [String]
        var rawBody: String
        var outcome: WebLoginVerdict
        var hasProfile: Bool
        var profileKey: String?
        var nickname: String?
        var note: String

        /// 逐发判读文案（具体原因原样，不许泛化顶替）：
        /// 档案带命中键、被拒带码与消息、不可达带网络
        /// 错 / HTTP 状态 / 不可解析。
        var verdictText: String {
            switch outcome {
            case .ok:
                return hasProfile
                    ? "档案✓\(profileKey ?? "")" : "无档"
            case .rejected(let code, let message):
                return message.isEmpty
                    ? "码\(code)" : "码\(code) \(message)"
            case .unreachable, .noProfile:
                return note
            }
        }
    }

    /// v88：/me 验证核心（捕获版）——判读与旧
    /// nativeMeCheck 逐字同（双主机序、码提取、消息
    /// 40 字截断全同），另把每主机的回包事实装进
    /// captures 供调用方逐发落盘。空信封（仅
    /// status_info、data 缺失）在旧口径下码全 0 会判
    /// .ok——正是 v85 存错域 sessionid 也能「验证通」
    /// 的口子，落盘与否由调用方按 hasProfile 再把一
    /// 道关。
    private func nativeMeCapture(
        cookieHeader: String
    ) async -> (verdict: WebLoginVerdict, hasProfile: Bool,
                nickname: String?,
                captures: [MeHostCapture]) {
        var rejection: (code: Int64, message: String)?
        var captures: [MeHostCapture] = []
        for host in Self.nativeReadHosts {
            guard let url = nativeWebURL(
                host: host, path: "/luna/pc/me") else {
                continue
            }
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await passportRawRequest(
                    url: url, method: "GET",
                    headers: Self.nativeWebHeaders(
                        cookieHeader: cookieHeader, isPost: false))
            } catch {
                captures.append(MeHostCapture(
                    host: host, httpStatus: nil, byteCount: 0,
                    topKeys: [], rawBody: "",
                    outcome: .unreachable, hasProfile: false,
                    profileKey: nil, nickname: nil,
                    note: "网络错 \(error.localizedDescription)"))
                continue
            }
            let rawBody = String(decoding: data, as: UTF8.self)
            let root = QishuiJSON.parse(data)
            let topKeys = root?.keys.sorted() ?? []
            guard (200..<300).contains(response.statusCode) else {
                captures.append(MeHostCapture(
                    host: host,
                    httpStatus: response.statusCode,
                    byteCount: data.count, topKeys: topKeys,
                    rawBody: rawBody, outcome: .unreachable,
                    hasProfile: false, profileKey: nil,
                    nickname: nil,
                    note: "HTTP \(response.statusCode)"))
                continue
            }
            guard let root else {
                captures.append(MeHostCapture(
                    host: host,
                    httpStatus: response.statusCode,
                    byteCount: data.count, topKeys: topKeys,
                    rawBody: rawBody, outcome: .unreachable,
                    hasProfile: false, profileKey: nil,
                    nickname: nil, note: "不可解析"))
                continue
            }
            let dataDict = QishuiJSON.obj(root, "data")
            var code: Int64 = 0
            for key in ["status_code", "error_code"] {
                let value = QishuiJSON.num(root, key) != 0
                    ? QishuiJSON.num(root, key)
                    : QishuiJSON.num(dataDict, key)
                if value != 0 { code = value; break }
            }
            if code == 0 {
                let profileKey = Self.nativeProfileKey(
                    root: root)
                let nickname = Self.nativeProfileNickname(
                    root: root)
                captures.append(MeHostCapture(
                    host: host,
                    httpStatus: response.statusCode,
                    byteCount: data.count, topKeys: topKeys,
                    rawBody: rawBody, outcome: .ok,
                    hasProfile: profileKey != nil,
                    profileKey: profileKey, nickname: nickname,
                    note: ""))
                return (.ok, profileKey != nil, nickname,
                        captures)
            }
            var message = QishuiJSON.str(root, "message")
            if message.isEmpty {
                message = QishuiJSON.str(root, "error_msg")
            }
            if message.isEmpty {
                message = QishuiJSON.str(dataDict, "message")
            }
            if message.isEmpty {
                message = QishuiJSON.str(dataDict, "error_msg")
            }
            let truncated = String(message.prefix(40))
            rejection = (code, truncated)
            captures.append(MeHostCapture(
                host: host, httpStatus: response.statusCode,
                byteCount: data.count, topKeys: topKeys,
                rawBody: rawBody,
                outcome: .rejected(code: code,
                                    message: truncated),
                hasProfile: false, profileKey: nil,
                nickname: nil, note: ""))
        }
        if let rejection {
            return (.rejected(code: rejection.code,
                              message: rejection.message),
                    false, nil, captures)
        }
        return (.unreachable, false, nil, captures)
    }

    /// v99：/me 的 PC 呈现捕获——nativeMeCapture 的
    /// 同构副本，判读口径逐字相同（双主机回退、码提
    /// 取、档案判据全同），只换呈现三件：主机序
    /// pcAppFetchHosts（api5-lq 先行）、URL 走
    /// nativePcAppURL（windows 参数 + device_id 本轮
    /// 现生成）、头走 nativePcAppHeaders（LunaPC UA +
    /// x-luna 三头）。专供 adoptAuthV6PassportCookie
    /// 的诊断发（passport 会话在 web 呈现 /me 无档时，
    /// 换 PC 呈现再验一轮定界），网页验证路不经此。
    private func nativeMeCapturePc(
        cookieHeader: String
    ) async -> (verdict: WebLoginVerdict, hasProfile: Bool,
                nickname: String?,
                captures: [MeHostCapture]) {
        var rejection: (code: Int64, message: String)?
        var captures: [MeHostCapture] = []
        let deviceID = String(
            Int64(Date().timeIntervalSince1970 * 1000))
        for host in Self.pcAppFetchHosts {
            guard let url = nativePcAppURL(
                host: host, path: "/luna/pc/me",
                deviceID: deviceID) else {
                continue
            }
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await passportRawRequest(
                    url: url, method: "GET",
                    headers: Self.nativePcAppHeaders(
                        cookieHeader: cookieHeader))
            } catch {
                captures.append(MeHostCapture(
                    host: host, httpStatus: nil, byteCount: 0,
                    topKeys: [], rawBody: "",
                    outcome: .unreachable, hasProfile: false,
                    profileKey: nil, nickname: nil,
                    note: "网络错 \(error.localizedDescription)"))
                continue
            }
            let rawBody = String(decoding: data, as: UTF8.self)
            let root = QishuiJSON.parse(data)
            let topKeys = root?.keys.sorted() ?? []
            guard (200..<300).contains(response.statusCode) else {
                captures.append(MeHostCapture(
                    host: host,
                    httpStatus: response.statusCode,
                    byteCount: data.count, topKeys: topKeys,
                    rawBody: rawBody, outcome: .unreachable,
                    hasProfile: false, profileKey: nil,
                    nickname: nil,
                    note: "HTTP \(response.statusCode)"))
                continue
            }
            guard let root else {
                captures.append(MeHostCapture(
                    host: host,
                    httpStatus: response.statusCode,
                    byteCount: data.count, topKeys: topKeys,
                    rawBody: rawBody, outcome: .unreachable,
                    hasProfile: false, profileKey: nil,
                    nickname: nil, note: "不可解析"))
                continue
            }
            let dataDict = QishuiJSON.obj(root, "data")
            var code: Int64 = 0
            for key in ["status_code", "error_code"] {
                let value = QishuiJSON.num(root, key) != 0
                    ? QishuiJSON.num(root, key)
                    : QishuiJSON.num(dataDict, key)
                if value != 0 { code = value; break }
            }
            if code == 0 {
                let profileKey = Self.nativeProfileKey(
                    root: root)
                let nickname = Self.nativeProfileNickname(
                    root: root)
                captures.append(MeHostCapture(
                    host: host,
                    httpStatus: response.statusCode,
                    byteCount: data.count, topKeys: topKeys,
                    rawBody: rawBody, outcome: .ok,
                    hasProfile: profileKey != nil,
                    profileKey: profileKey, nickname: nickname,
                    note: ""))
                return (.ok, profileKey != nil, nickname,
                        captures)
            }
            var message = QishuiJSON.str(root, "message")
            if message.isEmpty {
                message = QishuiJSON.str(root, "error_msg")
            }
            if message.isEmpty {
                message = QishuiJSON.str(dataDict, "message")
            }
            if message.isEmpty {
                message = QishuiJSON.str(dataDict, "error_msg")
            }
            let truncated = String(message.prefix(40))
            rejection = (code, truncated)
            captures.append(MeHostCapture(
                host: host, httpStatus: response.statusCode,
                byteCount: data.count, topKeys: topKeys,
                rawBody: rawBody,
                outcome: .rejected(code: code,
                                    message: truncated),
                hasProfile: false, profileKey: nil,
                nickname: nil, note: ""))
        }
        if let rejection {
            return (.rejected(code: rejection.code,
                              message: rejection.message),
                    false, nil, captures)
        }
        return (.unreachable, false, nil, captures)
    }

    /// v86：/luna/pc/me 验证核心——判读口径见
    /// nativeMeCapture（v88 起本函数只剩转发，捕获丢
    /// 弃；老会话补拉昵称等非诊断调用面不变）。
    private func nativeMeCheck(
        cookieHeader: String
    ) async -> (verdict: WebLoginVerdict, hasProfile: Bool,
                nickname: String?) {
        let result = await nativeMeCapture(
            cookieHeader: cookieHeader)
        return (result.verdict, result.hasProfile,
                result.nickname)
    }

    /// v88：逐发落盘——一发捕获按候选/形状盖戳追加并
    /// 立即写盘（验证中途退出也不丢已发记录）；拿到
    /// HTTP 回包的发同时把回包原文整存 lastMeRaw、元
    /// 信息（时刻 · 主机 · 形状 · 候选 · HTTP · 字
    /// 节）存 lastMeRawMeta。
    private func recordMeAttempt(
        domain: String, name: String, valueLength: Int,
        shape: String, capture: MeHostCapture,
        into records: inout [QishuiMeAttemptRecord]
    ) {
        let now = Date()
        records.append(QishuiMeAttemptRecord(
            domain: domain, name: name,
            valueLength: valueLength, shape: shape,
            host: capture.host,
            httpStatus: capture.httpStatus ?? -1,
            byteCount: capture.byteCount,
            topKeys: capture.topKeys,
            verdict: capture.verdictText,
            at: Self.webLoginTimeText(now)))
        Self.persistWebLoginAttempts(records)
        if capture.httpStatus != nil {
            UserDefaults.standard.set(
                capture.rawBody,
                forKey: Self.webLoginRawDefaultsKey)
            let meta = Self.webLoginTimeText(now, full: true)
                + " · \(capture.host) · \(shape)"
                + " · \(domain)/\(name)"
                + " · HTTP \(capture.httpStatus ?? -1)"
                + " · \(capture.byteCount)B"
            UserDefaults.standard.set(
                meta, forKey: Self.webLoginRawMetaDefaultsKey)
        }
    }

    /// v88：/me 档案命中键——与 nativeMeHasProfile 同
    /// 判据同深度（data 内递归 ≤3 层），回首个命中的
    /// 键名供逐发判读标注；无命中回 nil。
    /// v90：data 无命中再认 my_info 形（见
    /// nativeMyInfoHasProfile），命中回 "(my_info)"——
    /// 逐发判读即「档案✓(my_info)」。
    private static func nativeProfileKey(
        root: [String: Any]
    ) -> String? {
        let data = QishuiJSON.obj(root, "data")
        if !data.isEmpty,
           let hit = nativeProfileKeyHit(in: data, depth: 0) {
            return hit
        }
        if nativeMyInfoHasProfile(root: root) {
            return "(my_info)"
        }
        return nil
    }

    /// v90：my_info 形档案判据——本路（api5-lq）的
    /// /luna/pc/me 回包把账号档案放在顶层 my_info（与
    /// data 平级）：v89 设备实证 HTTP 200、5836–5844
    /// 字节、顶键 [me_tab_sidebar, my_info, my_stats,
    /// status_code, status_info]，旧判据只搜 data 恒报
    /// 无档——请求全对、错在判读。my_info 内（递归 ≤3
    /// 层）须同时见身份键（uid / user_id / id / sec_uid）
    /// 与名字键（nickname / nick_name / screen_name /
    /// user_name / name）非空才算档案，防只有默认名的
    /// 游客形误认。
    private static func nativeMyInfoHasProfile(
        root: [String: Any]
    ) -> Bool {
        let myInfo = QishuiJSON.obj(root, "my_info")
        guard !myInfo.isEmpty else { return false }
        return nativeMyInfoIDHit(in: myInfo, depth: 0) != nil
            && nativeMyInfoNameHit(in: myInfo, depth: 0) != nil
    }

    /// my_info 内身份键递归搜索（≤3 层，含子字典与字典
    /// 数组）：uid / user_id / id / sec_uid 首个非空值
    /// （数值非 0），回字符串形供 uid 落盘复用。
    private static func nativeMyInfoIDHit(
        in dict: [String: Any], depth: Int
    ) -> String? {
        for key in ["uid", "user_id", "id", "sec_uid"] {
            if let text = dict[key] as? String,
               !text.isEmpty { return text }
            if let number = dict[key] as? NSNumber,
               number.int64Value != 0 {
                return number.stringValue
            }
        }
        guard depth < 3 else { return nil }
        for value in dict.values {
            if let sub = value as? [String: Any],
               let hit = nativeMyInfoIDHit(
                in: sub, depth: depth + 1) {
                return hit
            }
            if let subs = value as? [[String: Any]] {
                for sub in subs {
                    if let hit = nativeMyInfoIDHit(
                        in: sub, depth: depth + 1) {
                        return hit
                    }
                }
            }
        }
        return nil
    }

    /// my_info 内名字键递归搜索（≤3 层）：nickname /
    /// nick_name / screen_name / user_name / name 首个
    /// 非空值。
    private static func nativeMyInfoNameHit(
        in dict: [String: Any], depth: Int
    ) -> String? {
        for key in ["nickname", "nick_name", "screen_name",
                    "user_name", "name"] {
            if let text = dict[key] as? String,
               !text.isEmpty { return text }
        }
        guard depth < 3 else { return nil }
        for value in dict.values {
            if let sub = value as? [String: Any],
               let hit = nativeMyInfoNameHit(
                in: sub, depth: depth + 1) {
                return hit
            }
            if let subs = value as? [[String: Any]] {
                for sub in subs {
                    if let hit = nativeMyInfoNameHit(
                        in: sub, depth: depth + 1) {
                        return hit
                    }
                }
            }
        }
        return nil
    }

    private static func nativeProfileKeyHit(
        in dict: [String: Any], depth: Int
    ) -> String? {
        let keys = ["uid", "user_id", "id", "nickname",
                    "nick_name", "screen_name"]
        for key in keys {
            if let text = dict[key] as? String,
               !text.isEmpty { return key }
            if let number = dict[key] as? NSNumber,
               number.int64Value != 0 { return key }
        }
        guard depth < 3 else { return nil }
        for value in dict.values {
            if let sub = value as? [String: Any],
               let hit = nativeProfileKeyHit(
                in: sub, depth: depth + 1) {
                return hit
            }
            if let subs = value as? [[String: Any]] {
                for sub in subs {
                    if let hit = nativeProfileKeyHit(
                        in: sub, depth: depth + 1) {
                        return hit
                    }
                }
            }
        }
        return nil
    }

    /// v86：/me 昵称提取——data 内（递归 ≤3 层，与档案
    /// 判据同深）首个非空 nickname / nick_name /
    /// screen_name；无则 nil（设置行退「已登录」）。
    /// v90：data 无果再取 my_info 名字键（本路真形）。
    private static func nativeProfileNickname(
        root: [String: Any]
    ) -> String? {
        let data = QishuiJSON.obj(root, "data")
        if !data.isEmpty,
           let hit = nativeNicknameHit(in: data, depth: 0) {
            return hit
        }
        let myInfo = QishuiJSON.obj(root, "my_info")
        guard !myInfo.isEmpty else { return nil }
        return nativeMyInfoNameHit(in: myInfo, depth: 0)
    }

    private static func nativeNicknameHit(
        in dict: [String: Any], depth: Int
    ) -> String? {
        for key in ["nickname", "nick_name", "screen_name"] {
            if let text = dict[key] as? String,
               !text.isEmpty { return text }
        }
        guard depth < 3 else { return nil }
        for value in dict.values {
            if let sub = value as? [String: Any],
               let hit = nativeNicknameHit(
                in: sub, depth: depth + 1) {
                return hit
            }
            if let subs = value as? [[String: Any]] {
                for sub in subs {
                    if let hit = nativeNicknameHit(
                        in: sub, depth: depth + 1) {
                        return hit
                    }
                }
            }
        }
        return nil
    }

    /// v86：/luna/pc/me 档案判据——data 内（递归 ≤3 层，
    /// 含子字典与字典数组）见 uid / user_id / id /
    /// nickname / nick_name / screen_name 任一非空（数
    /// 值须非 0）即有档案。只有 status_info 的空信封
    /// data 缺失、恒 false。
    /// v90：data 无命中再认顶层 my_info 形（见
    /// nativeMyInfoHasProfile，本路真形）。
    private static func nativeMeHasProfile(
        root: [String: Any]
    ) -> Bool {
        let data = QishuiJSON.obj(root, "data")
        if !data.isEmpty,
           nativeProfileHit(in: data, depth: 0) {
            return true
        }
        return nativeMyInfoHasProfile(root: root)
    }

    private static func nativeProfileHit(
        in dict: [String: Any], depth: Int
    ) -> Bool {
        let keys = ["uid", "user_id", "id", "nickname",
                    "nick_name", "screen_name"]
        for key in keys {
            if let text = dict[key] as? String,
               !text.isEmpty { return true }
            if let number = dict[key] as? NSNumber,
               number.int64Value != 0 { return true }
        }
        guard depth < 3 else { return false }
        for value in dict.values {
            if let sub = value as? [String: Any],
               nativeProfileHit(in: sub, depth: depth + 1) {
                return true
            }
            if let subs = value as? [[String: Any]] {
                for sub in subs where nativeProfileHit(
                    in: sub, depth: depth + 1) {
                    return true
                }
            }
        }
        return false
    }

    /// v74：网页登录验证结果记进粘性收藏探针尾（随
    /// lastCollectionProbe 的 didSet 落盘）；同结果连记
    /// 只留一条，避免自动轮询把探针刷长。v80：未认
    /// 分两式留原话——「网页登录[未认 code=<码> <消
    /// 息>]」（消息截断 40 字、无消息只留码）与「网
    /// 页登录[未认 网络]」；成功式不变。
    private func noteWebLoginProbe(_ verdict: WebLoginVerdict) {
        let segment: String
        switch verdict {
        case .ok:
            segment = "网页登录[验证通]"
        case .rejected(let code, let message):
            segment = message.isEmpty
                ? "网页登录[未认 code=\(code)]"
                : "网页登录[未认 code=\(code) \(message)]"
        case .unreachable:
            segment = "网页登录[未认 网络]"
        case .noProfile:
            segment = "网页登录[未认 me无档]"
        }
        if lastCollectionProbe.isEmpty {
            lastCollectionProbe = segment
        } else if !lastCollectionProbe.hasSuffix(segment) {
            lastCollectionProbe += " \(segment)"
        }
    }

    private func setPassportLoggedIn(_ value: Bool) {
        if Thread.isMainThread {
            passportLoggedIn = value
        } else {
            Task { @MainActor [weak self] in
                self?.passportLoggedIn = value
            }
        }
    }

    /// passport / 原生面专用裸请求：不走 http() 的 err_no
    /// 判读（passport 的 error_code 语义完全不同——7 是限
    /// 流、5 是码过期，绝不能套开放面的登录失效码集），返
    /// 回原始 Data + HTTP 响应供手动收 Set-Cookie；系统
    /// Cookie 罐关掉（httpShouldHandleCookies=false），全
    /// 靠 passportJar 手工进出。
    private func passportRawRequest(
        url: URL, method: String,
        headers: [String: String], body: Data? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = body
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw QishuiError.server(
                "汽水音乐网络请求失败（\(error.localizedDescription)）")
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw QishuiError.server("汽水音乐响应异常")
        }
        return (data, httpResponse)
    }

    /// 把一发响应的 Set-Cookie 合并进本次登录的罐（同名
    /// 覆盖；空值不收）。
    private func mergePassportCookies(from response: HTTPURLResponse) {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                fields[key] = value
            }
        }
        let cookies = HTTPCookie.cookies(
            withResponseHeaderFields: fields,
            for: response.url ?? URL(string: "https://api.qishui.com")!)
        for cookie in cookies where !cookie.value.isEmpty {
            passportJar[cookie.name] = cookie.value
        }
    }

    /// 罐 → Cookie 头串（键排序拼，与 LoginService 的
    /// cookieHeader 同口径）。
    private func passportCookieString() -> String {
        passportJar
            .map { "\($0.key)=\($0.value)" }.sorted()
            .joined(separator: "; ")
    }

    private var passportHasSession: Bool {
        Self.passportSessionKeys.contains {
            !(passportJar[$0] ?? "").isEmpty
        }
    }

    /// passport 两请求的浏览器形请求头（照 ly passport.js
    /// 的 passportHeaders：www.qishui.com 的 XHR 形态）。
    private func passportHeaders(withJar: Bool) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            "Origin": "https://www.qishui.com",
            "Referer": "https://www.qishui.com/",
            "Content-Type": "application/x-www-form-urlencoded",
            "X-Tt-Passport-Trace-Id": passportTraceID,
        ]
        if withJar, !passportJar.isEmpty {
            headers["Cookie"] = passportCookieString()
        }
        return headers
    }

    /// 取码结果：轮询 token + 二维码内容串 + 回退链接
    /// （v73：qrcode 缺失时页面用 qrcode_index_url /
    /// web_url 作文本生成二维码）。
    struct PassportQR {
        let token: String
        let content: String
        let fallbackContent: String
    }

    /// v73：取码失败短摘——HTTP 状态 + error_code +
    /// 服务端原文，整体截断约 80 字，随错误透到页面
    /// 失败文案，不再只有一句「生成失败」。
    private static func passportCreateExcerpt(
        data: Data, httpStatus: Int, errorCode: Int64
    ) -> String {
        var parts = ["HTTP \(httpStatus)"]
        if errorCode != 0 {
            parts.append("error_code=\(errorCode)")
        }
        let message = serverMessageSummary(data: data)
        if !message.isEmpty { parts.append(message) }
        return String(parts.joined(separator: " · ").prefix(80))
    }

    /// passport 取码（GET /passport/web/get_qrcode/，
    /// human 档最小 query、不带 a_bogus——照 ly passport
    /// .js 默认档，作者注 signed 档对 passport 往往更差）。
    /// 响应 Set-Cookie 先入罐，轮询带罐续话。
    func passportStartLogin() async throws -> PassportQR {
        passportJar = [:]
        passportTraceID = (0..<8).map { _ in
            String(Int.random(in: 0...15), radix: 16)
        }.joined()
        let urlString = "https://api.qishui.com/passport/web/get_qrcode/"
            + "?passport_jssdk_version=2.4.13&passport_jssdk_type=normal"
            + "&is_from_ttaccountsdk=1&aid=386088"
            + "&next=https%3A%2F%2Fapi.qishui.com"
        guard let url = URL(string: urlString) else {
            throw QishuiError.server("汽水音乐请求地址构造失败")
        }
        let (data, response) = try await passportRawRequest(
            url: url, method: "GET",
            headers: passportHeaders(withJar: false))
        mergePassportCookies(from: response)
        guard (200..<300).contains(response.statusCode) else {
            var failCode: Int64 = 0
            if let json = QishuiJSON.parse(data) {
                failCode = QishuiJSON.num(
                    QishuiJSON.obj(json, "data"), "error_code")
                if failCode == 0 {
                    failCode = QishuiJSON.num(json, "error_code")
                }
            }
            throw QishuiError.server(
                "汽水原生取码失败："
                + Self.passportCreateExcerpt(
                    data: data,
                    httpStatus: response.statusCode,
                    errorCode: failCode))
        }
        guard let payload = QishuiJSON.parse(data) else {
            throw QishuiError.server("汽水音乐数据格式有误")
        }
        let payloadData = QishuiJSON.obj(payload, "data")
        let root = payloadData.isEmpty ? payload : payloadData
        // error_code 判读与轮询同口径：data 层优先、顶层次之。
        var errorCode = QishuiJSON.num(payloadData, "error_code")
        if errorCode == 0 {
            errorCode = QishuiJSON.num(payload, "error_code")
        }
        let token = QishuiJSON.str(root, "token")
        let content = QishuiJSON.str(root, "qrcode")
        var fallback = QishuiJSON.str(root, "qrcode_index_url")
        if fallback.isEmpty {
            fallback = QishuiJSON.str(root, "web_url")
        }
        guard errorCode == 0, !token.isEmpty,
              !content.isEmpty || !fallback.isEmpty else {
            throw QishuiError.server(
                "汽水原生取码失败："
                + Self.passportCreateExcerpt(
                    data: data,
                    httpStatus: response.statusCode,
                    errorCode: errorCode))
        }
        return PassportQR(
            token: token, content: content,
            fallbackContent: fallback)
    }

    /// v96：PC 码型探针（诊断专用，用户拍板的最后一查）——
    /// 逐字复刻 Mineradio 2.2.0 createQishuiPcQrLogin 的取码
    /// 请求（qishuiPcPassportParams 参数序 + qishuiPassport
    /// Headers 全套头；create 传 cookieText='' 故无 Cookie、
    /// 无 csrf 头），与 2026-12-01 VM 实验 §6 的逐字发只差
    /// 出口（手机网络 vs 机房 IP）。只判码型：is_frontier
    /// ==true 或 qrcode_index_url 不含 sdk-next →「真码」，
    /// 否则「落地页码」。纯取数：不调 mergePassportCookies
    /// （回包 Set-Cookie 直接丢弃）、不读罐、不落任何凭证、
    /// 不动登录态，可反复调用。结论同步落 lastPcCodeProbe。
    func probePcQrCodeType() async -> String {
        let deviceID = String(
            Int64(Date().timeIntervalSince1970 * 1000))
        let installID = String((Int64(deviceID) ?? 0) + 1)
        let traceID = (0..<8).map { _ in
            String(Int.random(in: 0...15), radix: 16)
        }.joined()
        // 参数序照 qishuiPcPassportParams 的对象插入序，尾接
        // create 的 extra（next/need_logo/need_short_url/
        // is_frontier）；QISHUI_PC_FIXED 的 region 组不在取码
        // 参数内（以代码为准，不发）。
        let query = [
            "passport_jssdk_version=2.4.13",
            "passport_jssdk_type=normal",
            "is_from_ttaccountsdk=1",
            "aid=386088",
            "language=zh",
            "account_sdk_source=web",
            "p_js_v=2.4.13",
            "p_js_t=pro",
            "p_zt=3.3.5",
            "p_ver=1.0.29",
            "request_host=app%3A%2F%2Fresources",
            "p_bd=1.0.0.41",
            "biz_trace_id=\(traceID)",
            "is_new_login=1",
            "is_from_iesaccountsaas=1",
            "device_id=\(deviceID)",
            "install_id=\(installID)",
            "did=\(deviceID)",
            "iid=\(installID)",
            "device_platform=PC",
            "version_code=3.3.0",
            "next=https%3A%2F%2Fapi.qishui.com",
            "need_logo=false",
            "need_short_url=false",
            "is_frontier=true",
        ].joined(separator: "&")
        // 头照 qishuiPassportHeaders('', …)：bd-ticket-guard
        // 四头为写死值（ree-public-key 用 Mineradio 原文）。
        let headers: [String: String] = [
            "Accept": "application/json,text/javascript",
            "Content-Type": "application/x-www-form-urlencoded",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) SodaMusic/3.1.0 Chrome/136.0.7103.59 Electron/36.4.0-rs.22.release.main.1 TTElectron/36.4.0-rs.22.release.main.1 Safari/537.36",
            "Referer": "app://resources/",
            "sec-ch-ua": "\"Not.A/Brand\";v=\"99\", \"Chromium\";v=\"136\"",
            "sec-ch-ua-mobile": "?0",
            "sec-ch-ua-platform": "\"Windows\"",
            "bd-ticket-guard-version": "2",
            "bd-ticket-guard-iteration-version": "2",
            "bd-ticket-guard-ree-public-key": "BAnIxKL96Jby5x+Um9i7HZ2c8O6lfZJRxm6yk73Mqcr06l2qIw2iqu2Mtm3U/6OI98usukA9dqxUlsctVWK9rKA=",
            "bd-ticket-guard-server-cert-sn": "0",
            "X-Tt-Passport-Trace-Id": traceID,
        ]
        let verdict: String
        if let url = URL(string: "https://api.qishui.com"
            + "/passport/web/get_qrcode/?" + query) {
            do {
                let (data, response) = try await passportRawRequest(
                    url: url, method: "GET", headers: headers)
                if let json = QishuiJSON.parse(data) {
                    let payloadData = QishuiJSON.obj(json, "data")
                    let root = payloadData.isEmpty ? json : payloadData
                    var errorCode = QishuiJSON.num(
                        payloadData, "error_code")
                    if errorCode == 0 {
                        errorCode = QishuiJSON.num(json, "error_code")
                    }
                    let frontier = QishuiJSON.bool(root, "is_frontier")
                    var indexURL = QishuiJSON.str(
                        root, "qrcode_index_url")
                    if indexURL.isEmpty {
                        indexURL = QishuiJSON.str(root, "qrcodeIndexUrl")
                    }
                    let isReal = frontier
                        || (!indexURL.isEmpty
                            && !indexURL.contains("sdk-next"))
                    let marker: String
                    if let host = URL(string: indexURL)?.host {
                        marker = host + (indexURL.contains("sdk-next")
                            ? "/sdk-next" : "")
                    } else {
                        marker = indexURL.isEmpty ? "无码址" : "码址异常"
                    }
                    verdict = "PC码型[\(isReal ? "真码" : "落地页码")"
                        + " err\(errorCode) frontier=\(frontier)"
                        + " \(marker) HTTP\(response.statusCode)]"
                } else {
                    verdict = "PC码型[回包非JSON"
                        + " HTTP\(response.statusCode) \(data.count)B]"
                }
            } catch {
                verdict = "PC码型[请求失败 "
                    + "\(String(error.localizedDescription.prefix(40)))]"
            }
        } else {
            verdict = "PC码型[地址构造失败]"
        }
        let line = String(verdict.prefix(120))
        lastPcCodeProbe = line
        return line
    }

    /// 轮询一轮的结论（页面据此驱动状态与节奏：间隔
    /// ≥3.5 秒、backoff 时退避约 55 秒后自动继续）。
    enum PassportPollOutcome {
        case waiting(String)
        case scanned(String)
        case backoff(String)
        case verifyNeeded(String)
        case expired(String)
        case failed(String)
        case success
    }

    /// passport 轮询一轮（POST /passport/web/check_
    /// qrconnect/，表单 body 照 ly buildCheckQrBody）。
    /// 每轮先合并 Set-Cookie 与 data/payload 顶层的会话
    /// 字段进罐，罐中出现会话键即落 Keychain 并报成功。
    func passportPollLogin(
        token: String
    ) async throws -> PassportPollOutcome {
        let urlString = "https://api.qishui.com/passport/web/check_qrconnect/"
            + "?passport_jssdk_version=2.4.13&passport_jssdk_type=normal"
            + "&is_from_ttaccountsdk=1&aid=386088"
        guard let url = URL(string: urlString) else {
            throw QishuiError.server("汽水音乐请求地址构造失败")
        }
        let bodyText = "need_logo=false&need_short_url=false"
            + "&is_frontier=true&token=\(Self.formEncode(token))"
            + "&is_new_login=1&next=https%3A%2F%2Fapi.qishui.com"
        let (data, response) = try await passportRawRequest(
            url: url, method: "POST",
            headers: passportHeaders(withJar: true),
            body: Data(bodyText.utf8))
        mergePassportCookies(from: response)
        guard let payload = QishuiJSON.parse(data) else {
            throw QishuiError.server("汽水音乐数据格式有误")
        }
        let payloadData = QishuiJSON.obj(payload, "data")
        // data / payload 顶层若直接下发会话字段，一并入罐
        // （照 ly auth.js 的收割口径）。
        for container in [payloadData, payload] {
            for key in Self.passportSessionKeys {
                let value = QishuiJSON.str(container, key)
                if !value.isEmpty { passportJar[key] = value }
            }
        }
        if passportHasSession {
            savePassportCookie(passportCookieString())
            return .success
        }
        let status = QishuiJSON.str(payloadData, "status").lowercased()
        var errorCode = QishuiJSON.num(payloadData, "error_code")
        if errorCode == 0 {
            errorCode = QishuiJSON.num(payload, "error_code")
        }
        let accountFlow = QishuiJSON.str(
            payloadData, "account_flow").lowercased()
        var desc = QishuiJSON.str(payloadData, "description")
        if desc.isEmpty { desc = QishuiJSON.str(payload, "description") }
        if desc.isEmpty { desc = QishuiJSON.str(payloadData, "message") }
        if desc.isEmpty { desc = QishuiJSON.str(payload, "message") }
        // 限流：不判死，页面退避约 55 秒后自动继续。
        if errorCode == 7 || desc.contains("频繁")
            || desc.contains("稍后再试")
            || desc.lowercased().contains("rate")
            || desc.lowercased().contains("frequent") {
            return .backoff(desc.isEmpty ? "访问太频繁" : desc)
        }
        // 扫码后还要短信验证：此路暂不支持，明示停轮询。
        if accountFlow == "verify" || errorCode == 2046 {
            return .verifyNeeded(desc.isEmpty ? "扫码后需要短信验证" : desc)
        }
        if status.contains("expired") || status.contains("timeout")
            || errorCode == 5 {
            return .expired(desc.isEmpty ? "二维码已过期" : desc)
        }
        if status == "error" || status == "failed" {
            return .failed(desc.isEmpty ? "登录失败" : desc)
        }
        if status.contains("confirm") {
            // 手机已确认但罐里还没会话：data 带 redirect_
            // url 时跟随一次（带罐）再合并判一次（照 ly）。
            let redirect = QishuiJSON.str(payloadData, "redirect_url")
            if redirect.hasPrefix("http"),
               let redirectURL = URL(string: redirect),
               let followed = try? await passportRawRequest(
                   url: redirectURL, method: "GET",
                   headers: passportHeaders(withJar: true)) {
                mergePassportCookies(from: followed.response)
                if passportHasSession {
                    savePassportCookie(passportCookieString())
                    return .success
                }
            }
            return .scanned("手机已确认，正在等待下发登录态…")
        }
        if status.contains("scan") {
            return .scanned("已扫码，请在手机上确认")
        }
        return .waiting(desc.isEmpty ? "等待扫码…" : desc)
    }

    // MARK: - v79 原生 Web 形态请求构造（Mineradio 定案形态，四路共用）

    /// 官方 PC 客户端 Electron UA（Mineradio
    /// qishuiWebHeaders 逐字）。
    private static let nativeWebUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) SodaMusic/3.1.0 Chrome/136.0.7103.59 Electron/36.4.0-rs.22.release.main.1 TTElectron/36.4.0-rs.22.release.main.1 Safari/537.36"

    /// 读主机序：api5-lq 先、api 退后（Mineradio
    /// QISHUI_WEB_API_BASES）；写只用 api.qishui.com。
    private static let nativeReadHosts =
        ["api5-lq.qishui.com", "api.qishui.com"]
    /// v81：原生拉专用主机序——Mineradio library 读法
    /// bases 只用 api.qishui.com 一家；此处 api 为主、
    /// api5-lq 兜底。仅 nativeLikedSongs 用，验证
    ///（nativeEnvelopeValid）仍走 nativeReadHosts。
    private static let nativeFetchHosts =
        ["api.qishui.com", "api5-lq.qishui.com"]
    private static let nativeWriteHost = "api.qishui.com"

    /// 从存量 Cookie 串（全罐）里摘 sessionid 的值
    /// （缺失则 sessionid_ss），拼 Mineradio 的单枚
    /// Cookie 头 `sessionid=<值>;`——存全罐、发只摘
    /// 这一枚（发全罐会触发风控，其代码注释明示）。
    /// 摘不到返回 nil（该原生调用按无凭证失败）。
    private static func nativeSessionCookieHeader(
        from jar: String
    ) -> String? {
        for key in ["sessionid", "sessionid_ss"] {
            let pattern = "(?:^|;\\s*)\(key)=([^;]+)"
            guard let regex = try? NSRegularExpression(
                pattern: pattern) else { continue }
            let range = NSRange(jar.startIndex..., in: jar)
            guard let match = regex.firstMatch(
                    in: jar, range: range),
                  let valueRange = Range(
                    match.range(at: 1), in: jar) else {
                continue
            }
            let value = String(jar[valueRange])
                .trimmingCharacters(in: .whitespaces)
            if !value.isEmpty {
                return "sessionid=\(value);"
            }
        }
        return nil
    }

    /// v103：从 nativeSessionCookieHeader 的成品头
    /// （`sessionid=<值>;`）反摘值本体——摘值正则
    /// 为 [^;]+，值内绝无分号，去掉固定前缀与尾分
    /// 号即是原值。供 WebView 通道把胜者 sessionid
    /// 写成 cookie 用（既有拼头函数零改动）。
    private static func sessionIDValue(
        fromHeader header: String
    ) -> String? {
        guard header.hasPrefix("sessionid="),
              header.hasSuffix(";") else { return nil }
        let value = String(
            header.dropFirst("sessionid=".count).dropLast())
        return value.isEmpty ? nil : value
    }

    /// v104：从存量 Cookie 串（全罐）按名摘单枚值——
    /// 与 nativeSessionCookieHeader 同正则口径
    /// （`(?:^|;\s*)名=([^;]+)`，锚定在串首或分号后，
    /// sessionid 与 sessionid_ss 前缀不会互串）。供
    /// WebView 通道源一逐名摘罐内 cookie 集用；摘不到
    /// 或空值返回 nil（该枚不写仓）。
    private static func cookieValue(
        in jar: String, name: String
    ) -> String? {
        let pattern = "(?:^|;\\s*)\(name)=([^;]+)"
        guard let regex = try? NSRegularExpression(
            pattern: pattern) else { return nil }
        let range = NSRange(jar.startIndex..., in: jar)
        guard let match = regex.firstMatch(
                in: jar, range: range),
              let valueRange = Range(
                match.range(at: 1), in: jar) else {
            return nil
        }
        let value = String(jar[valueRange])
            .trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// Web 形态 URL：query 恰四项（aid / app_name /
    /// device_platform=web / channel=pc_web，照
    /// Mineradio qishuiWebCommonParams）+ 端点附加
    /// 项。绝不带 device_id / iid / fp——music.
    /// douyin.com 的 web sessionid 配 windows 参数
    /// 必被拒（ERR_REQUEST_FORBIDDEN，Mineradio
    /// 代码警告）。
    private func nativeWebURL(
        host: String, path: String,
        extra: [(String, String)] = []
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        var items = [
            URLQueryItem(name: "aid", value: "386088"),
            URLQueryItem(name: "app_name", value: "luna_pc"),
            URLQueryItem(name: "device_platform", value: "web"),
            URLQueryItem(name: "channel", value: "pc_web"),
        ]
        for (name, value) in extra {
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items
        return components.url
    }

    /// Web 形态请求头：sessionid 一枚 + Electron UA +
    /// Accept / Content-Type；POST 另加 Referer
    /// https://www.qishui.com/（Mineradio
    /// qishuiWebHeaders 逐项）。luna/pc 全程无签名头。
    private static func nativeWebHeaders(
        cookieHeader: String, isPost: Bool
    ) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": nativeWebUA,
            "Accept": "application/json,text/plain,*/*",
            "Content-Type": "application/json; charset=utf-8",
            "Cookie": cookieHeader,
        ]
        if isPost {
            headers["Referer"] = "https://www.qishui.com/"
        }
        return headers
    }

    /// v93：PC 客户端形态主机序——Mineradio
    /// QISHUI_WEB_API_BASES：api5-lq 先、api 退后
    /// （与原生拉 Web 形态的 nativeFetchHosts 相反，
    /// 只 PC 轮转用）。
    private static let pcAppFetchHosts =
        ["api5-lq.qishui.com", "api.qishui.com"]

    /// v93：PC 客户端形态 URL——Mineradio
    /// qishuiPcAppParams 逐项 + 端点附加项（集合端点
    /// 为 cursor / count）：device_id 为本轮毫秒时间
    /// 串、iid = device_id+1、fp = device_id。/me 吃
    /// Web 形态、集合端点疑只认这套 PC 形态（v92 设
    /// 备实证 Web 形状全候选 × 双主机 × 胜者形状恒
    /// 回 106 字节空信封；Mineradio 唯一在野实现读
    /// 集合也只走 PC 形态，从不走 Web 形态）。
    private func nativePcAppURL(
        host: String, path: String, deviceID: String,
        extra: [(String, String)] = []
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        var items = [
            URLQueryItem(name: "aid", value: "386088"),
            URLQueryItem(name: "app_name", value: "luna_pc"),
            URLQueryItem(name: "region", value: "cn"),
            URLQueryItem(name: "geo_region", value: "cn"),
            URLQueryItem(name: "os_region", value: "cn"),
            URLQueryItem(name: "sim_region", value: ""),
            URLQueryItem(name: "device_id", value: deviceID),
            URLQueryItem(name: "cdid", value: ""),
            URLQueryItem(
                name: "iid", value: pcAppInstallID(deviceID)),
            URLQueryItem(name: "version_name", value: "3.3.0"),
            URLQueryItem(name: "version_code", value: "30030000"),
            URLQueryItem(name: "channel", value: "official"),
            URLQueryItem(name: "build_mode", value: "master"),
            URLQueryItem(name: "network_carrier", value: ""),
            URLQueryItem(name: "ac", value: "wifi"),
            URLQueryItem(
                name: "tz_name", value: "Asia/Shanghai"),
            URLQueryItem(name: "resolution", value: ""),
            URLQueryItem(
                name: "device_platform", value: "windows"),
            URLQueryItem(name: "device_type", value: "Windows"),
            URLQueryItem(
                name: "os_version", value: "Windows 11"),
            URLQueryItem(name: "fp", value: deviceID),
        ]
        for (name, value) in extra {
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items.filter { !($0.value ?? "").isEmpty }
        return components.url
    }

    /// iid = device_id + 1（13 位毫秒串在 Int64 内
    /// 安全，与 passportInstallID 的 16 位设备号无
    /// 关——PC 形态的 device_id 是每轮现生成的时间
    /// 串，照 Mineradio 原样）。
    private func pcAppInstallID(_ deviceID: String) -> String {
        String((Int64(deviceID) ?? 0) + 1)
    }

    /// v93：PC 客户端形态请求头——Mineradio
    /// qishuiWebHeaders(pcApp) 逐项：LunaPC UA + 三
    /// 枚 x-luna 头；Cookie 仍只发 sessionid 一枚。
    private static func nativePcAppHeaders(
        cookieHeader: String
    ) -> [String: String] {
        [
            "Accept": "application/json,text/plain,*/*",
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "LunaPC/3.3.0(359450208)",
            "x-luna-background-type": "foreground",
            "x-luna-is-background-req": "0",
            "x-luna-is-local-user": "1",
            "Cookie": cookieHeader,
        ]
    }

    /// v87：原生面统一凭证头——候选定序首位（v86 候选制
    /// 的胜者已由 orderedSessionCandidates 置顶）→ 存量
    /// 整罐摘 sessionid → 传入罐摘头。全原生面（拉取 /
    /// 搜索 / 取址 / 歌词 / 歌单 / 写路）共用这一口；全
    /// 无返回 nil（调用方按无凭证失败）。
    /// v88：先按胜者形状复刻——S3 胜出回存量整罐全量
    /// （验证落盘的那罐即胜出罐）；S2 胜出回胜者值 +
    /// 同域 sessionid_ss；S1 / 无形状记走旧口径。
    static func nativeWinningCookieHeader(
        fallbackJar: String? = nil
    ) -> String? {
        if sessionWinnerShape == "S3",
           let jar = loadPassportCookie(), !jar.isEmpty {
            return jar
        }
        let candidates = orderedSessionCandidates(
            loadSessionCandidates())
        if let first = candidates.first {
            if sessionWinnerShape == "S2",
               let ss = sessionSSValue(
                for: first, in: candidates) {
                return "sessionid=\(first.value);"
                    + " sessionid_ss=\(ss);"
            }
            return "sessionid=\(first.value);"
        }
        if let jar = loadPassportCookie(),
           let header = nativeSessionCookieHeader(from: jar) {
            return header
        }
        if let fallbackJar,
           let header = nativeSessionCookieHeader(
            from: fallbackJar) {
            return header
        }
        return nil
    }

    /// v87：本实例的原生凭证头（胜者口径）。
    private var nativeHeader: String? {
        Self.nativeWinningCookieHeader(fallbackJar: passportCookie)
    }

    /// v87：原生面信封业务码判读（与 nativeFetchAttempt
    /// 同口径：顶层 / data 层 error_code / err_no /
    /// status_code 任一非 0 即业务失败，回该码；全 0 回 0）。
    private static func nativeEnvelopeError(
        _ root: [String: Any]
    ) -> Int64 {
        let dataDict = QishuiJSON.obj(root, "data")
        for key in ["error_code", "err_no", "status_code"] {
            let value = QishuiJSON.num(root, key) != 0
                ? QishuiJSON.num(root, key)
                : QishuiJSON.num(dataDict, key)
            if value != 0 { return value }
        }
        return 0
    }

    /// v87：原生 GET（Mineradio qishuiWebRequestJson 同
    /// 形态：胜者 sessionid 单枚 + 四 web 参数 + Electron
    /// UA；读主机 api 先、api5-lq 兜底——网络 / 非 2xx /
    /// 不可解析 / 信封非 0 换下一家，全败抛最后一因）。
    private func nativeGET(
        path: String, extra: [(String, String)] = [], cookieOverride: String? = nil
    ) async throws -> [String: Any] {
        guard let cookieHeader = cookieOverride ?? nativeHeader else {
            throw QishuiError.server("汽水原生登录凭证缺 sessionid")
        }
        var lastError: Error = QishuiError.server(
            "汽水音乐请求地址构造失败")
        for host in Self.nativeFetchHosts {
            guard let url = nativeWebURL(
                host: host, path: path, extra: extra) else {
                continue
            }
            do {
                let (data, response) = try await passportRawRequest(
                    url: url, method: "GET",
                    headers: Self.nativeWebHeaders(
                        cookieHeader: cookieHeader, isPost: false))
                guard (200..<300).contains(response.statusCode) else {
                    Self.lastRawPeek = Self.rawPeekSummary(
                        status: response.statusCode, data: data)
                    // v101：摘录同写（root 尽力解析），供搜索附原文。
                    Self.lastNativeRawExcerpt = Self.rawExcerptText(
                        data: data, root: QishuiJSON.parse(data))
                    throw QishuiError.server(
                        "汽水音乐暂时无法连接 (HTTP \(response.statusCode))")
                }
                guard let root = QishuiJSON.parse(data) else {
                    Self.lastRawPeek = Self.rawPeekSummary(
                        status: response.statusCode, data: data)
                    // v101：解析失败正是要读原文的一口（顶键记 -）。
                    Self.lastNativeRawExcerpt = Self.rawExcerptText(
                        data: data, root: nil)
                    throw QishuiError.server("汽水音乐数据格式有误")
                }
                // v101：解析成功（含信封码非 0）同样留摘录，
                // 搜索 0 结果 / 信封码抛错时可附。
                Self.lastNativeRawExcerpt = Self.rawExcerptText(
                    data: data, root: root)
                let code = Self.nativeEnvelopeError(root)
                if code != 0 {
                    throw QishuiError.server(
                        "汽水音乐服务异常（err \(code)）")
                }
                return root
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    private func nativePCRequest(
        path: String, cookieHeader: String, extra: [(String, String)] = [],
        body: [String: Any]? = nil, acceptsEmptyWriteReply: Bool = false
    ) async throws -> [String: Any] {
        guard let sessionID = Self.cookieValue(in: cookieHeader, name: "sessionid")
                ?? Self.cookieValue(in: cookieHeader, name: "sessionid_ss"),
              let url = nativePcAppURL(
                host: Self.nativeWriteHost, path: path,
                deviceID: passportDeviceID, extra: extra) else {
            throw QishuiError.server("汽水官网会话缺少有效登录信息")
        }
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        var headers = Self.nativePcAppHeaders(cookieHeader: "sessionid=\(sessionID);")
        if payload != nil, path.hasPrefix("/luna/pc/me/collection/") {
            headers["Referer"] = "https://www.qishui.com/"
        }
        let (data, response) = try await passportRawRequest(
            url: url, method: payload == nil ? "GET" : "POST",
            headers: headers, body: payload)
        guard (200..<300).contains(response.statusCode) else {
            throw QishuiError.server("汽水 PC 接口 HTTP \(response.statusCode)")
        }
        if data.isEmpty, payload != nil, acceptsEmptyWriteReply {
            return [:]
        }
        guard let root = QishuiJSON.parse(data), !root.isEmpty else {
            let contentType = response.mimeType ?? ""
            let format = data.isEmpty ? "空响应" : (contentType == "text/html" ? "HTML" : "无有效 JSON")
            throw QishuiError.server("汽水 PC 接口格式异常（HTTP \(response.statusCode)，\(format)，\(data.count) 字节）")
        }
        let code = Self.nativeEnvelopeError(root)
        guard code == 0 else {
            let data = QishuiJSON.obj(root, "data")
            let info = QishuiJSON.obj(root, "status_info")
            let nestedInfo = QishuiJSON.obj(data, "status_info")
            var messages: [String] = []
            for object in [info, nestedInfo, root, data] {
                messages.append(QishuiJSON.str(object, "status_msg"))
                messages.append(QishuiJSON.str(object, "message"))
            }
            let description = messages.joined(separator: " ").lowercased()
            let category: String
            if ["登录", "授权", "session", "login", "token"].contains(where: { description.range(of: $0) != nil }) {
                category = "（登录或授权）"
            } else if ["参数", "param", "argument"].contains(where: { description.range(of: $0) != nil }) {
                category = "（请求参数）"
            } else if ["权限", "permission", "forbidden"].contains(where: { description.range(of: $0) != nil }) {
                category = "（权限）"
            } else {
                category = ""
            }
            throw QishuiError.server("汽水 PC 接口业务码 \(code)\(category)")
        }
        return root
    }

    private static func favoriteFailureSummary(_ error: Error) -> String {
        if error is CancellationError { return "已取消" }
        guard let error = error as? QishuiError else { return "请求失败" }
        switch error {
        case .loginExpired, .tokenExchangeFailed:
            return "授权失效"
        case .accessTokenInvalid(let code):
            return "访问令牌错误 \(code)"
        case .server(let message)
            where message.hasPrefix("汽水 PC 接口")
                || message == "汽水网页登录与当前扫码账号无法核对"
                || message == "汽水官网会话缺少有效登录信息":
            return message
        default:
            return "请求失败"
        }
    }

    private func matchingNativeCollection(record: QishuiRecord) async throws -> [Song]? {
        guard let header = nativeHeader,
              await acceptsWebAccount(header: header, scanUID: record.uid) else { return nil }

        var songs: [Song] = []
        var seenCursors = Set<String>()
        var cursor = ""
        while seenCursors.count < 500, seenCursors.insert(cursor).inserted {
            try Task.checkCancellation()
            let root = try await nativePCRequest(
                path: "/luna/pc/me/collection/mixed", cookieHeader: header,
                extra: [("cursor", cursor), ("count", "50")])
            let data = QishuiJSON.obj(root, "data")
            let source = data.isEmpty ? root : data
            var entries = collectionEntriesAll(from: source)
            if entries.isEmpty {
                Self.allDictArrays(in: source, depth: 0, into: &entries)
            }
            for entry in entries {
                _ = appendTracks(fromCollectionEntry: entry, into: &songs)
            }
            var next = QishuiJSON.str(source, "next_cursor")
            if next.isEmpty { next = QishuiJSON.str(source, "nextCursor") }
            if next.isEmpty { next = QishuiJSON.str(root, "next_cursor") }
            if next.isEmpty { next = QishuiJSON.str(root, "nextCursor") }
            let hasMore = [source, root].contains {
                QishuiJSON.bool($0, "has_more") || QishuiJSON.bool($0, "hasMore")
            }
            if next.isEmpty || next == cursor {
                if hasMore { throw QishuiError.server("汽水官网收藏分页未完成") }
                var seen = Set<String>()
                return songs.filter { seen.insert($0.id).inserted }
            }
            cursor = next
        }
        throw QishuiError.server("汽水官网收藏分页未完成")
    }

    /// v87：原生 POST（写主机 api.qishui.com 单发，
    /// Mineradio qishuiPcPostJson 同形态：JSON body +
    /// Referer）。只判 HTTP 与可解析性，业务码留调用方
    /// 读（写路口径：回包留痕、err 记账，与现行
    /// nativeAdd/Delete 一致）。
    private func nativePOST(
        path: String, body: [String: Any]
    ) async throws -> [String: Any] {
        guard let cookieHeader = nativeHeader else {
            throw QishuiError.server("汽水原生登录凭证缺 sessionid")
        }
        guard let url = nativeWebURL(
            host: Self.nativeWriteHost, path: path) else {
            throw QishuiError.server("汽水音乐请求地址构造失败")
        }
        let (data, response) = try await passportRawRequest(
            url: url, method: "POST",
            headers: Self.nativeWebHeaders(
                cookieHeader: cookieHeader, isPost: true),
            body: try? JSONSerialization.data(withJSONObject: body))
        guard (200..<300).contains(response.statusCode) else {
            Self.lastRawPeek = Self.rawPeekSummary(
                status: response.statusCode, data: data)
            throw QishuiError.server(
                "汽水音乐暂时无法连接 (HTTP \(response.statusCode))")
        }
        guard let root = QishuiJSON.parse(data) else {
            Self.lastRawPeek = Self.rawPeekSummary(
                status: response.statusCode, data: data)
            throw QishuiError.server("汽水音乐数据格式有误")
        }
        return root
    }

    /// v87：/luna/pc/me 取账号 uid（user/playlist 要）：
    /// data 内递归 ≤3 层首个非空 uid / user_id / id
    ///（与 nativeProfileHit 同深同键，改为回值）。
    /// v90：data 无果再取顶层 my_info 的身份键（本路
    /// /me 档案在 my_info，uid 同源）。
    private static let confirmedWebBindingKey = "juhe.qishui.confirmedWebBinding"

    private func webBinding(header: String, scanUID: String) -> String {
        let payload = Data((scanUID + "\n" + header).utf8)
        return CryptoKit.SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    private func canonicalWebBinding(header: String, scanUID: String) -> String? {
        guard !scanUID.isEmpty,
              let session = Self.cookieValue(in: header, name: "sessionid")
                ?? Self.cookieValue(in: header, name: "sessionid_ss") else { return nil }
        return webBinding(header: "sessionid=\(session);", scanUID: scanUID)
    }

    private func hasConfirmedWebAccount(header: String, scanUID: String) -> Bool {
        guard let stored = UserDefaults.standard.string(forKey: Self.confirmedWebBindingKey),
              let canonical = canonicalWebBinding(header: header, scanUID: scanUID)
        else { return false }
        if stored == canonical { return true }
        if stored == webBinding(header: header, scanUID: scanUID) {
            UserDefaults.standard.set(canonical, forKey: Self.confirmedWebBindingKey)
            return true
        }
        return false
    }

    private func acceptsWebAccount(header: String, scanUID: String) async -> Bool {
        guard !scanUID.isEmpty else { return false }
        if hasConfirmedWebAccount(header: header, scanUID: scanUID) {
            return true
        }
        return await nativeUserID(cookieHeader: header) == scanUID
    }

    func webAccountConfirmation(record: QishuiRecord) async throws -> (name: String, binding: String) {
        guard let header = nativeHeader,
              let binding = canonicalWebBinding(header: header, scanUID: record.uid) else {
            throw QishuiError.server("请先完成汽水扫码登录和官网登录")
        }
        let pcProfile = try? await nativePCRequest(path: "/luna/pc/me", cookieHeader: header)
        let pcNickname = pcProfile.flatMap { Self.nativeProfileNickname(root: $0) }
        let nickname: String
        if let pcNickname, !pcNickname.isEmpty {
            nickname = pcNickname
        } else {
            let result = await nativeMeCapture(cookieHeader: header)
            guard result.hasProfile, let name = result.nickname, !name.isEmpty else {
                throw QishuiError.server("目前无法读取汽水官网账号，请重新官网登录")
            }
            nickname = name
        }
        return (nickname, binding)
    }

    func confirmWebAccount(binding: String, scanUID: String) -> Bool {
        guard let header = nativeHeader,
              binding == canonicalWebBinding(header: header, scanUID: scanUID) else { return false }
        UserDefaults.standard.set(binding, forKey: Self.confirmedWebBindingKey)
        return true
    }

    private func nativeUserID(cookieHeader: String? = nil) async -> String? {
        guard let header = cookieHeader ?? nativeHeader else { return nil }
        for host in Self.nativeReadHosts {
            guard !Task.isCancelled,
                  let url = nativeWebURL(host: host, path: "/luna/pc/me"),
                  let (body, response) = try? await passportRawRequest(
                    url: url, method: "GET",
                    headers: Self.nativeWebHeaders(cookieHeader: header, isPost: false)),
                  (200..<300).contains(response.statusCode),
                  let root = QishuiJSON.parse(body),
                  Self.nativeEnvelopeError(root) == 0 else { continue }
            let data = QishuiJSON.obj(root, "data")
            for holder in [QishuiJSON.obj(root, "my_info"), QishuiJSON.obj(data, "my_info")] {
                if let id = Self.nativeMyInfoIDHit(in: holder, depth: 0) { return id }
            }
            if let id = Self.nativeUserIDHit(in: data, depth: 0) { return id }
        }
        return nil
    }

    private static func nativeUserIDHit(
        in dict: [String: Any], depth: Int
    ) -> String? {
        for key in ["uid", "user_id", "id"] {
            if let text = dict[key] as? String,
               !text.isEmpty { return text }
            if let number = dict[key] as? NSNumber,
               number.int64Value != 0 {
                return number.stringValue
            }
        }
        guard depth < 3 else { return nil }
        for value in dict.values {
            if let sub = value as? [String: Any],
               let hit = nativeUserIDHit(in: sub, depth: depth + 1) {
                return hit
            }
            if let subs = value as? [[String: Any]] {
                for sub in subs {
                    if let hit = nativeUserIDHit(
                        in: sub, depth: depth + 1) {
                        return hit
                    }
                }
            }
        }
        return nil
    }

    /// v97：安卓形写路凭证头——mineradioWebPreferred
    /// 在记、且能从存量罐（传入罐优先、落盘罐兜底）
    /// 摘出裸 sessionid 时，回 `sessionid=<值>;` 单
    /// 枚头（sessionid 缺失回落 sessionid_ss，
    /// nativeSessionCookieHeader 口径）；其余情况回
    /// nil，调用方回落胜者口径现行行为。写路与拉取
    /// 的安卓形共用这一口，保证呈现逐字一致。
    private static func mineradioSessionOnlyHeader(
        fallbackJar: String
    ) -> String? {
        guard mineradioWebPreferred else { return nil }
        if let header = nativeSessionCookieHeader(
            from: fallbackJar) {
            return header
        }
        if let jar = loadPassportCookie() {
            return nativeSessionCookieHeader(from: jar)
        }
        return nil
    }

    /// v79：原生面删除裸请求（api.qishui.com，不走开放
    /// 面 platform 信封）：改 Mineradio 的 Web 形态
    /// （四项 web 参数 + 只发 sessionid 一枚 +
    /// Electron UA + POST Referer），body 只有 media
    /// （无 scene，沿用现行）。回包 JSON 解析成功即返
    /// 回顶层对象（业务 err 不在此判——接力探针记
    /// err、复查定成败）；非 2xx / 解析失败照 http()
    /// 取证口径：先写 lastRawPeek 留原话，再抛。摘不
    /// 到 sessionid 按无凭证抛错（调用方记回抛错）。
    func nativeDeleteRequest(
        id: String, cookie: String, expectedUID: String? = nil
    ) async throws -> [String: Any] {
        // v87：凭证头改胜者口径（nativeWinningCookieHeader，
        // 传入罐只作兜底）——写路与拉取共用同一枚胜者。
        // v97：安卓形拉通过（mineradioWebPreferred）在
        // 记时改走安卓形同呈现——裸 sessionid 一枚头
        // （mineradioSessionOnlyHeader）；胜者形状头
        // （S3 整罐 / S2 双枚）正是安卓形要剥掉的整罐
        // 口径，不用；摘不到才回落胜者口径。
        let androidHeader = Self.mineradioSessionOnlyHeader(
            fallbackJar: cookie)
        let winningHeader = Self.nativeWinningCookieHeader(fallbackJar: cookie)
        let selectedHeader = expectedUID == nil ? (androidHeader ?? winningHeader) : winningHeader
        guard let cookieHeader = selectedHeader else {
            throw QishuiError.server(
                "汽水原生登录凭证缺 sessionid")
        }
        if let expectedUID {
            guard await acceptsWebAccount(header: cookieHeader, scanUID: expectedUID) else {
                throw QishuiError.server("汽水网页登录与当前扫码账号无法核对")
            }
            return try await nativePCRequest(
                path: "/luna/pc/me/collection/media/delete", cookieHeader: cookieHeader,
                body: ["media": [["type": "track", "id": id]], "scene": ""],
                acceptsEmptyWriteReply: true)
        }
        guard let url = nativeWebURL(
            host: Self.nativeWriteHost,
            path: "/luna/pc/me/collection/media/delete") else {
            throw QishuiError.server("汽水音乐请求地址构造失败")
        }
        // v97：安卓形呈现下 body 与 add 同形（media +
        // scene:""，Mineradio §5 两端点同 body）；未
        // 走安卓形时沿用现行（只有 media，无 scene）。
        var body: [String: Any] = [
            "media": [["type": "track", "id": id]]
        ]
        if androidHeader != nil {
            body["scene"] = ""
        }
        let (data, response) = try await passportRawRequest(
            url: url, method: "POST",
            headers: Self.nativeWebHeaders(
                cookieHeader: cookieHeader, isPost: true),
            body: try? JSONSerialization.data(withJSONObject: body))
        guard (200..<300).contains(response.statusCode) else {
            Self.lastRawPeek = Self.rawPeekSummary(
                status: response.statusCode, data: data)
            throw QishuiError.server(
                "汽水音乐暂时无法连接 (HTTP \(response.statusCode))")
        }
        guard let json = QishuiJSON.parse(data) else {
            Self.lastRawPeek = Self.rawPeekSummary(
                status: response.statusCode, data: data)
            throw QishuiError.server("汽水音乐数据格式有误")
        }
        return json
    }

    /// v79：原生面收藏 add 裸请求（POST /luna/pc/me/
    /// collection/media，body {scene:"", media:[…]}
    /// 沿用现行）：改 Mineradio 的 Web 形态（四项 web
    /// 参数 + 只发 sessionid 一枚 + Electron UA +
    /// POST Referer）；取证口径与 nativeDeleteRequest
    /// 同——非 2xx / 解析失败先写 lastRawPeek 再抛；业
    /// 务 err 不在此判（调用方读 collectErrText 记账、
    /// 定回落）。摘不到 sessionid 按无凭证抛错。
    func nativeAddRequest(
        id: String, cookie: String
    ) async throws -> [String: Any] {
        // v87：凭证头改胜者口径（同 nativeDeleteRequest）。
        // v97：安卓形同呈现切换（同 nativeDeleteRequest
        // 注）——mineradioWebPreferred 在记且摘得出裸
        // sessionid 时用单枚头，否则回落胜者口径。
        // body 本就 {scene:"", media:[…]}，与安卓形逐
        // 字同，不动。
        guard let cookieHeader = Self
                .mineradioSessionOnlyHeader(fallbackJar: cookie)
                ?? Self.nativeWinningCookieHeader(
                    fallbackJar: cookie) else {
            throw QishuiError.server(
                "汽水原生登录凭证缺 sessionid")
        }
        guard let url = nativeWebURL(
            host: Self.nativeWriteHost,
            path: "/luna/pc/me/collection/media") else {
            throw QishuiError.server("汽水音乐请求地址构造失败")
        }
        let body: [String: Any] = [
            "scene": "",
            "media": [["type": "track", "id": id]],
        ]
        let (data, response) = try await passportRawRequest(
            url: url, method: "POST",
            headers: Self.nativeWebHeaders(
                cookieHeader: cookieHeader, isPost: true),
            body: try? JSONSerialization.data(withJSONObject: body))
        guard (200..<300).contains(response.statusCode) else {
            Self.lastRawPeek = Self.rawPeekSummary(
                status: response.statusCode, data: data)
            throw QishuiError.server(
                "汽水音乐暂时无法连接 (HTTP \(response.statusCode))")
        }
        guard let json = QishuiJSON.parse(data) else {
            Self.lastRawPeek = Self.rawPeekSummary(
                status: response.statusCode, data: data)
            throw QishuiError.server("汽水音乐数据格式有误")
        }
        return json
    }

    /// v73：JSON 树全扫——收集任意层字典数组（深度 ≤6、
    /// 总量 ≤2000 条封顶），供原生拉防御解析兜底（结构化
    /// 提取 0 首时才走，条目级过滤仍由 appendTracks 把关）。
    private static func allDictArrays(
        in value: Any, depth: Int, into out: inout [[String: Any]]
    ) {
        guard depth <= 6, out.count < 2000 else { return }
        if let array = value as? [Any] {
            let dicts = array.compactMap { $0 as? [String: Any] }
            if !dicts.isEmpty { out += dicts }
            for element in array {
                allDictArrays(in: element, depth: depth + 1, into: &out)
            }
        } else if let dict = value as? [String: Any] {
            for inner in dict.values {
                allDictArrays(in: inner, depth: depth + 1, into: &out)
            }
        }
    }

    /// v90：全树找第一组「像曲目」的字典数组（深度 ≤6，
    /// 与 allDictArrays 同界）：数组里至少一条字典同时
    /// 带 id 类键与标题类键（见 looksLikeTrack）。
    private static func firstTrackLikeArray(
        in value: Any, depth: Int
    ) -> [[String: Any]]? {
        guard depth <= 6 else { return nil }
        if let array = value as? [Any] {
            let dicts = array.compactMap { $0 as? [String: Any] }
            if !dicts.isEmpty,
               dicts.contains(where: Self.looksLikeTrack) {
                return dicts
            }
            for element in array {
                if let hit = firstTrackLikeArray(
                    in: element, depth: depth + 1) {
                    return hit
                }
            }
        } else if let dict = value as? [String: Any] {
            for inner in dict.values {
                if let hit = firstTrackLikeArray(
                    in: inner, depth: depth + 1) {
                    return hit
                }
            }
        }
        return nil
    }

    /// 「像曲目」判据：track_id / id 任一非空（字符串或
    /// 非 0 数值），且 title / name / track_name /
    /// song_name / music_name 任一非空。
    private static func looksLikeTrack(
        _ dict: [String: Any]
    ) -> Bool {
        let hasID = !QishuiJSON.str(dict, "track_id").isEmpty
            || !QishuiJSON.str(dict, "id").isEmpty
            || QishuiJSON.num(dict, "track_id") != 0
            || QishuiJSON.num(dict, "id") != 0
        guard hasID else { return false }
        return ["title", "name", "track_name", "song_name",
                "music_name"].contains {
            !QishuiJSON.str(dict, $0).isEmpty
        }
    }

    /// v90：回包结构探针文本——顶层键（前 8）+ 前两个
    /// 嵌套容器（字典本体或字典数组首条）的键名（各前
    /// 8），供 0 首大包体截图定形。
    private static func shapeProbeText(
        root: [String: Any]
    ) -> String {
        func keyNames(_ dict: [String: Any]) -> String {
            dict.isEmpty ? "-"
                : dict.keys.sorted().prefix(8)
                    .joined(separator: ",")
        }
        var containers: [String] = []
        for key in root.keys.sorted() {
            if containers.count >= 2 { break }
            if let dict = root[key] as? [String: Any] {
                containers.append("\(key){\(keyNames(dict))}")
            } else if let array = root[key] as? [[String: Any]],
                      let first = array.first {
                containers.append("\(key)[\(keyNames(first))]")
            }
        }
        return "顶[\(keyNames(root))]"
            + " 容[\(containers.joined(separator: " "))]"
    }

    /// 原生拉单主机一发的结论：success = 信封 0 且
    /// ≥1 首；definitive = 信封 0 但 0 首（空集是真答
    /// 案，不换主机）；retryable = 网络错 / 非 2xx /
    /// 不可解析 / 信封非 0（换下一主机再试）。probe
    /// 为该发的探针段（原生拉[…] 现行格式）。
    /// v86：retryable 加 real——该发回的是不是真信封
    /// （信封 0、解析 0 首、但 data 层有内容）：候选轮
    /// 转据此停转（会话已找对，问题不在候选）；只有
    /// status_info 的空信封 real=false。
    /// v92：retryable 再加 empty——该发是不是空信封
    /// （无 data 载荷，顶层键 ⊆ {status_info,
    /// status_code} 或包体 ≤200 字节）：空信封恒
    /// retryable、real=false，绝不作 definitive 收口；
    /// 只有带真 data 载荷的回包才配判「集合真空」。
    /// 双主机全空（allEmpty）是胜者形状复试的触发条件。
    private enum NativeFetchAttempt {
        case success([Song])
        case definitive(probe: String)
        case retryable(probe: String, real: Bool, empty: Bool)
    }

    /// v103：WebView 通道对照一发（见 V103-NOTES）
    /// ——与 URLSession 安卓形第一发逐字同一条 URL
    /// （api5-lq + 四项 web 参数 + cursor/count=50），
    /// 改走 WKWebView 页内 fetch（官方网页客户端通
    /// 道），验证传输层指纹假说：URLSession 回的
    /// 106 字节静默丢弃信封若在 WebKit 通道变实，
    /// 即指纹定案。判读与成集逐口径复刻
    /// nativeFetchAttempt 的回包段（业务码门 →
    /// collectionEntriesAll 双层 → 全树扫 → track-
    /// like 兜底；0 首「空/码0」同空信封口径），轨
    /// 迹段记「网页·发·lq」。成集回歌集（调用方直
    /// 接收口）；其余一切结果回 nil 落既有轮转。
    /// v104：入参由单枚 sessionID 改为一源的 cookie
    /// 集 + 轨迹源名（罐 / 网），由 nativeLikedSongs
    /// 逐源各打一发（见 V104-NOTES）；宿主在发射前
    /// 先清仓内受管名字旧值防遮蔽。本函数判读与成
    /// 集口径逐字不变，段式 shape 随源名记「网页·
    /// 罐·lq」/「网页·网·lq」。
    /// v105：入参 cookie 集改 Optional——nil 为第三
    /// 源「仓」：宿主完全不删不写、仓保持原样发射
    /// （见 V105-NOTES）；判读改走 recordWebAttempt
    /// （记段 + 存 webSourceVerdicts 供短探针）。
    /// v112：bareSessionID 非 nil 为源「裸」——转调
    /// 通道裸发入口 fetchCollectionBare（快照-清仓-
    /// 只写这一枚 sessionid-发-恢复），cookies 入参
    /// 不用（调用方传 nil）；URL / 主机 / 判读 / 成
    /// 集口径与其余源逐字同（见 V112-NOTES）。
    private func webChannelLikedSongs(
        cookies: [(name: String, value: String)]?,
        trailShape: String,
        hostOverride: String? = nil,
        bareSessionID: String? = nil
    ) async -> [Song]? {
        // v108：罐网发传 nativeFetchHosts[0]（网形主
        // 机序 api 先行）；其余发逐字旧口径
        // nativeReadHosts[0]。URL 参数同走
        // nativeWebURL（网形口径），差异只在主机。
        let host = hostOverride ?? Self.nativeReadHosts[0]
        guard let url = nativeWebURL(
            host: host,
            path: "/luna/pc/me/collection/mixed",
            extra: [("cursor", ""), ("count", "50")]) else {
            return nil
        }
        let outcome: QishuiWebFetchOutcome
        if let bareSessionID {
            outcome = await QishuiWebChannel
                .fetchCollectionBare(
                    sessionID: bareSessionID, target: url)
        } else {
            outcome = await QishuiWebChannel.fetchCollection(
                cookies: cookies, target: url)
        }
        switch outcome {
        case .failure(let message):
            recordWebAttempt(
                shape: trailShape, host: host,
                verdict: "码-1", bytes: 0,
                raw: String(message.prefix(200)))
            return nil
        case .reply(let status, let body):
            let data = Data(body.utf8)
            guard (200..<300).contains(status) else {
                recordWebAttempt(
                    shape: trailShape, host: host,
                    verdict: "码\(status)", bytes: data.count,
                    raw: Self.rawExcerptText(
                        data: data, root: QishuiJSON.parse(data)))
                return nil
            }
            guard let root = QishuiJSON.parse(data) else {
                recordWebAttempt(
                    shape: trailShape, host: host,
                    verdict: "码-2", bytes: data.count,
                    raw: Self.rawExcerptText(
                        data: data, root: nil))
                return nil
            }
            let dataDict = QishuiJSON.obj(root, "data")
            for key in ["error_code", "err_no", "status_code"] {
                let code = QishuiJSON.num(root, key) != 0
                    ? QishuiJSON.num(root, key)
                    : QishuiJSON.num(dataDict, key)
                if code != 0 {
                    recordWebAttempt(
                        shape: trailShape, host: host,
                        verdict: "码\(code)", bytes: data.count,
                        raw: Self.rawExcerptText(
                            data: data, root: root))
                    return nil
                }
            }
            var songs: [Song] = []
            var seen: Set<String> = []
            func absorb(_ entries: [[String: Any]]) {
                var bucket: [Song] = []
                for entry in entries {
                    _ = appendTracks(
                        fromCollectionEntry: entry, into: &bucket)
                }
                for song in bucket
                where seen.insert(song.id).inserted {
                    songs.append(song)
                }
            }
            absorb(collectionEntriesAll(from: root))
            if !dataDict.isEmpty {
                absorb(collectionEntriesAll(from: dataDict))
            }
            var scanned: [[String: Any]] = []
            if songs.isEmpty {
                Self.allDictArrays(
                    in: root, depth: 0, into: &scanned)
                absorb(scanned)
            }
            if songs.isEmpty,
               let trackLike = Self.firstTrackLikeArray(
                in: root, depth: 0) {
                absorb(trackLike)
            }
            guard !songs.isEmpty else {
                // 空信封判读同 nativeFetchAttempt（v92）：
                // 无 data 载荷且（顶层键 ⊆ {status_info,
                // status_code} 或包体 ≤200 字节）记「空」。
                let emptyEnvelope = dataDict.isEmpty
                    && (Set(root.keys).isSubset(
                            of: ["status_info", "status_code"])
                        || data.count <= 200)
                recordWebAttempt(
                    shape: trailShape, host: host,
                    verdict: emptyEnvelope ? "空" : "码0",
                    bytes: data.count,
                    raw: Self.rawExcerptText(
                        data: data, root: root))
                return nil
            }
            recordWebAttempt(
                shape: trailShape, host: host,
                verdict: "回\(songs.count)", bytes: data.count)
            return songs
        }
    }

    /// v79：原生面拉喜欢集（GET /luna/pc/me/
    /// collection/mixed）：改 Mineradio 的 Web 形态
    /// （四项 web 参数 + cursor/count=50 + 只发
    /// sessionid 一枚 + Electron UA），读双主机
    /// （v81：nativeFetchHosts——api 先、api5-lq
    /// 兜底；网络错 / 信封非 0 / 空页都换下一家）。
    /// 防御式解析与现行逐字同：顶层 / data 层先走
    /// collectionEntriesAll 结构化提取、全 0 再全树
    /// 扫描找 track 实体，解析一律复用 appendTracks
    /// （条目级类型过滤 + 实体解析），末尾按 id 去重
    /// 保序。≥1 首返回该集；失败 / 业务 err / 0 首
    /// 返回 nil 并把本轮探针段记进 nativeFetchProbe-
    /// Segment（回N / err码 / 原话前60字），由调用方
    /// 回落开放面。摘不到 sessionid 按无凭证失败。
    /// v97：全部轮转之前先跑 Mineradio 安卓版 2.1.8
    /// 的逐字呈现（mineradioAndroidLikedSongs，轨迹
    /// 记「安卓形」）——安卓版默认就用 music.douyin.
    /// com 网页收割会话且 collection 实证可用，与我
    /// 方会话同出身；其呈现与现行 Web 轮转的差别在
    /// 主机序（api5-lq 先行）与只用胜者一枚凭证。
    /// 安卓形成集即收口；被端点认下而集真空（real）
    /// 同现行 real 口径收口回 nil；全空 / 失败才落
    /// 下方既有轮转兜底。
    func nativeLikedSongs(cookie: String) async -> [Song]? {
        // v93：逐发轨迹按轮重置（recordFetchAttempt 逐
        // 发累积发布，见轨迹注）。
        fetchAttemptTrail = []
        webSourceVerdicts = [:]
        webBareProbeSegments = []
        // v86：候选制优先——有候选表先走候选路（逐枚试
        // 到真数据）；无候选表走下方旧罐路（回退，逐字
        // 旧行为）。
        let candidates = Self.orderedSessionCandidates(
            Self.loadSessionCandidates())
        // v104：全部 URLSession 轮转之前先跑 WebView
        // 通道多源轮转（见 V104-NOTES 与
        // webChannelLikedSongs）——v103 设备实证通
        // 道已过风控静默层、被业务层拒的是注入的罐
        // sessionid（码 1000016），逐源各打一发验
        // 会话本身：源「罐」= jarPreferred 且罐在时
        // 整集写仓；源「网」= 候选胜者裸 sessionid
        // 一枚（无候选回落入参 cookie 摘值，同
        // v103 第三路）。任一源成集直接收口（写路
        // 口径不变）；业务码 / 0 首 / 失败只记段、
        // 落下一源；全败原样落下方既有轮转。
        // v105（见 V105-NOTES）：① 轮转次序定为
        // 仓快照 → 源·仓（不碰仓，仓内有 sessionid
        // 才打）→ 源·罐 → 源·网；② 三源 sessionid
        // 以指纹（SHA-256 前 4 位 + 长度，绝不记原
        // 值）连同各源判读进持久短探针，轮转结束
        // 落盘、对账混串；③ 任一源回数即把源名落
        // 盘为常驻赢家（qishui.web.winnerSource），
        // 此后每轮先打赢家源、全轮转兜底不变；
        // ④ 仓名字清单只在与上轮不同才记、且记点
        // 在轮转之后——不占轨迹首段（首段恒为轮转
        // 第一发的判读段）。
        let jarCookies = webJarCookies()
        let jarSessionID = jarCookies?.first(where: {
            $0.name == "sessionid"
        })?.value ?? jarCookies?.first(where: {
            $0.name == "sessionid_ss"
        })?.value
        var winnerID = candidates.first?.value
        if winnerID == nil,
           let header = Self.nativeSessionCookieHeader(
            from: cookie) {
            winnerID = Self.sessionIDValue(
                fromHeader: header)
        }
        if winnerID?.isEmpty == true { winnerID = nil }
        // 仓快照先于任何一发（卫生删除后仓原值不
        // 可复得）：名字清单 + 全部 sessionid 值。
        let storeSnapshot = await QishuiWebChannel
            .qishuiStoreSnapshot()
        // v112：整罐与四源指纹提前算（裸发居轮转最
        // 前，其成功收口写探针要用到这组指纹；原计
        // 算点在 webSources 组装之后，现整段上移，
        // 口径逐字不变）。
        let fullJarCookies = webFullJarCookies()
        let jarFP = Self.sessionFingerprint(jarSessionID)
        let netFP = Self.sessionFingerprint(winnerID)
        let storeFP = Self.storeSessionFingerprint(
            storeSnapshot.sessionIDs)
        // v109：网罐指纹（sessionid 优先、缺失退
        // sessionid_ss，与罐指同摘值口径）。
        let fullJarSessionID = fullJarCookies?.first(
            where: { $0.name == "sessionid" })?.value
            ?? fullJarCookies?.first(
                where: { $0.name == "sessionid_ss" })?.value
        let fullJarFP = Self.sessionFingerprint(
            fullJarSessionID)
        // v112：源「裸」居轮转最前（见 V112-NOTES）
        // ——Mineradio 收藏口径逐字：请求里只有
        // sessionid 一枚 cookie（其代码注释明言整
        // 罐触发风控）。网页候选逐枚（douyin 域优
        // 先、去重、最多 2 枚）经通道裸发（快照-
        // 清仓-单枚-发-恢复）各打一发：回数即赢家
        // 「裸」收口；全败落下方既有轮转。每候选
        // 判读拼进 webBareProbeSegments 随短探针
        // 落盘。
        for bareValue in webBareCandidateValues() {
            let bareSongs = await webChannelLikedSongs(
                cookies: nil, trailShape: "裸",
                bareSessionID: bareValue)
            let bareVerdict =
                webSourceVerdicts["裸"] ?? "码-1"
            webBareProbeSegments.append(
                "裸指[\(Self.sessionFingerprint(bareValue))]"
                + ":\(bareVerdict)")
            if let bareSongs {
                UserDefaults.standard.set(
                    "裸",
                    forKey: Self.webWinnerSourceDefaultsKey)
                writeWebRotationProbe(
                    jarFP: jarFP, netFP: netFP,
                    storeFP: storeFP, fullJarFP: fullJarFP)
                return bareSongs
            }
        }
        var webSources: [(
            shape: String,
            cookies: [(name: String, value: String)]?,
            host: String?
        )] = []
        // v109：网罐两发居首（见 V109-NOTES）——网页
        // 登录现登现收的整罐整集：网罐网 = 整集 +
        // 网形主机（nativeFetchHosts[0]，与罐网发
        // 同构造）；网罐安 = 整集 + 安卓形构造
        //（host nil → 通道默认 nativeReadHosts[0]
        // api5-lq + 四项 web 参数，与 URLSession
        // 安卓形第一发逐字同一条 URL）。整罐不在
        // 场整对不入列（fullJarCookies 已在裸发之前
        // 提前算好，此处直接用）。
        if let fullJarCookies {
            webSources.append(
                (shape: "网罐网", cookies: fullJarCookies,
                 host: Self.nativeFetchHosts[0]))
            webSources.append(
                (shape: "网罐安", cookies: fullJarCookies,
                 host: nil))
        }
        if !storeSnapshot.sessionIDs.isEmpty {
            webSources.append((shape: "仓", cookies: nil,
                               host: nil))
        }
        if let jarCookies {
            webSources.append(
                (shape: "罐", cookies: jarCookies,
                 host: nil))
        }
        // v108：罐网补射——罐源之后、网源之前：罐全集
        // （整串全名）+ 网形主机（nativeFetchHosts
        // [0]），URL 参数与既有发同走 nativeWebURL
        // 网形口径，只换通道内的 cookie 集与主机
        // （见 V108-NOTES）。
        if let jarFullCookies = webJarFullCookies() {
            webSources.append(
                (shape: "罐网", cookies: jarFullCookies,
                 host: Self.nativeFetchHosts[0]))
        }
        if let winnerID {
            webSources.append((
                shape: "网",
                cookies: [(name: "sessionid",
                           value: winnerID)],
                host: nil))
        }
        // 常驻赢家先打（仍在者才提序），其余按
        // 仓 → 罐 → 网原序兜底。
        if let winner = UserDefaults.standard.string(
            forKey: Self.webWinnerSourceDefaultsKey),
           let idx = webSources.firstIndex(where: {
               $0.shape == winner
           }), idx != 0 {
            let first = webSources.remove(at: idx)
            webSources.insert(first, at: 0)
        }
        // v112：四源指纹已在裸发之前提前算好（见上
        // 方 v112 注），此处直接进轮转。
        for source in webSources {
            if let songs = await webChannelLikedSongs(
                cookies: source.cookies,
                trailShape: source.shape,
                hostOverride: source.host) {
                UserDefaults.standard.set(
                    source.shape,
                    forKey: Self.webWinnerSourceDefaultsKey)
                writeWebRotationProbe(
                    jarFP: jarFP, netFP: netFP,
                    storeFP: storeFP, fullJarFP: fullJarFP)
                return songs
            }
        }
        // 仓名字清单：与上轮不同才记，记点在轮转
        // 之后且轨迹非空——永不占首段。
        let storeNamesText = storeSnapshot.names.isEmpty
            ? "-" : storeSnapshot.names.joined(
                separator: ",")
        if UserDefaults.standard.string(
            forKey: Self.webStoreNamesDefaultsKey)
            != storeNamesText {
            UserDefaults.standard.set(
                storeNamesText,
                forKey: Self.webStoreNamesDefaultsKey)
            if !fetchAttemptTrail.isEmpty {
                recordTrailNote(
                    "仓[qishui.com:\(storeNamesText)]")
            }
        }
        writeWebRotationProbe(
            jarFP: jarFP, netFP: netFP, storeFP: storeFP,
            fullJarFP: fullJarFP)
        // v99：auth-v6 罐优先两发（见 V99-NOTES）——扫
        // 码落盘的 passport 罐此前在轮转里只以整罐
        // 「PC全」形被拉过，罐摘裸 sessionid 的安卓形
        // / PC 形从未试过。jarPreferred 在场且罐摘得
        // 出 sessionid 时先跑这两发：成集按胜者口径
        // 落对应优先记（安卓形胜 → mineradioWeb-
        // Preferred，写路随 v97 同口径；PC 胜 →
        // pcAppPreferred）；real（端点已认会话、真载
        // 荷 0 首）同 pcAppLikedSongs 整罐支口径收口
        // 回 nil；皆空信封/失败才落下方既有轮转兜底。
        if Self.authV6JarPreferred,
           let jar = Self.loadPassportCookie(), !jar.isEmpty,
           let jarHeader = Self.nativeSessionCookieHeader(
            from: jar) {
            let jarAndroid = await nativeFetchAllHosts(
                cookieHeader: jarHeader,
                trailDomain: "罐",
                trailShapeOverride: "安卓形",
                hostsOverride: Self.nativeReadHosts)
            if let songs = jarAndroid.songs {
                Self.mineradioWebPreferred = true
                return songs
            }
            if jarAndroid.real { return nil }
            let jarDeviceID = String(
                Int64(Date().timeIntervalSince1970 * 1000))
            let jarPc = await nativeFetchAllHosts(
                cookieHeader: jarHeader,
                trailDomain: "罐",
                pcAppDeviceID: jarDeviceID)
            if let songs = jarPc.songs {
                Self.pcAppPreferred = true
                return songs
            }
            if jarPc.real { return nil }
        }
        // v97：安卓形先行（见函数头注）。轨迹段由
        // recordFetchAttempt 逐发累积，与后续轮转同轨。
        let androidAttempt = await mineradioAndroidLikedSongs(
            cookie: cookie, candidates: candidates)
        if let songs = androidAttempt.songs {
            return songs
        }
        if androidAttempt.real {
            return nil
        }
        if !candidates.isEmpty {
            return await nativeLikedSongs(candidates: candidates)
        }
        guard let cookieHeader =
                Self.nativeSessionCookieHeader(from: cookie) else {
            nativeFetchProbeSegment = "原生拉[err无凭证]"
            return nil
        }
        let outcome = await nativeFetchAllHosts(
            cookieHeader: cookieHeader)
        nativeFetchProbeSegment = outcome.probe
        return outcome.songs
    }

    /// v97：Mineradio 安卓版 2.1.8 的 Web 呈现逐字复刻
    /// （取证报告 §3.2–3.4 定案）：GET /luna/pc/me/
    /// collection/mixed，query 恰四项 web 参数
    /// （aid=386088 / app_name=luna_pc / device_
    /// platform=web / channel=pc_web，nativeWebURL
    /// 拼，端点附加只有 cursor / count=50，绝无
    /// device_id / iid / fp / 版本字段）；Cookie 只发
    /// 裸 sessionid 一枚——有候选表用胜者（定序首位）
    /// 的值，无候选表从存量罐摘（nativeSessionCookie-
    /// Header，sessionid 缺失回落 sessionid_ss），其
    /// 余整罐一律剥掉（发整罐触发风控，Mineradio 代
    /// 码注释明示）；UA = 官方 Electron UA
    /// （nativeWebUA，与 Mineradio qishuiWebHeaders
    /// 逐字）；无 x-luna 头、无 ticket-guard。主机序
    /// api5-lq 先行、api.qishui.com 兜底（nativeRead-
    /// Hosts = Mineradio QISHUI_WEB_API_BASES 读序），
    /// 第一家失败 / 空信封才换第二家（nativeFetch-
    /// AllHosts 的 retryable 语义）。轨迹形状记
    /// 「安卓形」，逐发段与后续轮转同轨累积不互覆。
    /// 成集（解析 >0 首）：落 mineradioWebPreferred
    /// （写路随之改走同呈现）、胜者账同 Web 轮转成
    /// 功口径记 S1，回歌集；real = 任一发被端点认下
    /// （真载荷，含集真空）——调用方据此收口；全发
    /// 空信封 / 失败回 (nil, false) 落既有轮转兜底。
    /// 摘不到 sessionid 不发一枪，回 (nil, false)。
    private func mineradioAndroidLikedSongs(
        cookie: String,
        candidates: [QishuiSessionCandidate]
    ) async -> (songs: [Song]?, real: Bool) {
        let cookieHeader: String?
        if let winner = candidates.first {
            cookieHeader = "sessionid=\(winner.value);"
        } else {
            cookieHeader = Self.nativeSessionCookieHeader(
                from: cookie)
        }
        guard let cookieHeader else {
            return (nil, false)
        }
        let outcome = await nativeFetchAllHosts(
            cookieHeader: cookieHeader,
            trailDomain: candidates.first.map {
                Self.trailDomainText($0) } ?? "罐",
            trailShapeOverride: "安卓形",
            hostsOverride: Self.nativeReadHosts)
        if let songs = outcome.songs {
            Self.mineradioWebPreferred = true
            if let winner = candidates.first {
                Self.sessionWinnerID =
                    Self.candidateID(winner)
                // 安卓形正是裸 sessionid 单枚头拉通，
                // 胜者形状同 Web 轮转 S1 口径。
                Self.sessionWinnerShape = "S1"
            }
            return (songs, true)
        }
        return (nil, outcome.real)
    }

    /// v86：候选制原生拉——逐候选以 sessionid=<值>;
    /// 单枚头跑双主机循环：≥1 首即胜出（记胜者、回该
    /// 集）；真信封（信封 0、data 有内容、解析 0 首）
    /// 也停轮转——会话已找对、问题不在候选，回 nil
    /// 落开放面（探针照记）；空信封 / 网络 / 业务码
    /// 才换下一候选。全败回 nil，探针拼实际收口的
    /// 那枚候选标记。
    /// v92：胜者形状复试——v91 设备实证验证胜者（设
    /// 置页已显昵称）领衔的拉取仍全败、收口探针停在
    /// 无「·me有档」的候选上：S1 单枚头在 /me 被认、
    /// 在集合端点未必被认，验证若靠 S2/S3 胜出，拉取
    /// 只发 S1 形就恒回空信封。故全候选在双主机皆回
    /// 空信封（everyEmpty）且胜者形状为 S2/S3 时，用
    /// 胜者形状复刻头（nativeWinningCookieHeader：
    /// S3 回存量整罐、S2 回胜者值 + 同域 sessionid_
    /// ss，与验证同一套拼头口径）对胜者候选再跑一轮
    /// 双主机，仍败才收口。
    private func nativeLikedSongs(
        candidates: [QishuiSessionCandidate]
    ) async -> [Song]? {
        // v93：PC 优先记在时先跑 PC 轮转（集合端点只
        // 认 PC 形态一旦拉通即落盘），Web 轮转退为兜
        // 底；记不在时 Web 先行、全空再补 PC 轮转
        // （见函数尾与 pcAppLikedSongs）。
        if Self.pcAppPreferred,
           let songs = await pcAppLikedSongs(
            candidates: candidates) {
            return songs
        }
        var lastProbe = "原生拉[err地址]"
        var used: QishuiSessionCandidate?
        var everyEmpty = true
        for candidate in candidates {
            used = candidate
            let outcome = await nativeFetchAllHosts(
                cookieHeader: "sessionid=\(candidate.value);",
                trailDomain: Self.trailDomainText(candidate))
            lastProbe = outcome.probe
            if let songs = outcome.songs {
                Self.sessionWinnerID =
                    Self.candidateID(candidate)
                // v88：该胜者以 S1 单枚头拉通，胜者形状
                // 随之记 S1（与登录验证的形状账同口径）。
                Self.sessionWinnerShape = "S1"
                nativeFetchProbeSegment = Self
                    .probeWithCandidate(outcome.probe, candidate)
                return songs
            }
            if outcome.real {
                everyEmpty = false
                break
            }
            if !outcome.allEmpty { everyEmpty = false }
        }
        if everyEmpty, let winner = candidates.first,
           let shape = Self.sessionWinnerShape,
           shape == "S2" || shape == "S3",
           let shapeHeader = Self.nativeWinningCookieHeader() {
            let retry = await nativeFetchAllHosts(
                cookieHeader: shapeHeader,
                trailDomain: Self.trailDomainText(winner))
            lastProbe = retry.probe
            used = winner
            if let songs = retry.songs {
                Self.sessionWinnerID =
                    Self.candidateID(winner)
                // 胜者形状保持 S2/S3 不改写：本集正是靠
                // 它拉通的（与 S1 支记 S1 的口径对称）。
                nativeFetchProbeSegment = Self
                    .probeWithCandidate(retry.probe, winner)
                return songs
            }
            if !retry.allEmpty { everyEmpty = false }
        }
        // v93：Web 形状全轮收口仍全空（everyEmpty）且
        // PC 优先记不在 → 补一轮 PC 客户端形态轮转：
        // 集合端点疑只认 PC 形态（Mineradio 唯一在野
        // 实现读集合从不走 Web 形态）。
        if everyEmpty, !Self.pcAppPreferred,
           let songs = await pcAppLikedSongs(
            candidates: candidates) {
            return songs
        }
        // v94：收口探针取当前轨迹全文——lastProbe 是
        // PC 轮转之前捕获的快照，PC 逐发段早已由
        // recordFetchAttempt 累积进 nativeFetchProbe-
        // Segment，用快照收口会把 PC 段整段覆盖掉
        // （v93 设备探针只剩 4 发 Web、无 PC 即此故）。
        // 本轮一发未记（地址全败）才退回 lastProbe。
        let finalProbe = fetchAttemptTrail.isEmpty
            ? lastProbe : nativeFetchProbeSegment
        nativeFetchProbeSegment = Self.probeWithCandidate(
            finalProbe, used)
        return nil
    }

    /// v93：PC 客户端形态轮转——候选序与 Web 轮转同
    /// （验证胜者领衔、orderedSessionCandidates 已定
    /// 序），主机序 api5-lq 先行（pcAppFetchHosts）；
    /// device_id 每轮生成一次（当前毫秒时间串）、整
    /// 轮复用。带真 data 载荷即收口：解析出歌集回歌
    /// 集；载荷在而 0 首（real）同样收口回 nil——会
    /// 话已找对、问题不在形状/候选；空信封继续轮
    /// 转。拉通即落 pcAppPreferred，之后每轮先跑本
    /// 轮转、Web 只作兜底。
    private func pcAppLikedSongs(
        candidates: [QishuiSessionCandidate]
    ) async -> [Song]? {
        let deviceID = String(
            Int64(Date().timeIntervalSince1970 * 1000))
        // v94：整罐先行——再查 Mineradio 2.2.0 源码：
        // fetchQishuiWebLibrary 把整罐 Cookie 原文传进
        // qishuiWebRequestJson（opts 只带 pcApp、无
        // sessionOnly），qishuiWebHeaders 发的即整罐
        // 头——图书馆读法（collection/mixed 在内）从
        // 不发 sessionid 单枚头。v93 的 PC 轮转只发
        // 单枚头，与唯一在野实现仍差这一字段。故逐候
        // 选单枚头之前，先以存量整罐（与 S3 胜者形状
        // 复刻同一罐，loadPassportCookie）跑 PC 形态
        // 双主机：成集按候选胜出同口径收口并落
        // pcAppPreferred；真载荷 0 首（real）同候选
        // 口径收口回 nil；空信封/业务码继续逐候选轮
        // 转。轨迹形状记「PC全」。
        if let jar = Self.loadPassportCookie(), !jar.isEmpty {
            let jarOutcome = await nativeFetchAllHosts(
                cookieHeader: jar,
                trailDomain: "罐",
                pcAppDeviceID: deviceID,
                trailShapeOverride: "PC全")
            if let songs = jarOutcome.songs {
                Self.pcAppPreferred = true
                nativeFetchProbeSegment = jarOutcome.probe
                return songs
            }
            if jarOutcome.real { return nil }
        }
        for candidate in candidates {
            let outcome = await nativeFetchAllHosts(
                cookieHeader: "sessionid=\(candidate.value);",
                trailDomain: Self.trailDomainText(candidate),
                pcAppDeviceID: deviceID)
            if let songs = outcome.songs {
                Self.sessionWinnerID =
                    Self.candidateID(candidate)
                Self.pcAppPreferred = true
                nativeFetchProbeSegment = Self
                    .probeWithCandidate(outcome.probe, candidate)
                return songs
            }
            if outcome.real { return nil }
        }
        return nil
    }

    /// 双主机循环（v86 自 nativeLikedSongs 抽出，旧罐
    /// 路与候选路共用）：api 先、api5-lq 兜底；
    /// success 回歌集并立停，definitive 立停，
    /// retryable 换下一家。real = 本轮任一发回过真
    /// 信封（definitive 恒真，见 NativeFetchAttempt）。
    /// v92：加 allEmpty——本轮每一发都是空信封（候选
    /// 路据此触发胜者形状复试，见 nativeLikedSongs
    /// (candidates:)）。
    /// v93：加形状分发——pcAppDeviceID 在场走 PC 客户
    /// 端形态：主机序换 pcAppFetchHosts（api5-lq 先
    /// 行）、URL/头换 PC 构造；不在场逐字旧 Web 形
    /// 态。trailDomain 供逐发轨迹记候选域（见
    /// recordFetchAttempt）；success 的 probe 改回当
    /// 前轨迹全文（逐发段已含该发的「回N」）。
    /// v94：加 trailShapeOverride——PC 整罐发轨迹形
    /// 状记「PC全」，与单枚头「PC」分开（见
    /// pcAppLikedSongs 全罐先行）。
    /// v97：加 hostsOverride——安卓形呈现主机序须
    /// api5-lq 先行（Mineradio QISHUI_WEB_API_BASES
    /// 读序 = nativeReadHosts），与 Web 轮转的
    /// nativeFetchHosts（api 先行）不同，故由调用方
    /// 显式给序；不在场逐字旧行为。
    private func nativeFetchAllHosts(
        cookieHeader: String,
        trailDomain: String = "罐",
        pcAppDeviceID: String? = nil,
        trailShapeOverride: String? = nil,
        hostsOverride: [String]? = nil
    ) async -> (songs: [Song]?, probe: String,
                real: Bool, allEmpty: Bool) {
        var sawReal = false
        var allEmpty = true
        let hosts = hostsOverride ?? (pcAppDeviceID != nil
            ? Self.pcAppFetchHosts : Self.nativeFetchHosts)
        for host in hosts {
            let url: URL?
            if let deviceID = pcAppDeviceID {
                url = nativePcAppURL(
                    host: host,
                    path: "/luna/pc/me/collection/mixed",
                    deviceID: deviceID,
                    extra: [("cursor", ""), ("count", "50")])
            } else {
                url = nativeWebURL(
                    host: host,
                    path: "/luna/pc/me/collection/mixed",
                    extra: [("cursor", ""), ("count", "50")])
            }
            guard let url else {
                continue
            }
            switch await nativeFetchAttempt(
                url: url,
                headers: pcAppDeviceID != nil
                    ? Self.nativePcAppHeaders(
                        cookieHeader: cookieHeader)
                    : Self.nativeWebHeaders(
                        cookieHeader: cookieHeader,
                        isPost: false),
                trailDomain: trailDomain,
                trailShape: trailShapeOverride
                    ?? (pcAppDeviceID != nil ? "PC" : "网")) {
            case .success(let songs):
                return (songs, nativeFetchProbeSegment,
                        true, false)
            case .definitive(let probe):
                return (nil, probe, true, false)
            case .retryable(_, let real, let empty):
                if real { sawReal = true }
                if !empty { allEmpty = false }
            }
        }
        // v93：耗尽回当前轨迹全文（逐发段已逐发发布进
        // nativeFetchProbeSegment），不再回最后一发的
        // 长格式段覆盖轨迹。
        return (nil, nativeFetchProbeSegment, sawReal, allEmpty)
    }

    /// v86：探针段拼候选标记——域名小写去前导点，
    /// meProfile 为真缀「·me有档」，插在段尾 ] 之前
    /// （无 ] 直接缀尾）。
    private static func probeWithCandidate(
        _ probe: String, _ candidate: QishuiSessionCandidate?
    ) -> String {
        guard let candidate else { return probe }
        var domain = candidate.domain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        let tag = " 候选\(domain)"
            + (candidate.meProfile ? "·me有档" : "")
        if probe.hasSuffix("]") {
            return String(probe.dropLast()) + tag + "]"
        }
        return probe + tag
    }

    /// 原生拉单主机一发：请求 + 信封判读 + 防御解析
    /// （与 v73–v78 的单发逻辑逐项同，只是结论改走
    /// NativeFetchAttempt 供双主机回退编排）。
    /// v93：头由调用方按形状备好传入（Web / PC 两
    /// 套）；每一出口先经 recordFetchAttempt 记逐发
    /// 轨迹段（判读口径：网络断 码-1、不可解析 码-2、
    /// HTTP/信封码 码X、空信封 空、真载荷 0 首 码0、
    /// 成集 回N），探针自此逐发可定界。
    private func nativeFetchAttempt(
        url: URL, headers: [String: String],
        trailDomain: String, trailShape: String
    ) async -> NativeFetchAttempt {
        let host = url.host
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await passportRawRequest(
                url: url, method: "GET", headers: headers)
        } catch {
            recordFetchAttempt(
                domain: trailDomain, shape: trailShape,
                host: host, verdict: "码-1", bytes: 0)
            return .retryable(
                probe: "原生拉[err网络]", real: false, empty: false)
        }
        guard (200..<300).contains(response.statusCode) else {
            recordFetchAttempt(
                domain: trailDomain, shape: trailShape,
                host: host,
                verdict: "码\(response.statusCode)",
                bytes: data.count)
            return .retryable(
                probe: "原生拉[err\(response.statusCode)]",
                real: false, empty: false)
        }
        let rawHead = String(
            (String(data: data, encoding: .utf8) ?? "")
                .prefix(60))
        guard let root = QishuiJSON.parse(data) else {
            // v84：解析失败探针补包体总长（原话仍留前 60 字）。
            // v101：轨迹段附回包原文（root 无从解析、顶键记 -）。
            recordFetchAttempt(
                domain: trailDomain, shape: trailShape,
                host: host, verdict: "码-2", bytes: data.count,
                raw: Self.rawExcerptText(data: data, root: nil))
            return .retryable(
                probe: "原生拉[原话 长\(data.count) \(rawHead)]",
                real: false, empty: false)
        }
        // 业务 err 防御判读：顶层 / data 层的 error_code /
        // err_no / status_code 任一非 0 即按失败换主机。
        // v80：信封非 0 的探针段改记「原生拉[败 code=
        // <码>]」——双主机皆败时 nativeLikedSongs 的
        // lastProbe 即为最后一发的此式，等于把最后一次
        // 信封码并入现行段，不另造平行段。
        let dataDict = QishuiJSON.obj(root, "data")
        for key in ["error_code", "err_no", "status_code"] {
            let code = QishuiJSON.num(root, key) != 0
                ? QishuiJSON.num(root, key)
                : QishuiJSON.num(dataDict, key)
            if code != 0 {
                // v101：信封码非 0 同属解析后 0 首——轨迹段附原文。
                recordFetchAttempt(
                    domain: trailDomain, shape: trailShape,
                    host: host, verdict: "码\(code)",
                    bytes: data.count,
                    raw: Self.rawExcerptText(data: data, root: root))
                return .retryable(
                    probe: "原生拉[败 code=\(code)]",
                    real: false, empty: false)
            }
        }
        var songs: [Song] = []
        var seen: Set<String> = []
        func absorb(_ entries: [[String: Any]]) {
            var bucket: [Song] = []
            for entry in entries {
                _ = appendTracks(
                    fromCollectionEntry: entry, into: &bucket)
            }
            for song in bucket where seen.insert(song.id).inserted {
                songs.append(song)
            }
        }
        absorb(collectionEntriesAll(from: root))
        if !dataDict.isEmpty {
            absorb(collectionEntriesAll(from: dataDict))
        }
        var scanned: [[String: Any]] = []
        if songs.isEmpty {
            Self.allDictArrays(in: root, depth: 0, into: &scanned)
            absorb(scanned)
        }
        // v90：通用回退——结构化提取与全树扫描都没解出时，
        // 再找全树第一组「像曲目」的字典数组（条目带
        // track_id / id 且带标题类键）单独喂 absorb：本路
        // 回包包装形与 data 形不同（/me 已实证顶层
        // my_info 平级形），集合端点同理可能换壳，靠条目
        // 形状认歌、不靠键名认路。请求形态不动。
        if songs.isEmpty,
           let trackLike = Self.firstTrackLikeArray(
            in: root, depth: 0) {
            absorb(trackLike)
        }
        guard !songs.isEmpty else {
            // v81：信封 0 但解析 0 首不再判死——第一家回
            // 形异/空页时换第二家再试，双主机都空才回
            // nil 落开放面。
            // v84：探针升级——旧「原话前 60 字」全是
            // log_id 无从定因，0 首出口改记结构摘要：顶层
            // / data 层码键值、两层键名（各前 8）、包体
            // 总长、全树扫描首条目键名（有命中时）。只改
            // 探针，判读逻辑不动。
            func keyNames(_ dict: [String: Any]) -> String {
                if dict.isEmpty { return "-" }
                return dict.keys.sorted().prefix(8)
                    .joined(separator: ",")
            }
            func codeNames(_ dict: [String: Any]) -> String {
                var parts: [String] = []
                for key in ["status_code", "code", "err_no",
                            "error_code"] {
                    if let value = dict[key] {
                        parts.append(
                            "\(key)=\(String("\(value)").prefix(12))")
                    }
                }
                return parts.isEmpty
                    ? "-" : parts.joined(separator: ",")
            }
            var probe = "原生拉[空 顶码[\(codeNames(root))]"
                + " 数码[\(codeNames(dataDict))]"
                + " 顶键[\(keyNames(root))]"
                + " 数键[\(keyNames(dataDict))]"
                + " 长\(data.count)"
            if let first = scanned.first {
                probe += " 扫首[\(keyNames(first))]"
            }
            // v90：大包体（>1000 字节）仍 0 首 = 形状没认
            // 对——补结构探针（顶键 + 前两个嵌套容器的键
            // 名）进同一粘性段，下轮截图定形。
            if data.count > 1000 {
                probe += " 形[\(Self.shapeProbeText(root: root))]"
            }
            probe += "]"
            // v86：real 只认 data 层有内容——空信封（data
            // 缺失/空）是「找错会话」的信号、候选继续轮
            // 转；data 有内容而解析 0 首是解析侧的事，会
            // 话已找对，停轮转。
            // v92：空信封显式判——无 data 载荷且（顶层键
            // ⊆ {status_info, status_code} 或包体 ≤200
            // 字节）：恒 real=false、empty=true，绝不收
            // 口（v91 设备 106 字节 status_info 空信封）。
            let emptyEnvelope = dataDict.isEmpty
                && (Set(root.keys).isSubset(
                        of: ["status_info", "status_code"])
                    || data.count <= 200)
            // v93：轨迹判读——空信封记「空」；带真载荷
            // 而 0 首（信封码 0）记「码0」。
            // v101：本版主目标——0 首段附回包原文逐字读
            // （106 字节空信封正走此口）。
            recordFetchAttempt(
                domain: trailDomain, shape: trailShape,
                host: host,
                verdict: emptyEnvelope ? "空" : "码0",
                bytes: data.count,
                raw: Self.rawExcerptText(data: data, root: root))
            return .retryable(
                probe: probe,
                real: !dataDict.isEmpty && !emptyEnvelope,
                empty: emptyEnvelope)
        }
        recordFetchAttempt(
            domain: trailDomain, shape: trailShape,
            host: host, verdict: "回\(songs.count)",
            bytes: data.count)
        return .success(songs)
    }

    // MARK: 自检入口（登录流程开跑前调一次，结果留给诊断区）

    @discardableResult
    func runGuardSelfCheckIfNeeded() -> String {
        if selfCheckDone, let result = guardSelfCheckResult { return result }
        var result = QishuiGuard.selfCheck()
        // v35（ITEM G）：client-data 形状断言——jsonEscaped 必须产出
        // `"<串>"`（字符串字面量），绝不能是旧 bug 的 `["<串>"]` 数组形。
        let probe = Self.jsonEscaped("ts_sign-probe")
        if probe.hasPrefix("\""), !probe.hasPrefix("[") {
            result += "；client-data 形状通过（字符串字面量）"
        } else {
            result += "；client-data 形状异常：\(probe)"
        }
        selfCheckDone = true
        Task { @MainActor in self.guardSelfCheckResult = result }
        return result
    }

    func markTicketExpired() {
        Task { @MainActor in self.ticketExpired = true }
    }

    private func clearTicketExpired() {
        Task { @MainActor in self.ticketExpired = false }
    }

    // MARK: 参数表（安卓 params() / qrParams() 逐项）

    /// 平台通用 query 参数（24 项）。_timestamp/_nonce 每次现算。
    func commonParams() -> [(String, String)] {
        let device = deviceID
        return [
            ("aid", "765213"), ("app_id", "765213"),
            ("app_name", "byte_autoservice_lite"),
            ("version_code", "100010"), ("version_name", "1.0.10"),
            ("channel", "bydSong"), ("sdk_aid", "753999"),
            ("caller_name", "luna_open_sdk"),
            ("sdk_version_code", "100000100"), ("sdk_version_name", "0.0.1"),
            ("sdk_channel", "Test"), ("vehicle_type", "BYD"),
            ("device_brand", "BYD"), ("device_type", "BYD"),
            ("device_platform", "android"), ("resolution", "1920x1080"),
            ("os_version", "13"), ("ac", "wifi"),
            ("device_id", device), ("did", device), ("iid", device),
            ("vehicle_id", "qishui-" + device),
            ("_timestamp", String(Int(Date().timeIntervalSince1970))),
            ("_nonce", String(Int.random(in: 0..<65536))),
        ]
    }

    /// 抖音 OAuth 取码/轮询参数（13 项）。app_identity = MD5("com.luna.music.car")。
    func qrParams() -> [(String, String)] {
        [
            ("aid", "1128"), ("client_key", "aw4bbxfujo741d09"),
            ("scope", "user_info,luna.openapi.platform.interaction,"
                + "luna.openapi.platform.me_tab,"
                + "luna.commerce.openapi_platform.vip_info"),
            ("state", ""), ("next", ""), ("jump_type", "native"),
            ("optional_scope_check", ""), ("optional_scope_uncheck", ""),
            ("customize_params", "{\"source\":\"pc_auth\",\"not_skip_confirm\":\"true\"}"),
            ("source_from", "native"), ("device_platform", "android"),
            ("app_identity", Self.md5Hex("com.luna.music.car")),
            ("signature", "cf9024ea72d9c71813238b13ea107a3d"),
        ]
    }

    static func md5Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: HTTP 底座（安卓 http()：UA 统一、err_no / data.error_code 判错）

    private func makeURL(
        _ base: String, query: [(String, String)]
    ) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        if !query.isEmpty {
            components.queryItems = query.map {
                URLQueryItem(name: $0.0, value: $0.1)
            }
        }
        return components.url
    }

    /// 返回 (响应 JSON, 响应头)。非 2xx / 业务 err≠0 按安卓 fail 语义抛错；
    /// 登录失效码集命中抛 .loginExpired 并置 ticketExpired。
    private func http(
        url: URL, jsonBody: [String: Any]? = nil,
        formBody: [(String, String)]? = nil,
        headers: [String: String] = [:]
    ) async throws -> (json: [String: Any], headers: [String: String]) {
        var request = URLRequest(url: url)
        // v34：统一 20 秒超时（与网易 EAPI 同规矩，不许无限挂住）。
        request.timeoutInterval = 20
        // v46：三喜欢槽取数期间（DefaultMusicSourceAPI 的
        // TaskLocal 绑定期）不走缓存，与 QQ/网易同口径——三槽
        // 一视同仁，不留例外（见 bypassResponseCache 注释）。
        if DefaultMusicSourceAPI.bypassResponseCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let jsonBody {
            request.httpMethod = "POST"
            request.setValue(
                "application/json; charset=utf-8", forHTTPHeaderField: "Content-Type"
            )
            request.httpBody = try? JSONSerialization.data(withJSONObject: jsonBody)
        } else if let formBody {
            request.httpMethod = "POST"
            request.setValue(
                "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type"
            )
            let encoded = formBody.map {
                "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))"
            }.joined(separator: "&")
            request.httpBody = Data(encoded.utf8)
        } else {
            request.httpMethod = "GET"
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            // v36（ITEM P3）：取消原样透传——旧版把 URLError
            // .cancelled 也包成「网络请求失败（已取消）」，上层
            // （搜索看门狗 / 首页槽位重试）分不清取消与真失败。
            throw CancellationError()
        } catch {
            throw QishuiError.server("汽水音乐网络请求失败（\(error.localizedDescription)）")
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw QishuiError.server("汽水音乐响应异常")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            // v30（B 审计④）：失败要露出原文——HTTP 状态之外再附服务端
            // message 摘要（能解析出多少算多少），不再只给一句泛化文案。
            let summary = Self.serverMessageSummary(data: data)
            throw QishuiError.server(
                "汽水音乐暂时无法连接 (HTTP \(httpResponse.statusCode))"
                + (summary.isEmpty ? "" : "：\(summary)")
            )
        }
        guard let json = QishuiJSON.parse(data) else {
            // v69（任务一）：抛错前把原始回包摘要写入静态
            // 暂存——/delete 类端点的回包不是 JSON 时，服务
            // 器原话（网关错误页 / 空包 / 异形包）靠它入探
            // 针。只记状态/字节数/正文前段；抛错文案与其余
            // 路径逐字不变。
            Self.lastRawPeek = Self.rawPeekSummary(
                status: httpResponse.statusCode, data: data)
            throw QishuiError.server("汽水音乐数据格式有误")
        }
        // 安卓判错：err_no 优先，其次 data.error_code。
        var err = QishuiJSON.num(json, "err_no")
        if err == 0 {
            err = QishuiJSON.num(QishuiJSON.obj(json, "data"), "error_code")
        }
        if err != 0 {
            if err == 28000011 || err == 28000015 || err == 28000016 || err == 10007 {
                markTicketExpired()
                // v37（ITEM Q2）：带上原始 err code + 服务端 message
                // 摘要，别再把真因吞成一句泛化「登录失效」。
                let summary = Self.serverMessageSummary(data: data)
                throw QishuiError.loginExpired(
                    "err \(err)" + (summary.isEmpty ? "" : "：\(summary)")
                )
            }
            // v34（ITEM 4）：28001003 = access_token 无效，先不判死——
            // 抛给 platform() 作废旧 client_token、重换并重试一次。
            if err == 28001003 || err == 28001008 {
                throw QishuiError.accessTokenInvalid(err)
            }
            let summary = Self.serverMessageSummary(data: data)
            throw QishuiError.server(
                "汽水音乐服务异常 (err \(err))"
                + (summary.isEmpty ? "" : "：\(summary)")
            )
        }
        var headerMap: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headerMap[key.lowercased()] = value
            }
        }
        return (json, headerMap)
    }

    /// v69（任务一）：原始回包摘要——「HTTP<状态码> 长<字
    /// 节数> 前段[<正文前 120 字符>]」；正文用 UTF-8 lossy
    /// 转换、空白（换行/制表/连续空格）折叠成单空格；正文
    /// 为空记「空包」。仅供探针取证，不参与任何判定。
    static func rawPeekSummary(status: Int, data: Data) -> String {
        if data.isEmpty {
            return "HTTP\(status) 长0 空包"
        }
        let raw = String(decoding: data, as: UTF8.self)
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return "HTTP\(status) 长\(data.count) 前段["
            + String(collapsed.prefix(120)) + "]"
    }

    /// v30：服务端错误原文摘要——err_msg / message / error_msg /
    /// description 任一（顶层优先，其次 data 层），截断 60 字；解析不出
    /// 就返回空串（调用方只附有摘要的部分）。与网易路径记录同款口径。
    static func serverMessageSummary(data: Data) -> String {
        guard let json = QishuiJSON.parse(data) else { return "" }
        let dataObject = QishuiJSON.obj(json, "data")
        for container in [json, dataObject] {
            for key in ["err_msg", "message", "error_msg", "description"] {
                let value = QishuiJSON.str(container, key)
                if !value.isEmpty { return String(value.prefix(60)) }
            }
        }
        return ""
    }

    private static func formEncode(_ string: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    // MARK: client_token 换证（只存内存；失败 = ticket 大概率已被作废）

    /// v34（ITEM 4）：作废内存里缓存的 client_token——下一次
    /// ensureClientToken 必然重新换证。此前 token 一旦换到就永久
    /// 缓存、无任何失效通道，服务端判它无效后全 App 无路可走。
    func invalidateClientToken() {
        clientToken = ""
    }

    func ensureClientToken(record: QishuiRecord?) async throws -> String {
        if !clientToken.isEmpty { return clientToken }
        var query = commonParams()
        query.append(("trigger_type", "cold_start"))
        guard let url = makeURL(
            Self.tokenBase + "/client/token/get/", query: query
        ) else { throw QishuiError.server("汽水音乐请求地址构造失败") }
        let json: [String: Any]
        do {
            json = try await http(url: url).json
        } catch let error as QishuiError {
            // v35（ITEM G）：换证失败不再一律判票据死——只有服务端明确回
            // 登录失效（.loginExpired，http() 已置位）才按票据作废处理；
            // 网络抖动/服务端泛错误原样抛、不动过期标记，免得一次抖动
            // 就把好票据误报成「登录已过期」。
            if record != nil, case .loginExpired(_) = error {
                throw QishuiError.tokenExchangeFailed(error.localizedDescription)
            }
            throw error
        }
        let token = QishuiJSON.str(json, "client_token")
        guard !token.isEmpty else {
            // v35（ITEM G）：client/token/get 是匿名端点、不带 ticket，
            // 它回空 token 证明不了票据死活，不置过期标记。
            throw QishuiError.server("汽水音乐未返回 client_token")
        }
        clientToken = token
        return token
    }

    // MARK: guard 签名头（安卓 guard() 逐项）

    func guardHeaders(path: String, record: QishuiRecord) throws -> [String: String] {
        guard let key = QishuiGuard.privateKey(fromPKCS8Base64: record.key) else {
            throw QishuiError.server("汽水音乐本地凭证损坏，请重新扫码登录")
        }
        // v37（ITEM Q2 定因）：时间戳必须是**毫秒**——安卓 guard()
        // 用 System.currentTimeMillis() 原值拼签名串与 client-data
        // 的 timestamp（smali 实证，无除法）。iOS 此前用秒：签名串与
        // client-data 自洽（验签能过），但数据面（/media/mget/）
        // 按毫秒判时间戳新鲜度，秒值被读成 1970 年 → 判登录失效；
        // /me/ 一类端点不查新鲜度，所以喜欢能拉、歌播不了。注意
        // commonParams 的 _timestamp 安卓是除 1000 的秒，不要混。
        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        let content = "ticket=\(record.ticket)"
            + "&path=/api/luna/v1/platform\(path)"
            + "&timestamp=\(timestamp)"
        guard let signature = QishuiGuard.signDER(Data(content.utf8), key: key) else {
            throw QishuiError.server("汽水音乐本地签名失败，请重新扫码登录")
        }
        // client-data JSON 按安卓 JsonObject 插入顺序手工拼（ts_sign /
        // req_content / req_sign / timestamp），保证字节形与安卓一致。
        let clientData = "{\"ts_sign\":\(Self.jsonEscaped(record.tsSign))"
            + ",\"req_content\":\"ticket,path,timestamp\""
            + ",\"req_sign\":\(Self.jsonEscaped(signature.base64EncodedString()))"
            + ",\"timestamp\":\(timestamp)}"
        return [
            "access-token": record.ticket,
            "bd-ticket-guard-version": "1",
            "bd-ticket-guard-client-cert": record.cert,
            "bd-ticket-guard-client-data": Data(clientData.utf8).base64EncodedString(),
        ]
    }

    /// 把字符串转成带引号的 JSON 字符串字面量（供手工拼 client-data）。
    /// v35（ITEM G 定因）：旧实现把字符串包进数组序列化得到 `["<值>"]`，
    /// dropFirst/dropLast 算出了正确的 `"<值>"` 却没返回它——三元非空
    /// 分支返回了未裁剪原文，于是 client-data 里的 ts_sign/req_sign 全是
    /// JSON 数组而非字符串，与安卓 JsonObject 的字符串形逐字节不一致，
    /// 数据面端点验 guard 不过 → 回登录失效码（登录链 /me/info/ 校验
    /// 宽松能过，造成"刚登录是好的、重进就失效"的假象）。改为真正返回
    /// 裁剪后的字面量；空串/失败返回 `""`。
    private static func jsonEscaped(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let text = String(data: data, encoding: .utf8),
              text.count >= 4 else { return "\"\"" }
        return String(text.dropFirst().dropLast())
    }

    // MARK: 平台信封（安卓 platform()：common_params.user_id + 签名/令牌二选一）

    /// 返回响应 data 对象。signed=true 走 guard 头（access-token=ticket），
    /// 否则走 client_token。record 为 nil 时只能走未签名（搜索等公开面）。
    /// v34（ITEM 4）：遇 28001003（access_token 无效）先自愈——作废
    /// 缓存的 client_token、重新换证、整段重试一次（签名路重试时
    /// guard 头按新时间戳重签）；重试仍中 28001003 才判登录过期，
    /// 按既有文案提示重新扫码。收藏（/me/collection/mixed/ 签名路）
    /// 与取址、搜索同走这条恢复路。
    func platform(
        path: String, body: [String: Any], signed: Bool,
        record: QishuiRecord?
    ) async throws -> [String: Any] {
        do {
            return try await platformOnce(
                path: path, body: body, signed: signed, record: record
            )
        } catch QishuiError.accessTokenInvalid(let code) {
            if signed {
                markTicketExpired()
                throw QishuiError.loginExpired("err \(code)：扫码授权已失效，请重新扫码")
            }
            invalidateClientToken()
            do {
                return try await platformOnce(
                    path: path, body: body, signed: signed, record: record
                )
            } catch QishuiError.accessTokenInvalid(let retryCode) {
                throw QishuiError.server("err \(retryCode)：公开接口换证后仍被拒绝")
            }
        }
    }

    private func platformOnce(
        path: String, body: [String: Any], signed: Bool,
        record: QishuiRecord?
    ) async throws -> [String: Any] {
        var merged = body
        var common: [String: Any] = [:]
        if let record, !record.uid.isEmpty { common["user_id"] = record.uid }
        merged["common_params"] = common
        let headers: [String: String]
        if signed {
            guard let record else {
                throw QishuiError.server("汽水音乐未登录，无法签名请求")
            }
            headers = try guardHeaders(path: path, record: record)
        } else {
            let token = try await ensureClientToken(record: record)
            headers = ["access-token": token]
        }
        // v47：喜欢取数绑定期给 URL query 追加逐发不同的
        // _juhe_ts 破服务端边缘缓存。加在签名之后且不破签：
        // guard 签名串只含 ticket/path/timestamp（path 不含
        // query），且 headers 在上一段已算完；commonParams 本
        // 就带 _timestamp/_nonce 等 24 项，服务端对未知 query
        // 项历来忽略，风险低（考据见 V47-NOTES）。
        var query = commonParams()
        if DefaultMusicSourceAPI.bustServerCache {
            query.append((
                "_juhe_ts",
                DefaultMusicSourceAPI.juheBustTimestamp
            ))
        }
        guard let url = makeURL(
            Self.platformBase + path, query: query
        ) else { throw QishuiError.server("汽水音乐请求地址构造失败") }
        let json = try await http(url: url, jsonBody: merged, headers: headers).json
        return QishuiJSON.obj(json, "data")
    }
}

// MARK: - 登录链（抖音 OAuth 扫码 → ticket → guard 签发 → /me/info/）

extension QishuiClient {
    struct QRPayload {
        var token: String
        var imageData: Data
    }

    /// GET oauth/get_qrcode/ → data.token + data.qrcode（Base64 图片）。
    func fetchQRCode() async throws -> QRPayload {
        runGuardSelfCheckIfNeeded()
        guard let url = makeURL(
            "https://open.douyin.com/oauth/get_qrcode/", query: qrParams()
        ) else { throw QishuiError.server("汽水音乐请求地址构造失败") }
        let json = try await http(url: url).json
        let data = QishuiJSON.obj(json, "data")
        let token = QishuiJSON.str(data, "token")
        let qrcode = QishuiJSON.str(data, "qrcode")
        guard !token.isEmpty, !qrcode.isEmpty,
              let imageData = Data(base64Encoded: qrcode) else {
            throw QishuiError.server("汽水音乐二维码生成失败")
        }
        return QRPayload(token: token, imageData: imageData)
    }

    enum PollOutcome {
        case waiting(String)
        case confirmed(MusicSession)
    }

    /// 一次轮询（check_qrcode）。status 非 confirmed 原样回状态串；
    /// confirmed 走完整换票链，成功才产出可落盘的 session（安卓同规矩：
    /// vault record 只在登录成功那一刻写，调用方拿到 session 后存 SessionStore）。
    func pollQRCode(token: String) async throws -> PollOutcome {
        var query = qrParams()
        query.append(("token", token))
        query.append(("timestamp", String(Int(Date().timeIntervalSince1970 * 1000))))
        guard let url = makeURL(
            "https://open.douyin.com/oauth/check_qrcode/", query: query
        ) else { throw QishuiError.server("汽水音乐请求地址构造失败") }
        let json = try await http(url: url).json
        let data = QishuiJSON.obj(json, "data")
        let status = QishuiJSON.str(data, "status")
        guard status == "confirmed" else { return .waiting(status) }
        var code = QishuiJSON.str(data, "code")
        if code.isEmpty { code = QishuiJSON.str(data, "auth_code") }
        guard !code.isEmpty else { throw QishuiError.server("汽水音乐授权失败") }
        let session = try await finishLogin(authCode: code)
        invalidateClientToken()
        clearTicketExpired()
        return .confirmed(session)
    }

    /// access/code/get → guard 密钥对+CSR → get_access_ticket →
    /// 服务端数据（cert/ticket/ts_sign）→ 签名 /me/info/ 拿 uid/昵称。
    private func finishLogin(authCode: String) async throws -> MusicSession {
        var codeQuery = commonParams()
        codeQuery.append(("auth_code", authCode))
        guard let codeURL = makeURL(
            Self.tokenBase + "/access/code/get/", query: codeQuery
        ) else { throw QishuiError.server("汽水音乐请求地址构造失败") }
        let codeJSON = try await http(url: codeURL).json
        let dataObj = QishuiJSON.obj(codeJSON, "data")
        let src = dataObj.isEmpty ? codeJSON : dataObj
        let ticket0 = QishuiJSON.str(src, "access_code")
        guard !ticket0.isEmpty else { throw QishuiError.server("汽水音乐授权失败") }
        guard let guardPair = QishuiGuard.createGuard() else {
            throw QishuiError.server("汽水音乐本地凭证生成失败")
        }
        var openID = QishuiJSON.str(src, "open_id")
        if openID.isEmpty { openID = QishuiJSON.str(src, "open_uid") }
        guard let ticketURL = makeURL(
            "https://open-client.douyin.com/passport/open/get_access_ticket/",
            query: [("aid", "1128"), ("client_key", "aw4bbxfujo741d09"),
                    ("device_platform", "android")]
        ) else { throw QishuiError.server("汽水音乐请求地址构造失败") }
        let ticketResponse = try await http(
            url: ticketURL,
            formBody: [("access_code", ticket0), ("open_id", openID)],
            headers: [
                "bd-ticket-guard-version": "1",
                "bd-ticket-guard-client-csr": guardPair.csrBase64,
            ]
        )
        guard let serverDataB64 = ticketResponse.headers["bd-ticket-guard-server-data"],
              let serverDataRaw = Data(base64Encoded: serverDataB64),
              let serverData = QishuiJSON.parse(serverDataRaw) else {
            throw QishuiError.server("汽水音乐凭证签发失败")
        }
        var cert = QishuiJSON.str(serverData, "client_cert")
        if cert.contains("-----BEGIN") {
            cert = Data(cert.utf8).base64EncodedString()
        }
        let record = QishuiRecord(
            device: deviceID,
            key: guardPair.keyBase64,
            ticket: QishuiJSON.str(serverData, "ticket"),
            tsSign: QishuiJSON.str(serverData, "ts_sign"),
            cert: cert,
            uid: "", nickname: ""
        )
        guard record.isUsable else {
            throw QishuiError.server("汽水音乐凭证签发失败")
        }
        let meData = try await platform(
            path: "/me/info/", body: [:], signed: true, record: record
        )
        let myInfo = QishuiJSON.obj(meData, "my_info")
        var full = record
        full.uid = QishuiJSON.str(myInfo, "id")
        full.nickname = QishuiJSON.str(myInfo, "nickname")
        return full.makeSession()
    }
}

// MARK: - 歌曲映射（安卓 toSong$QishuiRepository：实体解包 + id 数字校验）

extension QishuiClient {
    /// entity 包裹解包顺序与安卓一致：
    /// track_entity → entity.media.track_entity → media.track_entity →
    /// entity.track → track → 自身。
    static func trackEntity(from item: [String: Any]) -> [String: Any] {
        let direct = QishuiJSON.obj(item, "track_entity")
        if !direct.isEmpty { return direct }
        let entityMedia = QishuiJSON.obj(QishuiJSON.obj(item, "entity"), "media")
        let nested = QishuiJSON.obj(entityMedia, "track_entity")
        if !nested.isEmpty { return nested }
        let media = QishuiJSON.obj(item, "media")
        let mediaEntity = QishuiJSON.obj(media, "track_entity")
        if !mediaEntity.isEmpty { return mediaEntity }
        let entityTrack = QishuiJSON.obj(QishuiJSON.obj(item, "entity"), "track")
        if !entityTrack.isEmpty { return entityTrack }
        let track = QishuiJSON.obj(item, "track")
        if !track.isEmpty { return track }
        // v81：luna/pc mixed 条目实形补三条（Mineradio
        // mapQishuiMedia 解包链）：entity.track_wrapper
        // .track → entity.media.track → media.track——
        // mixed 条目正是 track_wrapper 形，前五条全灭时
        // 靠这里命中。
        let entity = QishuiJSON.obj(item, "entity")
        let wrapperTrack = QishuiJSON.obj(
            QishuiJSON.obj(entity, "track_wrapper"), "track")
        if !wrapperTrack.isEmpty { return wrapperTrack }
        let entityMediaTrack = QishuiJSON.obj(entityMedia, "track")
        if !entityMediaTrack.isEmpty { return entityMediaTrack }
        let mediaTrack = QishuiJSON.obj(media, "track")
        if !mediaTrack.isEmpty { return mediaTrack }
        return item
    }

    /// dict → Song；id 须为 1–30 位纯数字、标题非空，否则 nil（安卓同校验）。
    /// wrappers：条目的外层包裹对象（收藏条目链），只供收藏时间提取
    /// （安卓 toSong 调用点传 values=[条目, 包裹, 实体…] 同款）。
    static func song(
        from item: [String: Any], wrappers: [[String: Any]] = []
    ) -> Song? {
        let entity = trackEntity(from: item)
        let base = QishuiJSON.obj(entity, "base_info")
        var id = QishuiJSON.str(base, "id")
        if id.isEmpty { id = QishuiJSON.str(entity, "id") }
        let name = [
            QishuiJSON.str(base, "name"), QishuiJSON.str(base, "title"),
            QishuiJSON.str(entity, "name"), QishuiJSON.str(entity, "title"),
        ].first { !$0.isEmpty }
        guard let name,
              id.count >= 1, id.count <= 30,
              id.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
        let related = QishuiJSON.obj(entity, "related_info")
        let artists = QishuiJSON.arr(related, "artist_links")
            .map { QishuiJSON.str($0, "name") }
            .filter { !$0.isEmpty }
        let display = QishuiJSON.obj(entity, "display_info")
        let coverInfo = QishuiJSON.obj(display, "cover_url")
        let urls = (coverInfo["urls"] as? [Any])?.compactMap { $0 as? String } ?? []
        let uri = QishuiJSON.str(coverInfo, "uri")
        let template = QishuiJSON.str(coverInfo, "template_prefix")
        var cover = ""
        if let first = urls.first, first.hasPrefix("https://"), !uri.isEmpty {
            cover = first + uri
            if !template.isEmpty { cover += "~\(template)-image.image" }
        }
        let albumLink = QishuiJSON.obj(related, "album_link")
        // v28：收藏时间（安卓 FavoriteTimeKt 同款）：包裹链 → 条目 → 实体。
        var favoriteTime = Song.extractFavoriteTime(
            from: wrappers + [item, entity]
        )
        // v58（任务二审计）：条目级 create_time——喜欢歌单详情 /
        // 合集条目的顶层 create_time 是「条目被收藏/加入的时
        // 间」（设备探针实证条目键含 create_time）。只从条目
        // 侧（wrappers / 条目即 item）取，绝不从实体取——实
        // 体的 create_time 是曲目自身创建时间，不是收藏时间。
        // v59（任务五）：提取改多形态解析（favoriteMillis
        // FromRaw）——v58 借 Int64 口径对微秒/小数秒/ISO 全
        // 灭、设备覆盖率 0/5；新解析按形态分流、合法窗口不变。
        if favoriteTime == 0 {
            for dict in wrappers + [item] {
                guard let raw = dict["create_time"] else { continue }
                let validated = Self.favoriteMillisFromRaw(raw)
                if validated != 0 { favoriteTime = validated; break }
            }
        }
        // v60（任务二）：顶层没有再往嵌套层找——v59 设备实证
        // 条目顶层无 create_time、疑在条目侧包裹的嵌套层：递
        // 归找路径、只认条目侧包裹层（实体层是歌曲创建时
        // 间、禁用），见 entrySideCreateTimeMillis。
        if favoriteTime == 0 {
            for dict in wrappers + [item] {
                let deep = Self.entrySideCreateTimeMillis(from: dict)
                if deep != 0 { favoriteTime = deep; break }
            }
        }
        return Song(
            id: id,
            title: name,
            artist: artists.joined(separator: " / "),
            album: QishuiJSON.str(albumLink, "name"),
            source: .qishui,
            duration: TimeInterval(QishuiJSON.num(base, "duration_ms")) / 1000,
            coverURL: cover.isEmpty ? nil : URL(string: cover),
            mediaMid: nil,
            favoriteTime: favoriteTime == 0 ? nil : favoriteTime
        )
    }
}

// MARK: - 数据面（搜索 / 我喜欢 / 歌单 / 取址 / 歌词 / 收藏）

extension QishuiClient {

    /// v87：搜索改原生面（Mineradio handleQishuiPcSearch）：
    /// GET /luna/pc/search/track（q / cursor / count=50 /
    /// search_method=input + 四 web 参数、胜者 sessionid
    /// 单枚），result_groups 逐组取条目走 appendTracks
    /// 通用解析（与喜欢集同一解包链）；游标翻页内部循环
    ///（上限 3 页，与旧开放面版同额），next_cursor /
    /// has_more 先读 data.search_result、组级兜底。开放
    /// 面 /search/ + client_token 旧路（下方 search
    /// (keyword:record:)）留树休眠。
    func search(keyword: String) async throws -> [Song] {
        // v101：摘录按次清零——catch / 0 结果只附本次
        // 搜索自己收到的回包，不串上一次的陈旧摘录。
        Self.lastNativeRawExcerpt = ""
        // v105：URLSession 原生路先行（翻页 + 解析抽
        // 共用 searchPageLoop，与网页通道同口径）；
        // 抛错先不收口——网页通道兜底后再按 v101 口
        // 径抛（原文摘录以最后收到的回包为准）。
        var nativeError: Error?
        var songs: [Song] = []
        do {
            songs = try await searchPageLoop { cursor in
                try await self.nativeGET(
                    path: "/luna/pc/search/track",
                    extra: [("q", keyword),
                            ("cursor", cursor),
                            ("count", "50"),
                            ("search_method", "input")])
            }
        } catch {
            if error is CancellationError { throw error }
            nativeError = error
        }
        if !songs.isEmpty { return songs }
        // v105：原生路解析失败 / 0 结果 → 网页通道兜
        // 底（赢家源，无赢家用网源候选；同一
        // QishuiWebChannel 宿主，只换通道不换参数与
        // 解析，见 webChannelSearchRoot）。网页路失
        // 败按空收口，落下方统一收口。
        if let source = webSearchSource() {
            let webSongs = (try? await searchPageLoop {
                cursor in
                guard let root = await self
                    .webChannelSearchRoot(
                        keyword: keyword, cursor: cursor,
                        source: source) else {
                    throw QishuiError.server(
                        "汽水网页通道搜索未回数据")
                }
                return root
            }) ?? []
            if !webSongs.isEmpty { return webSongs }
        }
        // 两路皆败 / 皆空：沿 v101 口径收口（抛错附
        // 原文、0 结果附原文）。
        if let nativeError {
            let excerpt = Self.lastNativeRawExcerpt
            guard !excerpt.isEmpty else { throw nativeError }
            throw QishuiError.server(
                nativeError.localizedDescription
                + "〔原文:\(excerpt)〕")
        }
        // v101（诊断版可见化取舍）：全页 0 结果时把最后
        // 一页回包摘录附进错误文案抛出——正常空结果亦然，
        // 定版后应回退为静默空结果（见 V101-NOTES）。
        let excerpt = Self.lastNativeRawExcerpt
        if !excerpt.isEmpty {
            throw QishuiError.server(
                "汽水搜索无结果〔原文:\(excerpt)〕")
        }
        return []
    }

    /// v105：搜索翻页 + 解析共用环——fetch 按游标回
    /// 一页 root，解析逐字沿 v87 现行口径（result_
    /// groups 逐组取条目走 appendTracks 通用解析、
    /// 组空回落 collectionEntriesAll；next_cursor /
    /// has_more 先读 data.search_result、组级兜底；
    /// 游标翻页上限 3 页）。原生路（nativeGET）与
    /// 网页通道（webChannelSearchRoot）共用此环，
    /// 解析口径只有一份。
    private func searchPageLoop(
        fetch: (String) async throws -> [String: Any]
    ) async throws -> [Song] {
        var songs: [Song] = []
        var seen = Set<String>()
        var cursor = "0"
        for _ in 0..<3 {
            let root = try await fetch(cursor)
            let data = QishuiJSON.obj(root, "data")
            let source = data.isEmpty ? root : data
            var page: [Song] = []
            let groups = QishuiJSON.arr(source, "result_groups")
            if groups.isEmpty {
                for entry in collectionEntriesAll(from: source) {
                    _ = appendTracks(
                        fromCollectionEntry: entry, into: &page)
                }
            }
            for group in groups {
                var items = QishuiJSON.arr(group, "data")
                if items.isEmpty {
                    items = QishuiJSON.arr(group, "items")
                }
                if items.isEmpty {
                    items = QishuiJSON.arr(group, "list")
                }
                if items.isEmpty {
                    items = QishuiJSON.arr(group, "result")
                }
                for item in items {
                    _ = appendTracks(
                        fromCollectionEntry: item, into: &page)
                }
            }
            for song in page where seen.insert(song.id).inserted {
                songs.append(song)
            }
            let result = QishuiJSON.obj(source, "search_result")
            var next = QishuiJSON.str(result, "next_cursor")
            var hasMore = QishuiJSON.bool(result, "has_more")
            if next.isEmpty, let group = groups.first {
                next = QishuiJSON.str(group, "next_cursor")
                hasMore = QishuiJSON.bool(group, "has_more")
            }
            guard hasMore, !page.isEmpty,
                  !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return songs
    }

    /// 搜索（/search/，未签名）：游标翻页由本方法内部循环（上限 3 页）。
    /// v87 起休眠（原生 search(keyword:) 接管），留树备查。
    /// v113：汽水数据面切回开放面，本路复活为主路（见
    /// V113-NOTES）；页循环抽到 searchPaged，本入口保持
    /// 3 页上限的原口径。
    func search(keyword: String, record: QishuiRecord?) async throws -> [Song] {
        try await searchPaged(
            keyword: keyword, record: record, maxPages: 3,
            partialOnError: false)
    }

    /// v113（V99-SPEC 1）：开放面搜索全量——同 /search/
    /// 游标翻页、页上限放宽到 30 页（搜索格展开拉全量用）。
    func searchAll(keyword: String, record: QishuiRecord?) async throws -> [Song] {
        try await searchPaged(
            keyword: keyword, record: record, maxPages: 30,
            partialOnError: true)
    }

    private func searchPaged(
        keyword: String, record: QishuiRecord?, maxPages: Int,
        partialOnError: Bool
    ) async throws -> [Song] {
        let searchID = String(Int(Date().timeIntervalSince1970 * 1000))
        var songs: [Song] = []
        var seen = Set<String>()
        var cursor = "0"
        for _ in 0..<maxPages {
            let data: [String: Any]
            do {
                data = try await platform(path: "/search/", body: [
                    "q": keyword, "cursor": cursor,
                    "search_id": searchID, "from_search_id": searchID,
                    "search_method": "input", "search_type": "track",
                    "search_scene": "normal", "scene_name": "search",
                    "ab_param": "", "last_viewed_media": [String: Any](),
                ], signed: false, record: record)
            } catch {
                // 全量路后续页失败收口回已拉部分；主路照抛。
                if partialOnError && !songs.isEmpty { break }
                throw error
            }
            let groups = QishuiJSON.arr(data, "result_groups")
            guard let group = groups.first(where: {
                QishuiJSON.str($0, "id") == "tracks"
            }) ?? groups.first else { break }
            let items = QishuiJSON.arr(group, "data")
            for item in items {
                // 搜索条目：先取 entity.track 再走通用映射（安卓同路）。
                let entity = QishuiJSON.obj(item, "entity")
                let candidate = entity.isEmpty ? item : entity
                if let song = Self.song(from: candidate), !seen.contains(song.id) {
                    seen.insert(song.id)
                    songs.append(song)
                }
            }
            let next = QishuiJSON.str(group, "next_cursor")
            guard QishuiJSON.bool(group, "has_more"), !items.isEmpty,
                  !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return songs
    }

    /// v59（任务三）：喜欢歌单选取（likedSongs 与
    /// likedFingerprint 共用）——① 名称含「我喜欢」者优先
    /// （官方名「我喜欢的音乐」）；② type==1 里列表计数最大
    /// 者（v56 口径，并列取先）；③ 名称含「喜欢」者。
    static func pickLikedPlaylist(
        from playlists: [QishuiPlaylist]
    ) -> QishuiPlaylist? {
        if let named = playlists.first(where: {
            $0.name.contains("我喜欢")
        }) { return named }
        var best: QishuiPlaylist?
        for candidate in playlists where candidate.type == 1 {
            if candidate.trackCount > (best?.trackCount ?? -1) {
                best = candidate
            }
        }
        if let best { return best }
        return playlists.first { $0.name.contains("喜欢") }
    }

    /// 我喜欢（v48：双集合合并）：歌单路（v42 定版，安卓
    /// likedSongs 同构——accountPlaylists 找 base_info.type == 1
    /// 的喜欢歌单，再 playlistSongs(onlyTracks=true, kind="auto")
    /// 拉曲目）+ 收藏集路（/me/collection/mixed/，v40 读法恢复，
    /// 见 collectedSongs），两边按 track id 去重合并。
    /// v42 当时定版只走歌单路，是因该账号收藏集 total_num=0；
    /// v47 设备实证（2026-11-30）：官方 App 新加的歌落进收藏集、
    /// 喜欢歌单 8 小时停在 4 首——官方「我喜欢」是两集合的并集，
    /// 只读一边必然漏。uid 安卓/iOS 同源（/me/info/ 的 my_info.id）
    /// 同类型（字符串进 common_params.user_id）；item_types 安卓
    /// 实发 ["track"] 与收藏集路所发逐字一致。
    /// v87：我喜欢改纯原生——唯一凭证是合并登录的
    /// passport 会话（候选胜者制原生拉）；原生拉失败 /
    /// 0 首即如实抛错（探针段照记），不再回落开放面
    /// ticket 路（下方 likedSongs(record:) 旧路留树休眠）。
    func likedSongs() async throws -> [Song] {
        let hasPassport = !(passportCookie ?? "").isEmpty
        collectionProbePrefix = hasPassport
            ? "原生会话有" : "原生会话无"
        lastCollectionProbe = "探针：\(collectionProbePrefix)"
        // 探针保全与旧路同口径：任一出口幂等拼一次原生拉段。
        defer { appendNativeFetchProbeSegmentOnce() }
        lastMixedShapeProbe = ""
        mixedShapeCaptured = false
        lastMixedEntryKeys = ""
        firstEntryCreateTimeForm = ""
        firstEntryCreateTimePaths = ""
        createTimePathHitNote = ""
        if hasPassport, let cookie = passportCookie,
           let nativeSongs = await nativeLikedSongs(cookie: cookie) {
            lastCollectionProbe = "探针：\(collectionProbePrefix)"
                + " \(nativeFetchProbeSegment)"
                + " 喜欢集 \(nativeSongs.count)（原生面发布）"
            return nativeSongs
        }
        lastCollectionProbe = "探针：\(collectionProbePrefix)"
            + " \(nativeFetchProbeSegment)"
        // v92：失败文案分流——存量原生会话在手时，本轮
        // 是拉取被回空/拒绝、不是会话失效，绝不写「重新
        // 登录」误导用户白登（v91 设备实证：设置页明明
        // 已登录、页脚却喊重新登录）；真无会话才保留
        // 重登文案。
        let failureMessage = hasPassport
            ? "汽水音乐原生拉取被回空/拒绝（会话仍在、未失效，详情见探针）"
            : "汽水音乐原生拉取失败，请在设置页重新登录汽水音乐"
        throw QishuiError.server(failureMessage)
    }

    /// v87 起休眠（原生 likedSongs() 接管），留树备查。
    func likedSongs(record: QishuiRecord) async throws -> [Song] {
        // 探针（v42 精简）：只记计数与命中事实，不记任何值。
        collectionProbePrefix = "uid\(record.uid.isEmpty ? "空" : "有")型串"
        lastCollectionProbe = "探针：\(collectionProbePrefix)"
        // v81：探针保全——本轮任一出口（返回 / 抛出）
        // 都幂等拼一次原生拉探针段，accountPlaylists /
        // likedPlaylistSongs 抛出错时也不丢失败原因。
        defer { appendNativeFetchProbeSegmentOnce() }
        // v56：mixed 形状探针按轮重置（第一发首页重新抓）。
        lastMixedShapeProbe = ""
        mixedShapeCaptured = false
        // v66（任务四）：收藏集首条键名同轮重置。
        lastMixedEntryKeys = ""
        // v59：create_time 形态探针按轮重置（详情第一页重抓）。
        firstEntryCreateTimeForm = ""
        // v60（任务二）：create_time 路径探针按轮重置。
        firstEntryCreateTimePaths = ""
        createTimePathHitNote = ""
        // 收藏读取与写后复查共用当前扫码账号，不使用另一套网页登录的列表。
        favoriteReadReport = "正在读取收藏"
        let playlists: [QishuiPlaylist]
        do {
            playlists = try await accountPlaylists(record: record)
        } catch is CancellationError {
            favoriteReadReport = "收藏读取已取消"
            throw CancellationError()
        } catch {
            let signedError = error
            let reason = Self.favoriteFailureSummary(signedError)
            favoriteReadReport = "扫码歌单读取失败：\(reason)"
            do {
                if let songs = try await matchingNativeCollection(record: record) {
                    favoriteReadReport += "；官网收藏 \(songs.count)"
                    return songs
                }
                favoriteReadReport += "；官网账号未确认"
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                favoriteReadReport += "；官网收藏读取失败：\(Self.favoriteFailureSummary(error))"
            }
            throw signedError
        }
        // v56：歌单普查——全部歌单的 type / 列表计数 / id 短
        // 哈希入探针。设备实证官方 App 我喜欢 5 首、聚合只读
        // 到 4 首且正是 App 第 2~5 位：疑有第二张「喜欢类」
        // 歌单被认错/漏认，普查先把全账亮出来。
        // v59（任务三）：普查全量打印——每个歌单的「名/计数
        // /id 前缀」都打全（≤6 个、整段 ≤220 字），核对详情
        // 请求用的歌单 id 与列表里「我喜欢的音乐」那条一致。
        var censusParts: [String] = []
        for playlist in playlists.prefix(6) {
            let name = playlist.name.isEmpty
                ? "无名" : String(playlist.name.prefix(8))
            censusParts.append(
                "\(name)·t\(playlist.type)·n\(playlist.trackCount)"
                + "·id\(String(playlist.id.prefix(6)))"
                + "#\(Self.shortHash(playlist.id))"
            )
        }
        if playlists.count > 6 {
            censusParts.append("等\(playlists.count)个")
        }
        var census = censusParts.joined(separator: " ")
        if census.count > 220 {
            census = String(census.prefix(220)) + "…"
        }
        let censusReport = census.isEmpty ? "" : " 普查[\(census)]"
        // v59（任务三）：选歌单复核——优先级：① 名称含
        // 「我喜欢」（官方就叫「我喜欢的音乐」）；② type==1
        // 里列表计数最大者（v56 口径）；③ 名称含「喜欢」。
        // 与 likedFingerprint 共用 pickLikedPlaylist，指纹与
        // 全量同源。12:31 设备实证选单无误（普查计数与详情
        // 一致），本改动是把口径钉死、防多张 type==1 时认错。
        let typeOnes = playlists.filter { $0.type == 1 }
        let liked = Self.pickLikedPlaylist(from: playlists)
        guard let liked else {
            lastCollectionProbe = "探针：\(collectionProbePrefix)"
                + " 歌单\(playlists.count)个 无type1喜欢歌单"
                + censusReport
            appendNativeFetchProbeSegmentOnce()
            throw QishuiError.server("未找到汽水音乐喜欢歌单")
        }
        // v70（任务一）：选中的喜欢单 id 原值存档，供取消
        // 接力 v5 的歌单路删除发带 playlist_id。
        lastLikedPlaylistID = liked.id
        // v62（任务三）：create_time 任意条目侧路径命中按轮
        // 累加——主单首拉、胜出候选、并集候选各计一次（双
        // 拉是同一张单的重拉，不重复计），组装时拼「ct命中
        // a/N」（不只首条、不只首条定标的主路径）。
        var ctHitSum = 0
        var ctTotalSum = 0
        func accumulateCtStats() {
            ctHitSum += lastDetailCtAnyHits
            ctTotalSum += lastDetailCtAnyTotal
        }
        // 安卓 playlistSongs(kind="auto")：先签名，失败换公开路。
        var playlistSongs: [Song]
        do {
            playlistSongs = try await likedPlaylistSongs(
                playlistID: liked.id, ownerID: liked.ownerID,
                record: record, signed: true
            )
        } catch {
            playlistSongs = try await likedPlaylistSongs(
                playlistID: liked.id, ownerID: liked.ownerID,
                record: record, signed: false
            )
        }
        accumulateCtStats()
        // v56：候选补试——主选详情实拉少于其列表自报、或另有
        // type==1 候选自报多于实拉时，逐个试候选详情（上限
        // 2 张、同 signed→unsigned 口径），实拉最丰者胜出并
        // 改用之（普查里若真有 5 首那张，靠这里接上）。试候
        // 选会覆盖歌单探针状态：主选仍胜时先快照后恢复，探
        // 针不串味。胜出在探针标「改用#哈希」。
        var usedLiked = liked
        var alternateNote = ""
        let alternates = typeOnes
            .filter { $0.id != liked.id }
            .sorted { $0.trackCount > $1.trackCount }
        let mainShort = playlistSongs.count < Int(liked.trackCount)
        if mainShort || alternates.contains(
            where: { $0.trackCount > Int64(playlistSongs.count) }
        ) {
            let snapshot = (
                selfCount: playlistSelfCount,
                selfUpdated: playlistSelfUpdated,
                trackIDs: playlistTrackIDs,
                trackIDSource: playlistTrackIDSource,
                idCompleted: playlistIDCompleted,
                detailKeys: playlistDetailKeys,
                pageProbe: playlistPageProbe,
                countDump: playlistSelfCountDump,
                pagesDetail: playlistPagesDetail
            )
            var winner: (playlist: QishuiPlaylist, songs: [Song],
                         ctHits: Int, ctTotal: Int)?
            for alternate in alternates.prefix(2) {
                let attempt: [Song]?
                do {
                    attempt = try await likedPlaylistSongs(
                        playlistID: alternate.id,
                        ownerID: alternate.ownerID,
                        record: record, signed: true
                    )
                } catch {
                    attempt = try? await likedPlaylistSongs(
                        playlistID: alternate.id,
                        ownerID: alternate.ownerID,
                        record: record, signed: false
                    )
                }
                // v62（任务三）：本次尝试的 ct 计数随胜出者
                // 带走（实例计数会被后续调用覆写，先摘出来）。
                let attemptCt = (hits: lastDetailCtAnyHits,
                                 total: lastDetailCtAnyTotal)
                if let attempt, attempt.count > playlistSongs.count,
                   attempt.count > (winner?.songs.count ?? -1) {
                    winner = (alternate, attempt,
                              attemptCt.hits, attemptCt.total)
                }
            }
            if let winner {
                playlistSongs = winner.songs
                usedLiked = winner.playlist
                // v70（任务一）：实际发布用的是胜出候选，
                // 存档 id 同步改记胜出单。
                lastLikedPlaylistID = winner.playlist.id
                alternateNote = " 改用#"
                    + Self.shortHash(winner.playlist.id)
            } else {
                playlistSelfCount = snapshot.selfCount
                playlistSelfUpdated = snapshot.selfUpdated
                playlistTrackIDs = snapshot.trackIDs
                playlistTrackIDSource = snapshot.trackIDSource
                playlistIDCompleted = snapshot.idCompleted
                playlistDetailKeys = snapshot.detailKeys
                playlistPageProbe = snapshot.pageProbe
                playlistSelfCountDump = snapshot.countDump
                playlistPagesDetail = snapshot.pagesDetail
                if !alternates.isEmpty {
                    alternateNote = " 候选试\(min(2, alternates.count))无胜"
                }
            }
            // v62（任务三）：胜出候选的 ct 计数入本轮累加
            // （落选候选不计——只有参与发布并集的拉取计数）。
            if let winner {
                ctHitSum += winner.ctHits
                ctTotalSum += winner.ctTotal
            }
        }
        // v59（任务三）：双拉差分——同一张选中歌单的详情隔
        // 约 1 秒连发第二次（nonce 随 platform 的 _juhe_ts
        // 逐发不同），比两次条数与 ID 集哈希：不同 = 服务端
        // 正在分步传播（12:31 实证 5→6、分钟级最终一致）；
        // 相同而与列表计数不符 = 另有问题（探针注明）。第
        // 二次是更晚的快照、与第一次不同即以第二次为准发
        // 布；第二次失败保留第一次。仅首拉 ≤200 首时做
        // （页数有界、成本可控）。注意第二次调用会把详情侧
        // 探针状态（自报/ID 集/页探针）刷新为第二次的值——
        // 那正是更晚的事实，拼装在后、口径自洽。
        var doubleFetchNote = ""
        if playlistSongs.count <= 200 {
            let firstHash = Self.shortHash(
                playlistSongs.map { $0.id }.sorted()
                    .joined(separator: ",")
            )
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            var second = try? await likedPlaylistSongs(
                playlistID: usedLiked.id,
                ownerID: usedLiked.ownerID,
                record: record, signed: true
            )
            if second == nil {
                second = try? await likedPlaylistSongs(
                    playlistID: usedLiked.id,
                    ownerID: usedLiked.ownerID,
                    record: record, signed: false
                )
            }
            if let second {
                let secondHash = Self.shortHash(
                    second.map { $0.id }.sorted()
                        .joined(separator: ",")
                )
                doubleFetchNote = " 双拉 \(playlistSongs.count)"
                    + "/\(second.count) #\(firstHash)/#\(secondHash)"
                    + (firstHash == secondHash ? " 同" : " 异")
                // 列表计数支持首拉时，保留更完整的一次详情。
                if second.count >= playlistSongs.count
                    || Int64(playlistSongs.count) != usedLiked.trackCount {
                    playlistSongs = second
                }
            } else {
                doubleFetchNote = " 双拉 #\(firstHash)/二拉失败"
            }
            if usedLiked.trackCount > 0,
               Int(usedLiked.trackCount) != playlistSongs.count {
                doubleFetchNote += " 列表\(usedLiked.trackCount)"
                    + "≠详情\(playlistSongs.count)"
            }
        }
        // v62（任务三）：双单并集——普查可见的候选歌单除主
        // 单外逐张拉详情并入。缘起：现行候选补试只认
        // type==1 且有条件触发，普查里那张 type==4 候选单
        // （设备实证 id 尾 747）从未被拉过详情——《遇见》若
        // 在它里面，并集直接接上。候选 = type==1 或 type==4
        // 且非已用主单者，按歌单列表原序；发布集 = 各单条
        // 目按 track id 去重的并集（先到先得保序、主单在
        // 前）。某单签名/公开双路皆败时跳过该单、探针注
        // 明，不连累主单。详情侧探针状态（自报/ID 集/逐条
        // 等）先快照后恢复：已发布探针段的口径仍是主单
        // （胜出者），并集各单的账看本段逐单「单[…]」。
        var unionReport = ""
        do {
            let snapshot = (
                selfCount: playlistSelfCount,
                selfUpdated: playlistSelfUpdated,
                trackIDs: playlistTrackIDs,
                trackIDSource: playlistTrackIDSource,
                idCompleted: playlistIDCompleted,
                detailKeys: playlistDetailKeys,
                pageProbe: playlistPageProbe,
                entryDump: playlistEntryDump,
                entryIDSpace: firstEntryIDSpace,
                duplicateTitle: playlistDuplicateTitle,
                ctNote: createTimePathHitNote,
                countDump: playlistSelfCountDump,
                pagesDetail: playlistPagesDetail
            )
            func playlistNote(
                _ playlist: QishuiPlaylist, _ songs: [Song]
            ) -> String {
                let titles = songs.prefix(5)
                    .map { String($0.title.prefix(6)) }
                    .joined(separator: ",")
                return "单[\(String(playlist.id.suffix(4)))"
                    + " 型t\(playlist.type) 曲数\(songs.count)"
                    + (titles.isEmpty ? "]" : " \(titles)]")
            }
            var unionNotes = [playlistNote(usedLiked, playlistSongs)]
            let unionCandidates = playlists.filter {
                ($0.type == 1 || $0.type == 4)
                    && $0.id != usedLiked.id
            }
            for candidate in unionCandidates {
                var attempt = try? await likedPlaylistSongs(
                    playlistID: candidate.id,
                    ownerID: candidate.ownerID,
                    record: record, signed: true
                )
                if attempt == nil {
                    attempt = try? await likedPlaylistSongs(
                        playlistID: candidate.id,
                        ownerID: candidate.ownerID,
                        record: record, signed: false
                    )
                }
                if let attempt {
                    accumulateCtStats()
                    playlistSongs = Self.mergeCollectionTracks(playlistSongs + attempt)
                    unionNotes.append(
                        playlistNote(candidate, attempt))
                } else {
                    unionNotes.append(
                        "单[\(String(candidate.id.suffix(4)))"
                        + " 型t\(candidate.type) 拉取失败]")
                }
            }
            playlistSelfCount = snapshot.selfCount
            playlistSelfUpdated = snapshot.selfUpdated
            playlistTrackIDs = snapshot.trackIDs
            playlistTrackIDSource = snapshot.trackIDSource
            playlistIDCompleted = snapshot.idCompleted
            playlistDetailKeys = snapshot.detailKeys
            playlistPageProbe = snapshot.pageProbe
            playlistEntryDump = snapshot.entryDump
            firstEntryIDSpace = snapshot.entryIDSpace
            playlistDuplicateTitle = snapshot.duplicateTitle
            createTimePathHitNote = snapshot.ctNote
            playlistSelfCountDump = snapshot.countDump
            playlistPagesDetail = snapshot.pagesDetail
            unionReport = " " + unionNotes.joined(separator: " ")
                + " 并集\(playlistSongs.count)"
        }
        // v48：双集合合并——官方 App 的「我喜欢」= 喜欢歌单 +
        // 收藏集（/me/collection/mixed/）：设备实证新加的歌落进
        // 收藏集、歌单 8 小时不更新（见 V48-NOTES）。收藏集拉取
        // 失败不拖垮整槽（歌单结果照常发布，探针标注失败），
        // 探针分开记「歌单 N / 收藏集 M / 合并 K」。
        // v51：收藏集改三变体探针并集（见 collectedSongsVariant
        // 与 V51-NOTES 改法 3b）——v50 设备实证红心新加的歌两
        // 集合都读不到（歌单 4 / 收藏集 0、实际 5），疑似读法
        // 盲区：a 现行（item_types [track] + 首中提取）、b 全
        // 类型（不带 item_types）、c 全扫提取（扫 mixed 内全
        // 部数组）；每变体原始条数入探针，解析出的曲目取并集
        // 并入合并。b/c 失败只记「错」，不拖垮整槽。
        var collected: [Song] = []
        var collectedNote = ""
        var variantProbe = ""
        let variantA = try? await collectedSongsVariant(
            record: record, itemTypes: ["track"], scanAll: false)
        let variantB = try? await collectedSongsVariant(
            record: record, itemTypes: nil, scanAll: true)
        let variantC = try? await collectedSongsVariant(
            record: record, itemTypes: ["track"], scanAll: true)
        collected = Self.mergeCollectionTracks(
            [variantA, variantB, variantC].compactMap { $0 }.flatMap { $0.songs })
        if variantA == nil, variantB == nil, variantC == nil {
            collectedNote = "（收藏集拉取失败）"
        }
        let counts = [variantA, variantB, variantC].map {
            $0.map { String($0.raw) } ?? "错"
        }
        variantProbe = " 变体 " + counts.joined(separator: "/")
        if let total = variantA?.totalNum {
            variantProbe += "（共\(total)）"
        }
        var nativeSongs: [Song] = []
        var nativeReport = "未连接同一汽水账号"
        do {
            if let songs = try await matchingNativeCollection(record: record) {
                nativeSongs = songs
                nativeReport = String(songs.count)
            }
        } catch {
            nativeReport = "请求失败"
        }
        // 合并：歌单序在前、收藏集独有曲目按其自身序追加；去重
        // 按 track id，并把条目级 media_id（qishuiMediaID）当同
        // 一首歌的别名键防两集合命名空间不同造成重复行。
        let merged = Self.mergeCollectionTracks(playlistSongs + collected + nativeSongs)
        // v56：《我怀念的》单曲核查——设备实证它就是官方
        // App 我喜欢第 1 位、聚合独缺的一首。已在合并里则
        // 记一句；不在则按歌名搜索定位、拉实体详情，把实体
        // 里 collect/like/fav 类标记字段名+值打进探针，确认
        // 账号维度认不认这首的红心；若标记为真（账号侧确实
        // 收藏了、只是任何列表都读不到），把搜索命中的这首
        // 直接补入合并（来源 = 搜索+实体标记核验），探针标
        // 「单曲补入 +1」。核查失败只记原因、不拖垮整槽。
        // v58：补入判据已按双条件纠偏（孙燕姿版 + 用户标记
        // 严格为真），详见 missingSongProbe 注释。
        // v59：目标作废、核查降级为只报不补（见下方调用处与
        // missingSongProbe 的 v59 注释），上段 v56 的「补入」
        // 叙述自此失效。
        var singleNote = ""
        if merged.contains(where: { $0.title.contains("我怀念的") }) {
            singleNote = " 单曲《我怀念的》已在列表"
        } else {
            // v59（任务六降级）：核查只报不补——《我怀念的》
            // 已不在官方列表（用户此前测试时取消了），目标
            // 作废；探针结论只记进本行，绝不据此增删列表。
            let probe = await missingSongProbe(record: record)
            singleNote = probe.note
        }
        // v51：歌单数后拼服务端自报（有才拼），收藏集数后拼
        // 变体原始计数——判读：自报 ≠ 实拉 = 服务端生成滞后；
        // 自报 = 实拉 ≠ 实际 = 缺的歌不在歌单系统，看变体哪
        // 一档捞得到它。
        var selfReport = ""
        if let selfCount = playlistSelfCount {
            selfReport = "（自报 \(selfCount)"
            if let updated = playlistSelfUpdated {
                selfReport += " 更新 \(updated)"
            }
            selfReport += "）"
        }
        // v63（任务一）：自报计数全量转储段（抓到才拼）——
        // 与上方候选键表版「自报 N」并读：那边是认出的计数、
        // 这边是服务端在 base_info/stats/resource_cnt/顶层
        // 实际给了的全部数值，对照定自报总数到底是多少。
        let countDumpReport = playlistSelfCountDump.isEmpty
            ? "" : " 自报[\(playlistSelfCountDump)]"
        // v52：列表级自报（账号歌单条目自带计数）与 ID 全集
        // 对差结果——tracks 按补全前的实拉数计（总数减补回
        // 数），缺口与补回数一眼可读。
        var listReport = ""
        if usedLiked.trackCount > 0 {
            listReport = "（列表报 \(usedLiked.trackCount)）"
        }
        // v53：ID 集段强制可见——没抓到也明写「未见」（v52
        // 没抓到时整段消失，截图上分不清是没执行还是没认
        // 出）；键名清单（详情顶层 / 条目，各截断 40 字、只
        // 键名）一并入探针，下一版按真实字段名对症。
        var idReport = "（ID集 未见）"
        if !playlistTrackIDs.isEmpty {
            let tracks = playlistSongs.count - playlistIDCompleted
            idReport = "（ID集 \(playlistTrackIDs.count)"
                + (playlistTrackIDSource.isEmpty
                    ? "" : "@\(playlistTrackIDSource)")
                + "/tracks \(tracks)"
            if playlistIDCompleted > 0 {
                idReport += " ID补全 +\(playlistIDCompleted)"
            }
            idReport += "）"
        }
        var keyReport = ""
        if !playlistDetailKeys.isEmpty {
            // v57：截断放宽 40 → 160（顶层键全名 + pl 子键要
            // 看得全，"play…"式截断不再发生）。
            keyReport += " 详情键："
                + String(playlistDetailKeys.prefix(160))
        }
        if !usedLiked.keyNames.isEmpty {
            keyReport += " 条目键："
                + String(usedLiked.keyNames.prefix(40))
        }
        // v54：页级探针段（翻页过程：页数/每页数/has 末值/
        // 停因）——缺的歌在下一页的话，这里直接见分晓。
        let pageReport = playlistPageProbe.isEmpty
            ? "" : "（\(playlistPageProbe)）"
        // v63（任务一）：逐页转储段（每页实体数 + 标题，
        // 整段截 260 字）——游标驱动翻页后每页拉到什么，
        // 与页探针的计数串并读。
        let pagesDetailReport = playlistPagesDetail.isEmpty
            ? "" : " " + String(playlistPagesDetail.prefix(260))
        // v56：mixed 形状段（顶层键 + total 类原值，抓到才拼）。
        let mixedReport = lastMixedShapeProbe.isEmpty
            ? "" : " mixed[\(lastMixedShapeProbe)]"
        // v59（任务五）：create_time 形态段（抓到才拼）。
        var createTimeReport = firstEntryCreateTimeForm.isEmpty
            ? "" : " 首条ct[\(firstEntryCreateTimeForm)]"
        // v60（任务二）：递归路径清单（截断）+ 主路径命中段。
        if !firstEntryCreateTimePaths.isEmpty {
            createTimeReport += " 路径["
                + String(firstEntryCreateTimePaths.prefix(120))
                + "]"
        }
        if !createTimePathHitNote.isEmpty {
            createTimeReport += " \(createTimePathHitNote)"
        }
        // v62（任务三）：任意条目侧路径 ct 命中（本轮参与
        // 并集的各单累加，逐条递归扫、不只首条）。
        if ctTotalSum > 0 {
            createTimeReport += " ct命中 \(ctHitSum)/\(ctTotalSum)"
        }
        lastCollectionProbe = "探针：\(collectionProbePrefix)"
            + " 歌单 \(playlistSongs.count)\(selfReport)"
            + "\(countDumpReport)"
            + "\(listReport)\(idReport)\(pageReport)"
            + "\(pagesDetailReport)\(keyReport)"
            + "\(createTimeReport)"
            + "\(censusReport)\(alternateNote)\(doubleFetchNote)"
            + "\(unionReport)"
            + " / 收藏集 \(collected.count)\(variantProbe)"
            + "\(mixedReport)"
            + " / 合并 \(merged.count)\(collectedNote)"
            + singleNote
        // v60（任务三）：曲目名单——本次合并发布的全部标题
        // （每首截 8 字、顿号连接、整段截断），用户可逐首对
        // 官方名单点名缺哪首；歌单原始解析有同 id 重复时附
        // 注「重复:<标题>」。
        let nameList = merged
            .map { String($0.title.prefix(8)) }
            .joined(separator: "、")
        var nameReport = " 名单["
            + String(nameList.prefix(200)) + "]"
        if !playlistDuplicateTitle.isEmpty {
            nameReport += " 重复:\(playlistDuplicateTitle)"
        }
        lastCollectionProbe += nameReport
        // v61（任务三）：逐条转储段（原始 vs 解析 + 拒收条
        // 目形状）——《遇见》是被拒收还是未下发，看这一段。
        if !playlistEntryDump.isEmpty {
            lastCollectionProbe += " 逐条[\(playlistEntryDump)]"
        }
        // v66（任务二）：首条 id 空间段——这首歌在歌单上下文
        // 里有几种 id、各自尾号，取消接力对着它选弹药。
        if !firstEntryIDSpace.isEmpty {
            lastCollectionProbe += " 条目键[\(firstEntryIDSpace)]"
        }
        // v66（任务四）：收藏集首条键名段（探针尾）——收藏记
        // 录自身的 id 若在收藏集条目里，看键名定字段。
        if !lastMixedEntryKeys.isEmpty {
            lastCollectionProbe += " 收藏集条[\(lastMixedEntryKeys)]"
        }
        // v73：原生拉探针段拼尾（本轮真发过原生拉才有值；
        // 无 Cookie / 未发时为空串、不拼）。v81：改走幂等
        // 拼尾，与 likedSongs 出口的 defer 收口不重复。
        appendNativeFetchProbeSegmentOnce()
        favoriteReadReport = "歌单自报 \(liked.trackCount)；歌单合并 \(playlistSongs.count)"
            + "；收藏集 \(collected.count)；官网收藏 \(nativeReport)；最终 \(merged.count)"
            + "\n有效收藏时间 \(merged.filter { ($0.favoriteTime ?? 0) > 0 }.count)/\(merged.count)"
            + "\n收藏集原始条数 \(counts.joined(separator: "/"))"
            + "\n" + favoriteDetailReport
        return merged
    }

    /// v59（任务五）：原始值形态描述——类型 + 值前 20 字符，
    /// 只供探针判读字段形状（create_time 是纯数字串/微秒
    /// /ISO 串），不记全值。
    static func rawValueForm(_ raw: Any?) -> String {
        guard let raw else { return "无" }
        if let number = raw as? NSNumber {
            return "数:" + String(number.stringValue.prefix(20))
        }
        if let text = raw as? String {
            return "串:" + String(text.prefix(20))
        }
        return "其他:\(type(of: raw))"
    }

    /// v59（任务五）：create_time 多形态解析（毫秒）——v58
    /// 只借 extractFavoriteTime 的 Int64 口径：16 位微秒、
    /// 带小数的秒、ISO 字符串全灭（设备覆盖率 0/5）。现按
    /// 形态分流：NSNumber / 纯数字串 / 带小数串走数值路
    /// （≥1e15 按微秒 /1000、1e9–1e12 间按秒 ×1000、其余
    /// 按毫秒），含 -/T/空格的串走 ISO8601（带与不带小数
    /// 秒）与「yyyy-MM-dd HH:mm:ss」兜底；结果统一过合法
    /// 窗口 [2000-01-01, 明天]。全程 Double 中转、窗口内才
    /// 转 Int64，防溢出。仍只从条目侧取、不读实体。
    static func favoriteMillisFromRaw(_ raw: Any) -> Int64 {
        var millis: Double?
        if let number = raw as? NSNumber {
            millis = number.doubleValue
        } else if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if let value = Double(trimmed) {
                millis = value
            } else {
                let iso = ISO8601DateFormatter()
                if let date = iso.date(from: trimmed) {
                    millis = date.timeIntervalSince1970 * 1000
                } else {
                    let isoFractional = ISO8601DateFormatter()
                    isoFractional.formatOptions = [
                        .withInternetDateTime, .withFractionalSeconds,
                    ]
                    if let date = isoFractional.date(from: trimmed) {
                        millis = date.timeIntervalSince1970 * 1000
                    } else {
                        let spaceForm = DateFormatter()
                        spaceForm.dateFormat = "yyyy-MM-dd HH:mm:ss"
                        spaceForm.timeZone = TimeZone(
                            secondsFromGMT: 8 * 3600
                        )
                        if let date = spaceForm.date(from: trimmed) {
                            millis = date.timeIntervalSince1970 * 1000
                        }
                    }
                }
            }
        }
        guard var v = millis, v > 0 else { return 0 }
        if v >= 1e15 { v /= 1000 }
        else if v >= 1e9, v < 1e12 { v *= 1000 }
        let nowMs = Date().timeIntervalSince1970 * 1000
        guard v >= 946_684_800_000, v <= nowMs + 86_400_000 else {
            return 0
        }
        return Int64(v)
    }

    /// v60（任务二）：create_time 键路径递归扫描（深度 ≤3，
    /// 只下钻 dict 与「dict 数组的首元」）：返回全部命中路径
    /// （点分、字典序遍历、保序），形如
    /// media.track_entity.create_time。v59 只探条目顶层报
    /// 「无」，本版据此定 create_time 的真实层级。
    static func createTimePaths(
        in dict: [String: Any], prefix: String = "", depth: Int = 1
    ) -> [String] {
        var out: [String] = []
        for key in dict.keys.sorted() {
            let path = prefix.isEmpty ? key : prefix + "." + key
            if key == "create_time" { out.append(path) }
            guard depth < 3, let value = dict[key] else { continue }
            if let child = value as? [String: Any] {
                out += createTimePaths(
                    in: child, prefix: path, depth: depth + 1)
            } else if let array = value as? [[String: Any]],
                      let first = array.first {
                out += createTimePaths(
                    in: first, prefix: path + "[]", depth: depth + 1)
            }
        }
        return out
    }

    /// v60（任务二）：trackEntity(from:) 的键路径版——按同一
    /// 候选序返回实体 dict 在条目内的路径（空数组 = 条目自
    /// 身即实体），供 create_time 路径分层判读。
    static func trackEntityPath(in item: [String: Any]) -> [String] {
        if !QishuiJSON.obj(item, "track_entity").isEmpty {
            return ["track_entity"]
        }
        let entityMedia = QishuiJSON.obj(
            QishuiJSON.obj(item, "entity"), "media")
        if !QishuiJSON.obj(entityMedia, "track_entity").isEmpty {
            return ["entity", "media", "track_entity"]
        }
        if !QishuiJSON.obj(QishuiJSON.obj(item, "media"),
                           "track_entity").isEmpty {
            return ["media", "track_entity"]
        }
        if !QishuiJSON.obj(QishuiJSON.obj(item, "entity"),
                           "track").isEmpty {
            return ["entity", "track"]
        }
        if !QishuiJSON.obj(item, "track").isEmpty {
            return ["track"]
        }
        return []
    }

    /// v60（任务二）：路径分层——命中路径经过 track_entity /
    /// base_info 任一键、或落在实体 dict 之内（实体路径为其
    /// 前缀），记实体层。实体层是歌曲本体，其 create_time
    /// 是曲目创建时间、不是收藏时间，禁止提取。
    static func isEntityLayerPath(
        _ path: String, entityPath: [String]
    ) -> Bool {
        let parts = path.split(separator: ".").map(String.init)
        if parts.contains("track_entity")
            || parts.contains("base_info") {
            return true
        }
        if !entityPath.isEmpty, parts.count > entityPath.count,
           Array(parts.prefix(entityPath.count)) == entityPath {
            return true
        }
        return false
    }

    /// v60（任务二）：按点分路径取嵌套值（路径段带 [] 后缀
    /// = 取该键数组的首元），取不到为 nil。
    static func valueAtPath(
        _ parts: [String], in dict: [String: Any]
    ) -> Any? {
        var current: Any = dict
        for part in parts {
            if part.hasSuffix("[]") {
                let key = String(part.dropLast(2))
                guard let container = current as? [String: Any],
                      let array = container[key] as? [[String: Any]],
                      let first = array.first else { return nil }
                current = first
            } else {
                guard let container = current as? [String: Any],
                      let next = container[part] else { return nil }
                current = next
            }
        }
        return current
    }

    /// v60（任务二）：条目侧 create_time 提取——在给定 dict
    /// （条目或其包裹）内递归找 create_time（深度 ≤3），只认
    /// 条目侧包裹层的路径（条目被加入歌单的记录层）；实体层
    /// 路径禁用（见 isEntityLayerPath）。按路径浅 → 深取第
    /// 一个能解析出合法毫秒的值（形态解析沿用
    /// favoriteMillisFromRaw：秒/毫秒/微秒/小数秒/ISO）。
    /// 给定 dict 本身即实体（无独立包裹层）时返回 0。
    static func entrySideCreateTimeMillis(
        from dict: [String: Any]
    ) -> Int64 {
        let entityPath = trackEntityPath(in: dict)
        guard !entityPath.isEmpty else { return 0 }
        let candidates = createTimePaths(in: dict)
            .filter { !isEntityLayerPath($0, entityPath: entityPath) }
            .sorted { a, b in
                a.split(separator: ".").count
                    < b.split(separator: ".").count
            }
        for path in candidates {
            let parts = path.split(separator: ".").map(String.init)
            if let raw = valueAtPath(parts, in: dict) {
                let millis = favoriteMillisFromRaw(raw)
                if millis != 0 { return millis }
            }
        }
        return 0
    }

    /// v56：id 短哈希（FNV-1a 截断 4 位 hex，确定性、不随机）
    /// ——探针里标识歌单/歌曲用，不打印原始 id。
    static func shortHash(_ text: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        let hex = String(hash % 65_536, radix: 16)
        return String(repeating: "0", count: max(0, 4 - hex.count))
            + hex
    }

    /// v58：《我怀念的》单曲核查（双条件纠偏）——v57 的补入
    /// 判据是错的：设备实证它把崔佳莹版补了进来（探针原文
    /// 「media_state.is_collected=false … count_collected=
    /// 205000 标记为真」——全局统计被 collectFlags 的任一为
    /// 真误判成用户标记，且候选只按标题收、艺人仅排序优先）。
    /// 本版补入须双条件缺一不可：① 候选与拉回的实体都必须
    /// 标题含「我怀念的」且艺人含「孙燕姿」（异版直接跳过、
    /// 记「实体异版」）；② 用户维度标记严格为真（仅认
    /// is_collected 类用户状态字段，见 userCollectedFlag；
    /// count_collected / collect_mocked 等全局统计永不作数）。
    /// 孙燕姿版实体可达但标记 false → 探针如实写「实体可
    /// 达·用户标记 false」、不补任何东西。路线结构沿 v57：
    /// 候选（上限 4）× ID 双形（track / media）× mget 签名 /
    /// 公开双路，全灭留凝缩失败矩阵。核查请求随调用方
    /// likedSongs 的 load 生命周期走（v57 起即如此，不变）。
    /// v59（任务六降级）：核查目标作废——《我怀念的》已不
    /// 在官方我喜欢里（用户 2026-11-30 12:30 确认此前测试
    /// 时取消了）。本探针降为纯观察：双条件判据与结论口径
    /// 全保留、候选扩到 2 页搜索（收集 ≤12、探针打前 3 个
    /// 「标题-歌手」+同名总数），但**绝不据此增删列表**
    /// （appendSong 恒 nil）；汽水列表的对齐靠任务一的长
    /// 收敛（ID 集稳定判据），不再靠单曲补入。
    private func missingSongProbe(
        record: QishuiRecord
    ) async -> (note: String, appendSong: Song?) {
        let rawItems = await searchRawTracks(
            keyword: "我怀念的", record: record
        )
        struct Candidate {
            var song: Song
            var mediaID: String?
        }
        var candidates: [Candidate] = []
        var sawSameTitle = false
        // v59（任务六）：同名候选预览——前 3 个「标题-歌手」
        // （各截断 30 字）与同名总数入探针，「无孙燕姿版」
        // 的结论从此可核查（候选到底是谁一目了然）。
        var sameTitleCount = 0
        var previewParts: [String] = []
        for item in rawItems {
            let entity = QishuiJSON.obj(item, "entity")
            let parsed = entity.isEmpty ? item : entity
            guard let song = Self.song(from: parsed),
                  song.title.contains("我怀念的") else { continue }
            sawSameTitle = true
            sameTitleCount += 1
            if previewParts.count < 3 {
                previewParts.append(
                    String("\(song.title)-\(song.artist)".prefix(30))
                )
            }
            // v58 条件①（候选关）：艺人不符直接跳过——同名
            // 异版（崔佳莹版）连候选都不许进。
            guard song.artist.contains("孙燕姿") else { continue }
            // v59：候选收集上限 12（搜索 2 页口径）；路线试
            // 探仍只取前 4（见下方 prefix(4)），成本不放大。
            if candidates.count >= 12 { continue }
            let mediaID = Self.entryMediaID(item)
                ?? (entity.isEmpty ? nil : Self.entryMediaID(entity))
            candidates.append(Candidate(song: song, mediaID: mediaID))
        }
        let preview = sameTitleCount == 0 ? ""
            : " 候选\(sameTitleCount)["
                + previewParts.joined(separator: " / ") + "]"
        if candidates.isEmpty {
            return (sawSameTitle
                ? " 单曲核查：同名候选无孙燕姿版" + preview
                : " 单曲核查：搜索无《我怀念的》候选", nil)
        }
        var matrix: [String] = []
        // 实体可达但未过条件②的最好证据（false 优先于无字段）。
        var reachableFalse: String?
        var reachableNoFlag: String?
        // v59：标记为真的证据（只记录、永不补入）。
        var reachableTrue: String?
        for candidate in candidates.prefix(4) {
            let hash = Self.shortHash(candidate.song.id)
            var routes: [(id: String, form: String, signed: Bool)] = [
                (candidate.song.id, "t", true),
                (candidate.song.id, "t", false),
            ]
            if let mediaID = candidate.mediaID,
               mediaID != candidate.song.id {
                routes.append((mediaID, "m", true))
                routes.append((mediaID, "m", false))
            }
            var routeNotes: [String] = []
            for route in routes {
                let label = "\(route.form)\(route.signed ? "签" : "公")"
                do {
                    let entity = try await trackEntity(
                        id: route.id, record: record,
                        signed: route.signed
                    )
                    guard let song = Self.songFromCollectionEntry(
                        entity
                    ) else {
                        routeNotes.append("\(label):实体不可解析")
                        continue
                    }
                    // v58 条件①（实体关）：mget 拉回的实体再
                    // 验标题+艺人，异版不补、继续下一路。
                    guard song.title.contains("我怀念的"),
                          song.artist.contains("孙燕姿") else {
                        routeNotes.append("\(label):实体异版")
                        continue
                    }
                    // 标记字段清单只作探针展示，不参与判定。
                    let scan = Self.collectFlags(in: entity)
                    let flagsText = scan.flags.isEmpty
                        ? " 无红心标记字段"
                        : " " + scan.flags.joined(separator: " ")
                    // v58 条件②：仅用户维度标记严格为真才算
                    // 「账号侧确实收藏了」。
                    // v59（任务六降级）：命中也只记证据、不补
                    // 入——目标歌已不在官方列表，列表对齐靠
                    // 收敛重试，不靠单曲核查增删。
                    switch Self.userCollectedFlag(in: entity) {
                    case .some(true):
                        if reachableTrue == nil {
                            reachableTrue = "#\(hash) 命中[\(label)]"
                                + flagsText
                        }
                        routeNotes.append("\(label):标记true")
                    case .some(false):
                        if reachableFalse == nil {
                            reachableFalse = "#\(hash) 命中[\(label)]"
                                + flagsText
                        }
                        routeNotes.append("\(label):标记false")
                    case .none:
                        if reachableNoFlag == nil {
                            reachableNoFlag = "#\(hash) 命中[\(label)]"
                                + flagsText
                        }
                        routeNotes.append("\(label):无用户标记")
                    }
                } catch {
                    routeNotes.append(
                        "\(label):\(Self.shortReason(error))"
                    )
                }
            }
            matrix.append("#\(hash)[\(routeNotes.joined(separator: " "))]")
        }
        // v59：标记为真也只是记录（不补入）——结论如实落字。
        if let reachableTrue {
            var note = " 单曲核查：" + reachableTrue
                + " 用户标记为真（仅记录·不补入）" + preview
            if note.count > 200 {
                note = String(note.prefix(200)) + "…"
            }
            return (note, nil)
        }
        // 没补入：优先报「实体可达·用户标记 false」（孙燕姿版
        // 明明在、只是用户标记为假——与全灭是两回事）。
        if let reachableFalse {
            var note = " 单曲核查：" + reachableFalse
                + " 实体可达·用户标记 false"
            if note.count > 200 {
                note = String(note.prefix(200)) + "…"
            }
            return (note, nil)
        }
        if let reachableNoFlag {
            var note = " 单曲核查：" + reachableNoFlag
                + " 实体可达·无用户标记"
            if note.count > 200 {
                note = String(note.prefix(200)) + "…"
            }
            return (note, nil)
        }
        var note = " 单曲核查全灭："
            + matrix.joined(separator: " ")
        if note.count > 200 {
            note = String(note.prefix(200)) + "…"
        }
        return (note, nil)
    }

    /// v58（任务四纠偏）：用户维度收藏标记严格判定——只认
    /// is_collected 这类「当前用户是否收藏」字段：实体顶层，
    /// 或键名为 state / *_state 的子字典（如 media_state）。
    /// 全局统计（media_stats.count_collected、collect_mocked
    /// 等）永远不算用户标记（v57 误判根源）。返回 nil = 实体
    /// 里没有用户状态字段（不可判，不等于 false）。
    private static func userCollectedFlag(
        in entity: [String: Any]
    ) -> Bool? {
        func strictValue(_ value: Any?) -> Bool? {
            guard let value else { return nil }
            if let flag = value as? Bool { return flag }
            if let number = value as? NSNumber {
                return number.doubleValue != 0
            }
            if let string = value as? String {
                let lowered = string.lowercased()
                if lowered == "true" || lowered == "1" { return true }
                if lowered == "false" || lowered == "0" { return false }
            }
            return nil
        }
        if let verdict = strictValue(entity["is_collected"]) {
            return verdict
        }
        for key in entity.keys.sorted() {
            guard key == "state" || key.hasSuffix("_state"),
                  let sub = entity[key] as? [String: Any]
            else { continue }
            if let verdict = strictValue(sub["is_collected"]) {
                return verdict
            }
        }
        return nil
    }

    /// v57：单曲核查的标记扫描（自 v56 missingSongProbe 提
    /// 出）：扫实体顶层及一层子字典里键名含 collect / like /
    /// fav 的字段，返回「字段=值」清单与任一为真。
    /// v58：清单只作探针展示；anyTrue 不再参与任何判定（它
    /// 把全局统计 count_collected 也算「真」，正是 v57 误补
    /// 异版的根源）——补入判定只看 userCollectedFlag。
    private static func collectFlags(
        in entity: [String: Any]
    ) -> (flags: [String], anyTrue: Bool) {
        var flags: [String] = []
        var anyTrue = false
        func scan(_ dict: [String: Any], prefix: String) {
            for key in dict.keys.sorted() {
                let lowered = key.lowercased()
                guard lowered.contains("collect")
                    || lowered.contains("like")
                    || lowered.contains("fav")
                else { continue }
                let value = dict[key]
                let text: String
                if let flag = value as? Bool {
                    text = flag ? "true" : "false"
                    if flag { anyTrue = true }
                } else if let number = value as? NSNumber {
                    text = number.stringValue
                    if number.doubleValue != 0 { anyTrue = true }
                } else if let string = value as? String {
                    text = String(string.prefix(12))
                    if text == "true" || text == "1" {
                        anyTrue = true
                    }
                } else {
                    text = "…"
                }
                flags.append("\(prefix)\(key)=\(text)")
            }
        }
        scan(entity, prefix: "")
        for key in entity.keys.sorted() {
            if let sub = entity[key] as? [String: Any] {
                scan(sub, prefix: key + ".")
            }
        }
        return (flags, anyTrue)
    }

    /// v57：失败原因凝缩（失败矩阵用，≤8 字）：已知形状归类
    /// （登录失效/空/网络/取消），其余截断原文——矩阵里要的
    /// 是可判读的类别，不是整段错误文。
    private static func shortReason(_ error: Error) -> String {
        let message = error.localizedDescription
        if message.contains("登录失效") || message.contains("登录已过期") {
            return "登录失效"
        }
        if message.contains("没有返回歌曲信息") { return "空" }
        if message.contains("已取消") || message.contains("cancel") {
            return "取消"
        }
        if message.contains("网络") || message.contains("连接")
            || message.contains("超时") || message.contains("timed out") {
            return "网络"
        }
        return String(message.prefix(8))
    }

    /// v57：原始搜索条目（单曲核查专用）——与 search() 同
    /// 请求形状只拉第一页 tracks 组原始条目：search() 的
    /// [Song] 出口会丢条目级 media_id（media 形 ID 的唯一
    /// 来源），核查需要原始字典。失败返回空数组（核查降级
    /// 为「无候选」，不拖垮整槽）。
    private func searchRawTracks(
        keyword: String, record: QishuiRecord?
    ) async -> [[String: Any]] {
        let searchID = String(Int(Date().timeIntervalSince1970 * 1000))
        var items: [[String: Any]] = []
        var cursor = "0"
        // v59（任务六）：扩到 2 页（与 search() 同游标口径：
        // result_groups 里 tracks 组的 next_cursor/has_more）。
        for _ in 0..<2 {
            guard let data = try? await platform(path: "/search/", body: [
                "q": keyword, "cursor": cursor,
                "search_id": searchID, "from_search_id": searchID,
                "search_method": "input", "search_type": "track",
                "search_scene": "normal", "scene_name": "search",
                "ab_param": "", "last_viewed_media": [String: Any](),
            ], signed: false, record: record) else { break }
            let groups = QishuiJSON.arr(data, "result_groups")
            guard let group = groups.first(where: {
                QishuiJSON.str($0, "id") == "tracks"
            }) ?? groups.first else { break }
            let page = QishuiJSON.arr(group, "data")
            items += page
            let next = QishuiJSON.str(group, "next_cursor")
            guard QishuiJSON.bool(group, "has_more"),
                  !page.isEmpty, !next.isEmpty, next != cursor
            else { break }
            cursor = next
        }
        return items
    }

    /// v56：我喜欢指纹（前台快轮询专用）——只拉喜欢歌单详情
    /// 第一页（与 likedPlaylistSongs 首页同请求形状，signed
    /// 失败退 unsigned，与 likedSongs 的歌单路同口径），指纹
    /// = 第一页曲目 ID 序 + has_more，只判等/不等，不产出歌曲。
    /// 任一环失败回 nil（轮询本 tick 跳过汽水槽、基线不动）；
    /// 不写 lastCollectionProbe 等探针状态，不与全量路互相污染。
    /// v87：指纹改原生——原生拉首面（50 条）的条数 + id
    /// 集，与 likedSongs() 同源；收敛层只比字符串相等
    ///（汽水 authority 恒 nil），格式与旧路同形
    ///（n<数>|<id,…>|m<0/1>，原生拉无分页概念恒 m0）。
    func likedFingerprint() async -> String? {
        guard let cookie = passportCookie, !cookie.isEmpty,
              let songs = await nativeLikedSongs(cookie: cookie)
        else { return nil }
        let ids = songs.map { $0.id }
        return "n\(songs.count)|"
            + ids.joined(separator: ",") + "|m0"
    }

    /// v87 起休眠（原生 likedFingerprint() 接管），留树备查。
    func likedFingerprint(record: QishuiRecord) async -> String? {
        let playlists = try? await accountPlaylists(record: record)
        // v59：选单口径与 likedSongs 共用 pickLikedPlaylist；
        // 指纹纳入歌单列表计数（n）——服务端分步传播时列表
        // 计数先变，指纹察觉后立刻触发槽刷新（任务一配套）。
        guard let playlists,
              let liked = Self.pickLikedPlaylist(from: playlists)
        else { return nil }
        // v70（任务一）：指纹路选单同口径存档喜欢单 id
        //（轮询高频，正好替 setCollected 保持新鲜）。
        lastLikedPlaylistID = liked.id
        let body: [String: Any] = [
            "playlist_id": liked.id, "owner_id": liked.ownerID,
            "count": 100, "cursor": "", "type": 1,
        ]
        let data: [String: Any]
        if let signed = try? await platform(
            path: "/playlist/detail/", body: body,
            signed: true, record: record
        ) {
            data = signed
        } else if let unsigned = try? await platform(
            path: "/playlist/detail/", body: body,
            signed: false, record: record
        ) {
            data = unsigned
        } else { return nil }
        var entries = QishuiJSON.arr(data, "media_entities")
        if entries.isEmpty {
            entries = QishuiJSON.arr(data, "media_list")
        }
        let ids = entries.compactMap {
            Self.songFromCollectionEntry($0)?.id
        }
        let hasMore = ["has_more", "hasMore", "has_next", "more"]
            .contains { QishuiJSON.bool(data, $0) }
        return "n\(liked.trackCount)|"
            + ids.joined(separator: ",")
            + "|m" + (hasMore ? "1" : "0")
    }

    /// v51：收藏集单变体结果（原始条数 = 提取到的条目数、
    /// 解析前；totalNum = 首页响应 data.total_num 自报）。
    private struct CollectionVariantResult {
        var songs: [Song]
        var raw: Int
        var totalNum: Int?
    }

    /// v48：收藏集曲目（/me/collection/mixed/，签名）分页拉全——
    /// v40 已打通的读法原样恢复（v42 改歌单路时随 likedSongs
    /// 一并删除，自 v40 暂存找回）：body {count 100, cursor,
    /// item_types ["track"]}、首游标 ""、条目走 collectionEntries
    /// 多层下钻、分页字段 data 层优先 mixed 内层次之、逐条
    /// appendTracks（条目级类型过滤 + songFromCollectionEntry）。
    /// v51：参数化为变体（itemTypes nil = 不带过滤参数；
    /// scanAll = 提取改走 collectionEntriesAll 全扫），供
    /// likedSongs 三变体探针并集（改法见 V51-NOTES 3b）。
    private func collectedSongsVariant(
        record: QishuiRecord, itemTypes: [String]?, scanAll: Bool,
        requireComplete: Bool = false
    ) async throws -> CollectionVariantResult {
        var songs: [Song] = []
        var raw = 0
        var totalNum: Int?
        var cursor = ""
        var seenCursors: Set<String> = []
        var reachedEnd = false
        for _ in 0..<500 {
            guard seenCursors.insert(cursor).inserted else { break }
            var body: [String: Any] = ["count": 100, "cursor": cursor]
            if let itemTypes { body["item_types"] = itemTypes }
            let data = try await platform(
                path: "/me/collection/mixed/", body: body,
                signed: true, record: record
            )
            if cursor.isEmpty {
                let total = QishuiJSON.num(data, "total_num")
                if total > 0 { totalNum = Int(total) }
                // v56：响应形状原样抓一次（本轮第一发）：顶层
                // 键名全列 + total/count 类字段原值——变体三路
                // 都读 0 时，先分清是服务端真 0 还是条目藏在
                // 没认出的键下面。
                if !mixedShapeCaptured {
                    mixedShapeCaptured = true
                    var shape = data.keys.sorted()
                        .joined(separator: ",")
                    if shape.count > 60 {
                        shape = String(shape.prefix(60)) + "…"
                    }
                    for key in ["total_num", "total", "count",
                                "song_count", "media_count"] {
                        if data[key] != nil {
                            shape += " \(key)=\(QishuiJSON.num(data, key))"
                        }
                    }
                    lastMixedShapeProbe = shape
                    // v66（任务四）：首条条目键名同轮抓一次（只
                    // 键名、只读不解析不发布）：提取口径与本变
                    // 体一致，纯函数对首页重算一次即可。
                    let probeEntries = scanAll
                        ? collectionEntriesAll(from: data)
                        : collectionEntries(from: data).entries
                    if let firstEntry = probeEntries.first {
                        lastMixedEntryKeys = String(
                            firstEntry.keys.sorted()
                                .joined(separator: ",")
                                .prefix(120))
                    }
                }
            }
            let entries = scanAll
                ? collectionEntriesAll(from: data)
                : collectionEntries(from: data).entries
            if requireComplete, data.isEmpty {
                throw QishuiError.server("汽水音乐收藏集返回不完整")
            }
            raw += entries.count
            for entry in entries {
                _ = appendTracks(fromCollectionEntry: entry, into: &songs)
            }
            let mixed = QishuiJSON.obj(data, "mixed_collections")
            var hasMore = QishuiJSON.bool(data, "has_more")
            var next = QishuiJSON.str(data, "next_cursor")
            if data["has_more"] == nil, !mixed.isEmpty {
                hasMore = QishuiJSON.bool(mixed, "has_more")
            }
            if next.isEmpty, !mixed.isEmpty {
                next = QishuiJSON.str(mixed, "next_cursor")
            }
            if next.isEmpty {
                reachedEnd = !hasMore
                break
            }
            guard next != cursor else { break }
            cursor = next
        }
        var seen: Set<String> = []
        let deduped = songs.filter { seen.insert($0.id).inserted }
        if requireComplete,
           !reachedEnd || (totalNum ?? 0) > raw || (raw > 0 && songs.isEmpty) {
            throw QishuiError.server("汽水音乐收藏集返回不完整")
        }
        return CollectionVariantResult(
            songs: deduped, raw: raw, totalNum: totalNum
        )
    }

    /// v51：收藏集全扫提取——与 collectionEntries（只取首中
    /// 一个数组）相对：data 层候选键数组 + mixed 对象内全部
    /// 数组值（及其一层子对象内的数组）+ data 层其余字典数
    /// 组，全部拼接返回。多分类数组并存时后面的分类不再被
    /// 首中截断；条目级类型过滤仍由 appendTracks 把关。
    private func collectionEntriesAll(
        from data: [String: Any]
    ) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for key in ["mixed_collections", "items", "media",
                    "media_list"] {
            out += QishuiJSON.arr(data, key)
        }
        let mixed = QishuiJSON.obj(data, "mixed_collections")
        if !mixed.isEmpty {
            for value in mixed.values {
                if let array = value as? [[String: Any]] {
                    out += array
                } else if let inner = value as? [String: Any] {
                    for innerValue in inner.values {
                        if let array = innerValue as? [[String: Any]] {
                            out += array
                        }
                    }
                }
            }
        }
        for (key, value) in data where key != "mixed_collections" {
            if let array = value as? [[String: Any]] {
                out += array
            }
        }
        return out
    }

    /// v40（ITEM Q1）：收藏条目数组的多层取数，返回 (命中路径, 条目)。
    /// ① data 层四键直取数组（安卓 collectedTracks 同顺序）；
    /// ② mixed_collections 为对象时下钻：内层候选键直取 → 内层
    /// 值扫兜底 → 再下钻一层（内层对象值里的数组键）；
    /// ③ data 值扫兜底（v39 原路，条目藏在第五种键名下时）。
    private func collectionEntries(
        from data: [String: Any]
    ) -> (hitKey: String, entries: [[String: Any]]) {
        for key in ["mixed_collections", "items", "media", "media_list"] {
            let candidate = QishuiJSON.arr(data, key)
            if !candidate.isEmpty { return (key, candidate) }
        }
        let mixed = QishuiJSON.obj(data, "mixed_collections")
        if !mixed.isEmpty {
            for key in ["items", "media", "media_list", "list",
                        "collections", "tracks", "songs",
                        "mixed_collections"] {
                let candidate = QishuiJSON.arr(mixed, key)
                if !candidate.isEmpty {
                    return ("mixed_collections." + key, candidate)
                }
            }
            for (key, value) in mixed {
                if let array = value as? [[String: Any]], !array.isEmpty {
                    return ("mixed_collections.兜底:" + key, array)
                }
            }
            for (outerKey, value) in mixed {
                guard let inner = value as? [String: Any] else { continue }
                for (key, innerValue) in inner {
                    if let array = innerValue as? [[String: Any]],
                       !array.isEmpty {
                        return ("mixed_collections.\(outerKey).\(key)", array)
                    }
                }
            }
        }
        for (key, value) in data {
            if let array = value as? [[String: Any]], !array.isEmpty {
                return ("兜底:" + key, array)
            }
        }
        return ("", [])
    }

    /// appendTracks 的三态结果（v39 探针计数用，v48 随收藏集读法恢复）。
    private enum AppendOutcome {
        case added, typeFiltered, unpackFailed
    }

    private func appendTracks(
        fromCollectionEntry entry: [String: Any], into songs: inout [Song]
    ) -> AppendOutcome {
        // 条目级类型过滤（安卓 collectedTracks 同款）：type /
        // item_type 非空且不在 {track, song, 1} 时整条跳过。
        var type = QishuiJSON.str(entry, "type")
        if type.isEmpty { type = QishuiJSON.str(entry, "item_type") }
        if !type.isEmpty,
           !["track", "song", "1"].contains(type.lowercased()) {
            return .typeFiltered
        }
        if let song = Self.songFromCollectionEntry(entry) {
            songs.append(song)
            return .added
        }
        return .unpackFailed
    }

    /// 喜欢歌单曲目（安卓 playlistSongs 的 onlyTracks=true 分支）：
    /// /playlist/detail/，body{playlist_id, owner_id, count 100,
    /// cursor, type 整数 1}，首游标 ""，条目 media_entities ??
    /// media_list，逐条 songFromEntry 同构解析
    /// （songFromCollectionEntry），末尾按歌曲 id 去重保序
    /// （安卓 distinctBy qishuiId）。
    private func likedPlaylistSongs(
        playlistID: String, ownerID: String,
        record: QishuiRecord, signed: Bool, requireComplete: Bool = false
    ) async throws -> [Song] {
        var songs: [Song] = []
        var cursor = ""
        var seenCursors: Set<String> = []
        var rawTotal = 0
        var unpackFailed = 0
        var unparsedTrackIDs: [String] = []
        playlistSelfCount = nil
        playlistSelfUpdated = nil
        playlistSelfCountDump = ""
        playlistPagesDetail = ""
        playlistTrackIDs = []
        playlistTrackIDSource = ""
        playlistIDCompleted = 0
        playlistDetailKeys = ""
        playlistPageProbe = ""
        playlistDuplicateTitle = ""
        playlistEntryDump = ""
        firstEntryIDSpace = ""
        // v54：页级探针素材——每页原始条数、停因、末页
        // has_more。v53 设备实证详情顶层确有 has_more /
        // next_cursor、曲目在 media_entities（键名清单在
        // 案），现行读法层级无误；旧循环的真风险是「条目
        // 空即 break」排在翻页判定之前：中间页空条目（服务
        // 端明示还有）会被误停。本版翻页判定前置，空页按
        // 游标续翻（连续空页 ≥3 才停），停因细分入探针。
        var pageCounts: [Int] = []
        // v60（任务二）：create_time 主路径命中统计（全部页
        // 累计）——主路径 = 首条条目里第一个条目侧路径（按
        // 浅 → 深；全为实体层时退第一个命中路径），首条定
        // 标后逐条计数。
        var ctPrimaryPath: String?
        var ctPrimaryIsEntity = false
        var ctPathHits = 0
        var ctEntriesSeen = 0
        // v62（任务三）：任意条目侧路径 create_time 逐条计
        // 数（不依赖首条定标的主路径——首条无 ct 时主路径
        // 为空、旧计数整轮缺席，设备实证「ct径:无」下别的
        // 条目有没有 ct 无从知道）。
        var ctAnyHits = 0
        var ctAnyTotal = 0
        // v61（任务三）：逐条转储素材（全页累计）——已接受
        // 条目的 media/type 类字段值（与条目同序）、未接受
        // 条目的键名 + 疑似 id/标题（只留前 3 条）。
        var entryDumpAccepted: [String] = []
        var entryDumpRejected: [String] = []
        var pageStop = "上限"
        var lastHasMore = false
        // v63（任务一）：逐页转储素材 + has_more 说谎标记——
        // has 假但响应给了非空游标、实际续翻到后页时置位，
        // 逐页段尾注「has假但有页2」。旧「连续空页 ≥3 停」
        // 随本版 5 页硬上限退役（游标驱动后空页也计页数、
        // 烧不到 5 页之外）。
        var pageSegments: [String] = []
        var hasFalseButMore = false
        for _ in 0..<500 {
            guard seenCursors.insert(cursor).inserted else {
                pageStop = "游标环"
                break
            }
            let data = try await platform(path: "/playlist/detail/", body: [
                "playlist_id": playlistID, "owner_id": ownerID,
                "count": 100, "cursor": cursor, "type": 1,
            ], signed: signed, record: record)
            if cursor.isEmpty {
                capturePlaylistSelfReport(data)
                capturePlaylistCountDump(data)
                capturePlaylistTrackIDs(data)
                // v53：详情顶层键名清单（只键名）入探针素材。
                // v57：不再截断（v56 设备实证 "play…" 即死于
                // 40 字截断、真键名永远看不全）——顶层键全名
                // + data.playlist 子对象键名（pl: 前缀），存储
                // 上限 220 字防异常响应灌爆探针。
                var keysText = data.keys.sorted()
                    .joined(separator: ",")
                let playlistObject = QishuiJSON.obj(data, "playlist")
                if !playlistObject.isEmpty {
                    keysText += "|pl:" + playlistObject.keys
                        .sorted().joined(separator: ",")
                }
                playlistDetailKeys = String(keysText.prefix(220))
            }
            var entries = QishuiJSON.arr(data, "media_entities")
            let fallbackEntries = QishuiJSON.arr(data, "media_list")
            if entries.isEmpty {
                entries = fallbackEntries
            } else {
                let currentIDs = Set(entries.compactMap {
                    Self.entryTrackEntityID($0) ?? Self.entryMediaID($0)
                })
                entries += fallbackEntries.filter {
                    guard let id = Self.entryTrackEntityID($0) ?? Self.entryMediaID($0)
                    else { return false }
                    return !currentIDs.contains(id)
                }
            }
            if requireComplete, data.isEmpty {
                throw QishuiError.server("汽水音乐喜欢歌单返回不完整")
            }
            rawTotal += entries.count
            pageCounts.append(entries.count)
            // v66（任务二）：第一页第一条的 id 空间转储（键名
            // + 含 id 字段值摘要，定版取消该用哪个 id）。
            if cursor.isEmpty, firstEntryIDSpace.isEmpty,
               let firstEntry = entries.first {
                firstEntryIDSpace = Self.entryIDSpaceDump(firstEntry)
            }
            // v59（任务五）：第一页第一条的 create_time 原始
            // 形态留存（只记一次/轮，likedSongs 拼进探针）。
            if cursor.isEmpty, firstEntryCreateTimeForm.isEmpty,
               let firstEntry = entries.first {
                firstEntryCreateTimeForm = Self.rawValueForm(
                    firstEntry["create_time"]
                )
                // v60（任务二）：首条递归路径清单 + 主路径定
                // 标（条目侧优先、按浅 → 深；全为实体层时主
                // 路径退第一个命中，探针据分层如实报）。
                let paths = Self.createTimePaths(in: firstEntry)
                firstEntryCreateTimePaths = paths
                    .joined(separator: ",")
                let entityPath = Self.trackEntityPath(in: firstEntry)
                let entrySide = paths
                    .filter {
                        !Self.isEntityLayerPath(
                            $0, entityPath: entityPath)
                    }
                    .sorted { a, b in
                        a.split(separator: ".").count
                            < b.split(separator: ".").count
                    }
                ctPrimaryPath = entrySide.first ?? paths.first
                ctPrimaryIsEntity = entrySide.isEmpty
                    && !paths.isEmpty
            }
            // v60（任务二）：主路径命中逐条计数（定标当页起计，
            // 首条自身计入）。
            if let primary = ctPrimaryPath {
                let parts = primary.split(separator: ".")
                    .map(String.init)
                for entry in entries {
                    ctEntriesSeen += 1
                    if Self.valueAtPath(parts, in: entry) != nil {
                        ctPathHits += 1
                    }
                }
            }
            // v62（任务三）：任意条目侧路径命中逐条计数——
            // 每条递归扫自己的 create_time 路径集（深度
            // ≤3），有一条落在条目侧（非实体层）即命中。
            for entry in entries {
                ctAnyTotal += 1
                let entityPath = Self.trackEntityPath(in: entry)
                if Self.createTimePaths(in: entry).contains(
                    where: {
                        !Self.isEntityLayerPath(
                            $0, entityPath: entityPath)
                    }
                ) {
                    ctAnyHits += 1
                }
            }
            // v63（任务一）：本页解析出的曲目切片（逐页段
            // 标题用，进解析循环前记基线）。
            let songsBeforePage = songs.count
            for entry in entries {
                if let song = Self.songFromCollectionEntry(entry) {
                    songs.append(song)
                    // v61（任务三）：已接受条目记其 media/
                    // type 类字段值（《遇见》若是某种特殊类
                    // 型被另一路拒收，接受侧的类型序列也能
                    // 对照出异常值）。
                    entryDumpAccepted.append(
                        Self.entryTypeTag(entry))
                } else {
                    unpackFailed += 1
                    if let id = [Self.entryTrackEntityID(entry), Self.entryMediaID(entry)]
                        .compactMap({ $0 }).first(where: Self.isValidQishuiTrackID) {
                        unparsedTrackIDs.append(id)
                    }
                    // v61（任务三）：未接受条目留键名与疑似
                    // id/标题——被拒原因（嵌套层级/类型不同
                    // /字段缺失）从形状直接判读。
                    if entryDumpRejected.count < 3 {
                        entryDumpRejected.append(
                            Self.rejectedEntryDump(entry))
                    }
                }
            }
            // v63（任务一）：逐页段收尾——实体数用本页原始
            // 条数、标题用本页解析出曲目的前 5（各截 6 字）。
            let pageTitles = songs[songsBeforePage...]
                .prefix(5)
                .map { String($0.title.prefix(6)) }
                .joined(separator: ",")
            pageSegments.append(
                "页\(pageCounts.count)[数\(entries.count)"
                + (pageTitles.isEmpty ? "" : " \(pageTitles)")
                + "]")
            lastCollectionProbe = "探针：\(collectionProbePrefix)"
                + " 喜欢歌单命中 原始\(rawTotal) 解析\(songs.count)"
                + (unpackFailed > 0 ? " 解包失败\(unpackFailed)" : "")
            // v53：翻页字段多候选（v52 只认 has_more /
            // next_cursor 一对，键名对不上就恒只拉首页）：
            // has 类与 next 类任一组合认出即按游标续拉；
            // seenCursors 与 next != cursor 双保险防打转。
            let next = ["next_cursor", "nextCursor", "cursor",
                        "next"]
                .map { QishuiJSON.str(data, $0) }
                .first { !$0.isEmpty } ?? ""
            let hasMore = ["has_more", "hasMore", "has_next",
                           "more"]
                .contains { QishuiJSON.bool(data, $0) }
            lastHasMore = hasMore
            // v63（任务一）：翻页改口径——不再只信 has_more：
            // 响应给了非空新游标就续翻，直到终止页或安全上限。
            // has 假且无游标仍是正常收尾（停因记 has假、页探
            // 针不加注）；has 假却有游标 = 服务端自相矛盾，
            // 照翻并在逐页段尾留「has假但有页2」的注。
            if next.isEmpty {
                pageStop = hasMore ? "next空" : "has假"
                break
            }
            if next == cursor { pageStop = "next同"; break }
            if !hasMore { hasFalseButMore = true }
            if pageCounts.count >= 500 {
                pageStop = "页上限"
                break
            }
            cursor = next
        }
        if requireComplete, pageStop != "has假" {
            throw QishuiError.server("汽水音乐喜欢歌单返回不完整")
        }
        // v54：页级探针收尾（整段 ≤40 字）：页数、每页原始
        // 条数（串过长截断）、has_more 末值、非常规停因。
        var countsText = pageCounts.map(String.init)
            .joined(separator: "/")
        if countsText.count > 18 {
            countsText = String(countsText.prefix(18)) + "…"
        }
        playlistPageProbe = "页\(pageCounts.count) \(countsText)"
            + " has末\(lastHasMore ? "真" : "假")"
            + (pageStop == "has假" ? "" : " \(pageStop)")
        // v63（任务一）：逐页转储收尾——has_more 说了谎（假
        // 却续翻到后页）时段尾留注，与页探针的 has末 并读：
        // has末 看最后一页的自报、本注看途中有没有被骗停。
        playlistPagesDetail = pageSegments.joined(separator: " ")
            + (hasFalseButMore && pageCounts.count >= 2
                ? " has假但有页2" : "")
        // v60（任务二）：create_time 路径命中收尾——主路径在
        // 实体层时如实报「ct仅实体层·不用」（那是歌曲创建
        // 时间、非收藏时间）；条目侧报路径与命中数，提取覆
        // 盖看组装层时戳段；首条三层内根本没有时报「ct径:无」。
        if let primary = ctPrimaryPath {
            if ctPrimaryIsEntity {
                createTimePathHitNote = "ct仅实体层·不用"
                    + " 径:\(primary)"
                    + " 命中\(ctPathHits)/\(ctEntriesSeen)"
            } else {
                createTimePathHitNote = "径:\(primary)"
                    + " 命中\(ctPathHits)/\(ctEntriesSeen)"
            }
        } else {
            createTimePathHitNote = "ct径:无"
        }
        // v62（任务三）：任意路径 ct 计数交 likedSongs 累加
        // （本函数一次调用 = 一张歌单的一轮详情）。
        lastDetailCtAnyHits = ctAnyHits
        lastDetailCtAnyTotal = ctAnyTotal
        // v60（任务三）：去重前记重复——同 track id 解析出
        // ≥2 条时，首个重复者的标题留给名单探针（判「少一
        // 首」是否被重复条目顶替）。
        var idCounts: [String: Int] = [:]
        for song in songs { idCounts[song.id, default: 0] += 1 }
        if let dup = songs.first(where: {
            (idCounts[$0.id] ?? 0) > 1
        }) {
            playlistDuplicateTitle = String(dup.title.prefix(8))
        }
        // v61（任务三）：逐条转储收尾——原始条数（rawTotal，
        // 全页累计）vs 解析成功数（songs，去重前）同行亮出：
        // 原始 == 解析 = 缺的歌根本没在详情响应里（服务端未
        // 下发）；原始 > 解析 = 有条目被解析拒收，拒因看
        // 「拒」段的键名与字段形状。整段截断 300 字。
        var entryDump = "原始\(rawTotal) 解析\(songs.count)"
            + " 收型["
            + entryDumpAccepted.joined(separator: ",") + "]"
        if !entryDumpRejected.isEmpty {
            entryDump += " 拒["
                + entryDumpRejected.joined(separator: "¦") + "]"
        }
        playlistEntryDump = String(entryDump.prefix(300))
        var seen: Set<String> = []
        var result = songs.filter { seen.insert($0.id).inserted }
        // 比较 ID 本身。条目数相等时，仍可能有另一个 ID 缺失。
        var have = Set(result.flatMap(Self.collectionTrackIDs))
        var lookedUp = Set<String>()
        for id in playlistTrackIDs + unparsedTrackIDs {
            guard !have.contains(id), lookedUp.insert(id).inserted else { continue }
            if lookedUp.count > 100 { break }
            for useSignature in [signed, !signed] {
                guard let entity = try? await trackEntity(
                    id: id, record: record, signed: useSignature),
                    var song = Self.songFromCollectionEntry(entity) else { continue }
                if song.id != id, song.qishuiMediaID == nil {
                    song.qishuiMediaID = id
                }
                let ids = Self.collectionTrackIDs(song)
                if have.isDisjoint(with: ids) {
                    result.append(song)
                    playlistIDCompleted += 1
                }
                have.formUnion(ids)
                break
            }
        }
        if requireComplete,
           (unpackFailed > unparsedTrackIDs.count
            || !(playlistTrackIDs + unparsedTrackIDs).allSatisfy(have.contains)) {
            throw QishuiError.server("汽水音乐喜欢歌单返回不完整")
        }
        let unresolved = Set(playlistTrackIDs + unparsedTrackIDs).subtracting(have)
        let hashes = unresolved.sorted().prefix(15).map(Self.shortHash)
        favoriteDetailReport = "最近歌单详情：原始 \(rawTotal)，解析 \(songs.count)"
            + "，补回 \(playlistIDCompleted)，未解析 \(unpackFailed)，"
            + "缺失 ID 摘要 \(hashes.isEmpty ? "无" : hashes.joined(separator: ","))"
        return result
    }

    /// v63（任务一）：服务端自报计数全量转储——不认候选键
    /// 表（v51 的自报只认 track_count 类键名、首中即停，真
    /// 字段名不在表里就整段缺席）：遍历详情顶层 / playlist
    /// 顶层 / 其 base_info / 其 stats / 其 resource_cnt 五
    /// 处，标量数值（NSNumber 非 Bool，或可解析为整数的串）
    /// 逐个记「<容器>:<键>=<值>」；resource_cnt 是字典则展
    /// 开其数值条目、是标量则记 rc=<值>。最多 14 对、整段
    /// 截 120 字，防异常响应灌爆探针。
    private func capturePlaylistCountDump(_ data: [String: Any]) {
        var pairs: [String] = []
        func numericText(_ value: Any) -> String? {
            if value is Bool { return nil }
            if let number = value as? NSNumber {
                return number.stringValue
            }
            if let string = value as? String,
               Int64(string) != nil {
                return string
            }
            return nil
        }
        func collect(_ dict: [String: Any], tag: String) {
            for key in dict.keys.sorted() {
                guard pairs.count < 14,
                      let value = dict[key] else { continue }
                if let text = numericText(value) {
                    pairs.append("\(tag):\(key)=\(text)")
                }
            }
        }
        collect(data, tag: "顶")
        let playlist = QishuiJSON.obj(data, "playlist")
        if !playlist.isEmpty {
            collect(playlist, tag: "pl")
            let base = QishuiJSON.obj(playlist, "base_info")
            if !base.isEmpty { collect(base, tag: "bi") }
            let stats = QishuiJSON.obj(playlist, "stats")
            if !stats.isEmpty { collect(stats, tag: "st") }
            if let rc = playlist["resource_cnt"] {
                if let rcDict = rc as? [String: Any] {
                    collect(rcDict, tag: "rc")
                } else if let text = numericText(rc),
                          pairs.count < 14 {
                    pairs.append("rc=\(text)")
                }
            }
        }
        playlistSelfCountDump = String(
            pairs.joined(separator: ",").prefix(120))
    }

    /// v51：从歌单详情首页响应里抓服务端自报——容器按
    /// [data / data.playlist / 其 base_info / data.base_info]
    /// 找：计数键 [track_count/trackCount/total_num/
    /// song_count/media_count/total] 首中即记（>0 才算）；
    /// 更新时间键 [update_time/updated_at/modify_time/
    /// last_update_time]，字符串直记、数字按 epoch（秒/毫秒
    /// 自适应）格式化为「MM-dd HH:mm」。都没有就留空，探针
    /// 不拼自报段。
    private func capturePlaylistSelfReport(_ data: [String: Any]) {
        var containers: [[String: Any]] = [data]
        let playlist = QishuiJSON.obj(data, "playlist")
        if !playlist.isEmpty {
            containers.append(playlist)
            let base = QishuiJSON.obj(playlist, "base_info")
            if !base.isEmpty { containers.append(base) }
        }
        let base = QishuiJSON.obj(data, "base_info")
        if !base.isEmpty { containers.append(base) }
        countSearch: for container in containers {
            for key in ["track_count", "trackCount", "total_num",
                        "song_count", "media_count", "total"] {
                let value = QishuiJSON.num(container, key)
                if value > 0 {
                    playlistSelfCount = Int(value)
                    break countSearch
                }
            }
        }
        updateSearch: for container in containers {
            for key in ["update_time", "updated_at", "modify_time",
                        "last_update_time"] {
                var text = QishuiJSON.str(container, key)
                if text.isEmpty {
                    let value = QishuiJSON.num(container, key)
                    if value > 0 {
                        let seconds = value > 10_000_000_000
                            ? Double(value) / 1000 : Double(value)
                        let formatter = DateFormatter()
                        formatter.dateFormat = "MM-dd HH:mm"
                        text = formatter.string(
                            from: Date(timeIntervalSince1970: seconds)
                        )
                    }
                }
                if !text.isEmpty {
                    playlistSelfUpdated = text
                    break updateSearch
                }
            }
        }
    }

    /// v52：从歌单详情首页响应里抓 ID 全集数组——容器同
    /// capturePlaylistSelfReport 的四处（data / data.playlist
    /// / 其 base_info / data.base_info），按键 [track_ids/
    /// trackIds/track_id_list/media_ids/mediaIds/song_ids/
    /// ids] 找数组：元素认 NSNumber / 数字串 / 对象取 id，
    /// 过 isValidQishuiTrackID（1–30 位纯数字）校验、保序
    /// 去重；第一个能提出非空集的（容器×键）组合胜出。
    /// 抓不到留空——v53 起探针恒拼 ID 集段（未见也明写）。
    /// v57：命中记来源（容器.键）入 playlistTrackIDSource；
    /// 命名键全灭时加泛扫兜底——扫各容器除条目数组外任意
    /// 键的数组值，能提出 ≥2 个合法 ID 的取最大集（来源带
    /// 「(泛扫)」）：ID 全集若藏在没预料到的键名下靠这层
    /// 捞出，来源入探针供下版按名对症。
    private func capturePlaylistTrackIDs(_ data: [String: Any]) {
        let playlist = QishuiJSON.obj(data, "playlist")
        let playlistBase = QishuiJSON.obj(playlist, "base_info")
        let dataBase = QishuiJSON.obj(data, "base_info")
        var containers: [(name: String, dict: [String: Any])] = [
            ("顶层", data)
        ]
        if !playlist.isEmpty {
            containers.append(("pl", playlist))
            if !playlistBase.isEmpty {
                containers.append(("pl.base", playlistBase))
            }
        }
        if !dataBase.isEmpty {
            containers.append(("base", dataBase))
        }
        func extractIDs(_ raw: [Any]) -> [String] {
            var out: [String] = []
            var seen: Set<String> = []
            for element in raw {
                let value: String?
                if let number = element as? NSNumber {
                    value = number.stringValue
                } else if let text = element as? String {
                    value = text
                } else if let object = element as? [String: Any] {
                    let idText = QishuiJSON.str(object, "id")
                    value = idText.isEmpty ? nil : idText
                } else { value = nil }
                if let value,
                   Self.isValidQishuiTrackID(value),
                   seen.insert(value).inserted {
                    out.append(value)
                }
            }
            return out
        }
        let keys = ["track_ids", "trackIds", "track_id_list",
                    "media_ids", "mediaIds", "song_ids", "ids"]
        for container in containers {
            for key in keys {
                guard let raw = container.dict[key] as? [Any]
                else { continue }
                let out = extractIDs(raw)
                if !out.isEmpty {
                    playlistTrackIDs = out
                    playlistTrackIDSource = "\(container.name).\(key)"
                    return
                }
            }
        }
        var best: (ids: [String], source: String) = ([], "")
        for container in containers {
            for key in container.dict.keys.sorted()
            where key != "media_entities" && key != "media_list" {
                guard let raw = container.dict[key] as? [Any],
                      raw.count >= 2 else { continue }
                let out = extractIDs(raw)
                if out.count >= 2, out.count > best.ids.count {
                    best = (out, "\(container.name).\(key)(泛扫)")
                }
            }
        }
        if !best.ids.isEmpty {
            playlistTrackIDs = best.ids
            playlistTrackIDSource = best.source
        }
    }

    /// Maintain the first occurrence's position while keeping the newest reported collection time.
    private static func mergeCollectionTracks(_ songs: [Song]) -> [Song] {
        var merged: [Song] = []
        var indexByID: [String: Int] = [:]
        for song in songs {
            let ids = collectionTrackIDs(song)
            let index: Int
            if let existingIndex = ids.compactMap({ indexByID[$0] }).first {
                index = existingIndex
                if let time = song.favoriteTime, time > (merged[index].favoriteTime ?? 0) {
                    merged[index].favoriteTime = time
                }
            } else {
                index = merged.count
                merged.append(song)
            }
            for id in ids { indexByID[id] = index }
        }
        return merged
    }

    private static func collectionTrackIDs(_ song: Song) -> [String] {
        [song.id, song.qishuiMediaID, song.qishuiTrackID]
            .compactMap { $0 }.filter(isValidQishuiTrackID)
    }

    /// v43（ITEM W1）：条目级 media_id（安卓 songFromEntry 兜底序：
    /// media.media_id → entry.media_id）；空返回 nil。
    private static func entryMediaID(_ entry: [String: Any]) -> String? {
        var mediaID = QishuiJSON.str(QishuiJSON.obj(entry, "media"), "media_id")
        if mediaID.isEmpty { mediaID = QishuiJSON.str(entry, "media_id") }
        return mediaID.isEmpty ? nil : mediaID
    }

    /// v67（任务一）：条目 track_entity 嵌套对象自身的 id——
    /// trackEntity(from:) 解包后先 base_info.id、再实体顶层
    /// id，与 song(from:) 的取 id 序逐字一致（实物字段名即
    /// 这两处，解析处现读的也只有这两处）。条目解析此前只
    /// 取 media_id，这个实体 id 从没被捕获过；空返回 nil。
    private static func entryTrackEntityID(
        _ entry: [String: Any]
    ) -> String? {
        let entity = trackEntity(from: entry)
        var id = QishuiJSON.str(QishuiJSON.obj(entity, "base_info"), "id")
        if id.isEmpty { id = QishuiJSON.str(entity, "id") }
        return id.isEmpty ? nil : id
    }

    /// v43（ITEM W1）：把条目 media_id 挂到解析出的歌上（与 track
    /// id 相同则不挂——qishuiMediaID 非空即代表存在第二个、不同
    /// 命名空间的条目身份，取消收藏时据此补发，见 setCollected）。
    private static func attachMediaID(
        _ song: Song?, entry: [String: Any]
    ) -> Song? {
        guard var song else { return nil }
        if song.qishuiMediaID == nil,
           let mediaID = entryMediaID(entry), mediaID != song.id {
            song.qishuiMediaID = mediaID
        }
        // v66：条目原样收录 type 一并挂上（取消接力第 4 发用）。
        if song.qishuiEntryType == nil {
            song.qishuiEntryType = entryRawTypeString(entry)
        }
        // v67（任务一）：track_entity 自身 id 一并挂上（取消
        // 接力 v2 第 1 发先试它）；与 media_id 同值也照挂——
        // 同值与否由探针与接力的跳过判定如实报，不在解析
        // 侧吞掉事实。
        if song.qishuiTrackID == nil {
            song.qishuiTrackID = entryTrackEntityID(entry)
        }
        return song
    }

    /// v66：条目原样 type 字面（只认字符串原值）——条目本体、
    /// media、track_entity 依次找 media_type / mediaType /
    /// type（与 entryTypeTag 同序），首个非空字符串即是；全
    /// 无或只有数字形返回 nil（数字形不冒充字面重发）。
    private static func entryRawTypeString(
        _ entry: [String: Any]
    ) -> String? {
        let media = QishuiJSON.obj(entry, "media")
        let entity = trackEntity(from: entry)
        for dict in [entry, media, entity] {
            for key in ["media_type", "mediaType", "type"] {
                if let value = dict[key] as? String,
                   !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    /// v66（任务二）：条目 id 空间转储——顶层全部键名（排序）
    /// + 一切名字含「id」（不分大小写）的字段值摘要：顶层与
    /// 嵌套一层子字典都扫；字符串/数字只记尾 4 位（与取消探
    /// 针的 id 尾口径一致，不记全值）、布尔记「布」、容器记
    /// 「容器」、空记「空」。整段 ≤300 字。
    /// v67（任务一）：键名段后加双 id 对照——media_id 尾与
    /// track_entity 自身 id 尾并排（entryTrackEntityID，与解
    /// 析同源），同值写明「同值」：取消接力的弹药来源一屏
    /// 可读，也防对照段被尾部 id 清单挤出 300 字截断。
    private static func entryIDSpaceDump(
        _ entry: [String: Any]
    ) -> String {
        func valueForm(_ value: Any) -> String {
            if let text = value as? String {
                return text.isEmpty ? "空" : "尾\(text.suffix(4))"
            }
            if let number = value as? NSNumber {
                return "数尾\(number.stringValue.suffix(4))"
            }
            if value is Bool { return "布" }
            if value is [String: Any] || value is [Any] {
                return "容器"
            }
            return "其他"
        }
        var idParts: [String] = []
        func scan(_ dict: [String: Any], prefix: String) {
            for key in dict.keys.sorted()
            where key.lowercased().contains("id") {
                guard let value = dict[key] else { continue }
                if value is [String: Any] || value is [Any] {
                    idParts.append("\(prefix)\(key)=容器")
                } else {
                    idParts.append(
                        "\(prefix)\(key)=\(valueForm(value))")
                }
            }
        }
        scan(entry, prefix: "")
        for key in entry.keys.sorted() {
            if let sub = entry[key] as? [String: Any] {
                scan(sub, prefix: "\(key).")
            }
        }
        let keys = entry.keys.sorted().joined(separator: ",")
        // v67（任务一）：双 id 对照段（media 尾 / track 尾）。
        let mediaTail = entryMediaID(entry).map {
            String($0.suffix(4))
        } ?? "无"
        let trackTail = entryTrackEntityID(entry).map {
            String($0.suffix(4))
        } ?? "无"
        var compare = " media尾\(mediaTail)/track尾\(trackTail)"
        if let mediaID = entryMediaID(entry),
           let trackID = entryTrackEntityID(entry),
           mediaID == trackID {
            compare += "(同值)"
        }
        let text = "键[\(keys)]\(compare) id["
            + idParts.joined(separator: " ") + "]"
        return String(text.prefix(300))
    }

    /// v61（任务三）：已接受条目的 media/type 类字段值——
    /// 条目顶层、media 子对象、track_entity 子对象依次找
    /// media_type / mediaType / type（标量才记，字符串截
    /// 10 字），全无记「-」。与条目同序成序列拼进逐条转
    /// 储，判某首是不是异类类型。
    private static func entryTypeTag(_ entry: [String: Any]) -> String {
        let media = QishuiJSON.obj(entry, "media")
        let entity = trackEntity(from: entry)
        for dict in [entry, media, entity] {
            for key in ["media_type", "mediaType", "type"] {
                if let value = dict[key] as? Int {
                    return String(value)
                }
                if let value = dict[key] as? String,
                   !value.isEmpty {
                    return String(value.prefix(10))
                }
            }
        }
        return "-"
    }

    /// v61（任务三）：未接受条目的转储——顶层键名（排序、
    /// 逗号连接）+ 疑似 id / 标题字段值：依次在条目本体、
    /// track_entity、media 与两处 base_info 里找 id /
    /// media_id / track_id 与 name / title（QishuiJSON.str
    /// 兼收数字形），值各截断 40 字；整条截断 90 字防探
    /// 针灌爆。
    private static func rejectedEntryDump(
        _ entry: [String: Any]
    ) -> String {
        let keys = entry.keys.sorted().joined(separator: ",")
        let entity = trackEntity(from: entry)
        let media = QishuiJSON.obj(entry, "media")
        let dicts = [entry, entity, media,
                     QishuiJSON.obj(entry, "base_info"),
                     QishuiJSON.obj(entity, "base_info")]
        var idText = ""
        for dict in dicts {
            for key in ["id", "media_id", "track_id"] {
                let value = QishuiJSON.str(dict, key)
                if !value.isEmpty { idText = value; break }
            }
            if !idText.isEmpty { break }
        }
        var nameText = ""
        for dict in dicts {
            for key in ["name", "title"] {
                let value = QishuiJSON.str(dict, key)
                if !value.isEmpty { nameText = value; break }
            }
            if !nameText.isEmpty { break }
        }
        let text = "键:\(keys)"
            + " id=\(String(idText.prefix(40)))"
            + " 名=\(String(nameText.prefix(40)))"
        return String(text.prefix(90))
    }

    /// 安卓 songFromEntry 的同构：先拿条目本体当 track 试解析；
    /// 不成再走 track_entity 链——entry.track_entity →
    /// entry.entity.media.track_entity → entry.media.track_entity；
    /// track_entity 的 base_info.id 为空时，把 media.media_id
    /// 注入副本作 id 兜底（安卓原样）。收藏时间包裹链 [entry, media]。
    /// v43：每个成功出口都经 attachMediaID 挂条目 media_id。
    private static func songFromCollectionEntry(
        _ entry: [String: Any]
    ) -> Song? {
        if let song = song(from: entry) {
            return attachMediaID(song, entry: entry)
        }
        let media = QishuiJSON.obj(entry, "media")
        // v39（ITEM S1）：media 本体直挂 base_info 的形状也试一遍
        //（song(from:) 有 id 数字 + 标题非空硬校验，不会造假歌）。
        if !media.isEmpty, let song = song(from: media, wrappers: [entry]) {
            return attachMediaID(song, entry: entry)
        }
        var entity = trackEntity(from: entry)
        var base = QishuiJSON.obj(entity, "base_info")
        if !isValidQishuiTrackID(QishuiJSON.str(base, "id")),
           let id = [QishuiJSON.str(entity, "id"), entryMediaID(entry),
                     QishuiJSON.str(entry, "id")].compactMap({ $0 })
                .first(where: isValidQishuiTrackID) {
            base["id"] = id
            entity["base_info"] = base
            if let song = song(from: entity, wrappers: [entry, media]) {
                return attachMediaID(song, entry: entry)
            }
        }
        // v81 最后一试：裸 entity 本身带 base_info 的形状
        //（Mineradio mapQishuiMedia 的 base 链含 entity
        // 本身兜底）——现有全部尝试失败后才走到这里。
        let bareEntity = QishuiJSON.obj(entry, "entity")
        if !bareEntity.isEmpty,
           let song = song(from: bareEntity, wrappers: [entry]) {
            return attachMediaID(song, entry: entry)
        }
        return nil
    }

    struct QishuiPlaylist {
        var id: String
        var name: String
        var ownerID: String
        /// v42：base_info.type（安卓 likedSongs 据此找喜欢歌单：
        /// type == 1）。
        var type: Int64 = 0
        /// v52：base_info 自带的计数字段（列表级自报，进探针
        /// 与详情自报互证；0 = 响应没给）。
        var trackCount: Int64 = 0
        /// v53：条目键名清单（base_info ∪ holder，只键名）：
        /// 计数键没认出时靠它按真实字段名对症（进探针）。
        var keyNames: String = ""
    }

    /// v87：账号歌单改原生（Mineradio fetchQishuiWebLibrary
    /// 同路）：/luna/pc/me 取 uid → /luna/pc/user/playlist
    /// 分页（cursor / count=50）拿自建单，再并 /luna/pc/
    /// me/collection/mixed 首页的歌单卡（收藏单），按 id
    /// 去重保序。开放面 /me/playlist/ 旧路（下方
    /// accountPlaylists(record:)）留树休眠。
    func accountPlaylists() async throws -> [QishuiPlaylist] {
        do {
            return try await accountPlaylistsNative()
        } catch {
            lastPlaylistError = error.localizedDescription
            throw error
        }
    }

    private func accountPlaylistsNative()
        async throws -> [QishuiPlaylist] {
        guard let uid = await nativeUserID() else {
            throw QishuiError.server("汽水音乐没有返回账号信息")
        }
        var playlists: [QishuiPlaylist] = []
        var seen = Set<String>()
        func absorb(_ card: QishuiPlaylist?) {
            guard let card, !card.id.isEmpty,
                  seen.insert(card.id).inserted else { return }
            playlists.append(card)
        }
        var cursor = ""
        for _ in 0..<20 {
            let root = try await nativeGET(
                path: "/luna/pc/user/playlist",
                extra: [("user_id", uid), ("cursor", cursor),
                        ("count", "50")])
            let data = QishuiJSON.obj(root, "data")
            let source = data.isEmpty ? root : data
            for entry in collectionEntriesAll(from: source) {
                absorb(Self.nativePlaylistCard(
                    from: entry, ownerFallback: uid,
                    requireEvidence: false))
            }
            let next = QishuiJSON.str(source, "next_cursor")
            guard QishuiJSON.bool(source, "has_more"),
                  !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        // mixed 首页的歌单卡（收藏的歌单）：带证据过滤，
        // 防同响应里的曲目条目被误认成卡。
        if let root = try? await nativeGET(
            path: "/luna/pc/me/collection/mixed",
            extra: [("cursor", ""), ("count", "50")]) {
            let data = QishuiJSON.obj(root, "data")
            let source = data.isEmpty ? root : data
            for entry in collectionEntriesAll(from: source) {
                absorb(Self.nativePlaylistCard(
                    from: entry, ownerFallback: uid,
                    requireEvidence: true))
            }
        }
        return playlists
    }

    /// v87：原生歌单卡解析（Mineradio extractQishui-
    /// PlaylistCards 的条目口径）：条目先解包 playlist /
    /// playlist_info / collection 层，再读 base_info 与
    /// 条目本层字段（id / 名称 / 计数多键兜底）。曲目型
    /// type（track / song / 1）直接拒；requireEvidence
    /// 时再按 Mineradio 证据律把关（计数 >0、名称含
    /// 「喜欢 / 歌单」、或 type/名称带 playlist /
    /// collection / fav / songlist 字样，任一命中才认卡）。
    private static func nativePlaylistCard(
        from entry: [String: Any], ownerFallback: String,
        requireEvidence: Bool
    ) -> QishuiPlaylist? {
        var type = QishuiJSON.str(entry, "type")
        if type.isEmpty { type = QishuiJSON.str(entry, "item_type") }
        let typeLower = type.lowercased()
        if ["track", "song", "1"].contains(typeLower) {
            return nil
        }
        var holder = QishuiJSON.obj(entry, "playlist")
        if holder.isEmpty {
            holder = QishuiJSON.obj(entry, "playlist_info")
        }
        if holder.isEmpty {
            holder = QishuiJSON.obj(entry, "collection")
        }
        if holder.isEmpty { holder = entry }
        let base = QishuiJSON.obj(holder, "base_info")
        var id = QishuiJSON.str(base, "id")
        if id.isEmpty { id = QishuiJSON.str(holder, "playlist_id") }
        if id.isEmpty { id = QishuiJSON.str(holder, "id") }
        if id.isEmpty { id = QishuiJSON.str(holder, "collection_id") }
        guard !id.isEmpty else { return nil }
        var name = QishuiJSON.str(base, "name")
        if name.isEmpty {
            for key in ["title", "public_title", "name",
                        "display_title", "display_name",
                        "playlist_name", "collection_name"] {
                let value = QishuiJSON.str(holder, key)
                if !value.isEmpty { name = value; break }
            }
        }
        guard !name.isEmpty else { return nil }
        var trackCount: Int64 = 0
        for source in [base, holder] {
            for key in ["count_tracks", "track_count",
                        "media_count", "count", "total",
                        "song_count", "total_num"] {
                let value = QishuiJSON.num(source, key)
                if value > 0 { trackCount = value; break }
            }
            if trackCount > 0 { break }
        }
        if requireEvidence {
            let haystack = typeLower + " " + name.lowercased()
            let evidenced = trackCount > 0
                || name.contains("喜欢") || name.contains("歌单")
                || haystack.contains("playlist")
                || haystack.contains("collection")
                || haystack.contains("fav")
                || haystack.contains("songlist")
            guard evidenced else { return nil }
        }
        var owner = QishuiJSON.str(base, "owner_id")
        if owner.isEmpty { owner = QishuiJSON.str(holder, "owner_id") }
        if owner.isEmpty { owner = ownerFallback }
        let keyNames = Set(base.keys).union(holder.keys)
            .sorted().joined(separator: ",")
        return QishuiPlaylist(
            id: id, name: name, ownerID: owner,
            type: QishuiJSON.num(base, "type"),
            trackCount: trackCount, keyNames: keyNames)
    }

    /// 我的歌单（/me/playlist/，签名）：歌单接口保留在客户端
    /// （v28 用户拍板首页不设收藏歌单分区，本方法不往首页接）。
    /// v30（B 审计②）：body 与首游标对齐安卓 accountPlaylists——
    /// {count: 100, cursor}、首游标 ""（此前 count 50 + 首游标 "0"）、
    /// 翻页上限 20（此前 10）。签名与安卓一致（signed=true），不改。
    func accountPlaylists(record: QishuiRecord) async throws -> [QishuiPlaylist] {
        do {
            return try await accountPlaylistsPaged(record: record)
        } catch {
            lastPlaylistError = error.localizedDescription
            throw error
        }
    }

    private func accountPlaylistsPaged(
        record: QishuiRecord
    ) async throws -> [QishuiPlaylist] {
        var playlists: [QishuiPlaylist] = []
        var cursor = ""
        for _ in 0..<20 {
            let data = try await platform(path: "/me/playlist/", body: [
                "cursor": cursor, "count": 100,
            ], signed: true, record: record)
            var items = QishuiJSON.arr(data, "playlists")
            if items.isEmpty { items = QishuiJSON.arr(data, "playlist_list") }
            if items.isEmpty { break }
            for item in items {
                let inner = QishuiJSON.obj(item, "playlist")
                let holder = inner.isEmpty ? item : inner
                let base = QishuiJSON.obj(holder, "base_info")
                var id = QishuiJSON.str(base, "id")
                if id.isEmpty { id = QishuiJSON.str(holder, "id") }
                guard !id.isEmpty else { continue }
                // v52：列表级自报计数（base_info 计数键首中
                // 即记，>0 才算；holder 层兜底再找一遍）。
                var trackCount: Int64 = 0
                for source in [base, holder] {
                    for key in ["track_count", "trackCount",
                                "total_num", "song_count",
                                "media_count"] {
                        let value = QishuiJSON.num(source, key)
                        if value > 0 {
                            trackCount = value
                            break
                        }
                    }
                    if trackCount > 0 { break }
                }
                // v53：条目键名清单（base_info ∪ holder 键名
                // 排序拼接，只键名）——列表报计数键没认出时，
                // 探针靠它露真实字段名。
                let keyNames = Set(base.keys)
                    .union(holder.keys).sorted()
                    .joined(separator: ",")
                playlists.append(QishuiPlaylist(
                    id: id,
                    name: QishuiJSON.str(base, "name"),
                    ownerID: QishuiJSON.str(base, "owner_id"),
                    type: QishuiJSON.num(base, "type"),
                    trackCount: trackCount,
                    keyNames: keyNames
                ))
            }
            let next = QishuiJSON.str(data, "next_cursor")
            guard QishuiJSON.bool(data, "has_more"),
                  !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return playlists
    }

    /// v87：歌单详情改原生（Mineradio fetchQishuiWeb-
    /// PlaylistTracks）：GET /luna/pc/playlist/detail
    ///（playlist_id / cursor / count=100 分页），条目走
    /// appendTracks 通用解析（条目级 id 挂载与喜欢集同
    /// 口径），跨页按 id 去重保序。开放面 /playlist/
    /// detail/ 旧路（下方 playlistSongs(…record:)）留树
    /// 休眠。ownerID 原生端点不用，保留形参对齐调用面。
    func playlistSongs(
        playlistID: String, ownerID: String
    ) async throws -> [Song] {
        do {
            return try await playlistSongsNativePaged(
                playlistID: playlistID)
        } catch {
            lastPlaylistError = error.localizedDescription
            throw error
        }
    }

    private func playlistSongsNativePaged(
        playlistID rawID: String
    ) async throws -> [Song] {
        var id = rawID
        if id.lowercased().hasPrefix("qishui:") {
            id = String(id.dropFirst("qishui:".count))
        }
        var songs: [Song] = []
        var seen = Set<String>()
        var cursor = ""
        for _ in 0..<20 {
            let root = try await nativeGET(
                path: "/luna/pc/playlist/detail",
                extra: [("playlist_id", id),
                        ("cursor", cursor), ("count", "100")])
            let data = QishuiJSON.obj(root, "data")
            let source = data.isEmpty ? root : data
            var page: [Song] = []
            for entry in collectionEntriesAll(from: source) {
                _ = appendTracks(
                    fromCollectionEntry: entry, into: &page)
            }
            if page.isEmpty {
                // 结构化提取 0 条时全树兜底（原生拉同口径）。
                var scanned: [[String: Any]] = []
                Self.allDictArrays(in: root, depth: 0, into: &scanned)
                for entry in scanned {
                    _ = appendTracks(
                        fromCollectionEntry: entry, into: &page)
                }
            }
            for song in page where seen.insert(song.id).inserted {
                songs.append(song)
            }
            let next = QishuiJSON.str(source, "next_cursor")
            guard QishuiJSON.bool(source, "has_more"),
                  !page.isEmpty,
                  !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return songs
    }

    /// 歌单歌曲（/playlist/detail/，签名）。
    /// v30（B 审计②，主嫌修复）：body 对齐安卓 playlistSongs 的账号分支
    /// （p3=true）——type 是**整数 1**，不是字符串。此前误发 "type":
    /// "account"：那是安卓内部选签名策略的路由标签，从不进 body，
    /// 服务端按整数语义解析必然对不上。首游标同步改 ""（此前 "0"），
    /// owner_id 改无条件带（空串也带，此前为空时省略）。签名与安卓
    /// "account" 分支一致（signed=true），不改。
    func playlistSongs(
        playlistID: String, ownerID: String, record: QishuiRecord
    ) async throws -> [Song] {
        do {
            return try await playlistSongsPaged(
                playlistID: playlistID, ownerID: ownerID, record: record
            )
        } catch {
            lastPlaylistError = error.localizedDescription
            throw error
        }
    }

    private func playlistSongsPaged(
        playlistID: String, ownerID: String, record: QishuiRecord
    ) async throws -> [Song] {
        var songs: [Song] = []
        var cursor = ""
        for _ in 0..<20 {
            let body: [String: Any] = [
                "playlist_id": playlistID, "owner_id": ownerID,
                "cursor": cursor, "count": 100, "type": 1,
            ]
            let data = try await platform(
                path: "/playlist/detail/", body: body, signed: true, record: record
            )
            var items = QishuiJSON.arr(data, "media_entities")
            if items.isEmpty { items = QishuiJSON.arr(data, "media_list") }
            if items.isEmpty { break }
            for item in items {
                // v43（ITEM W1）：与喜欢歌单同口径挂条目 media_id，
                // 从歌单页发起取消收藏时同样能补发第二发。
                if let song = Self.attachMediaID(
                    Self.song(from: item), entry: item
                ) { songs.append(song) }
            }
            let next = QishuiJSON.str(data, "next_cursor")
            guard QishuiJSON.bool(data, "has_more"),
                  !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return songs
    }

    /// v87：收藏 / 取消改纯原生（Mineradio handleQishui-
    /// SetTrackLiked）：POST /luna/pc/me/collection/media
    ///（收）或 …/media/delete（取消），body {scene:"",
    /// media:[{type:"track", id}]}（nativeAdd/Delete-
    /// Request 现行形），凭证走胜者候选头。回包 err 记
    /// 粘性探针 lastUncollectProbe；err 非 0 / 抛错如实
    /// 抛给 MusicSourceAPI 走回滚 + 提示，不假成功。
    /// 开放面接力旧路（下方 setCollected(…record:)）留
    /// 树休眠。写 id 用 song.id（解析口径即 track 实体
    /// id，v67 设备定版与条目 media_id 同值）。
    func setCollected(
        song: Song, collected: Bool
    ) async throws {
        let trackID = song.id
        guard Self.isValidQishuiTrackID(trackID) else {
            throw QishuiError.server("汽水音乐歌曲标识无效")
        }
        let head = collected ? "上次收" : "上次取消"
        var probeSet = false
        do {
            let data: [String: Any]
            if collected {
                data = try await nativeAddRequest(
                    id: trackID, cookie: passportCookie ?? "")
            } else {
                data = try await nativeDeleteRequest(
                    id: trackID, cookie: passportCookie ?? "")
            }
            let err = Self.nativeWriteErrText(data)
            lastUncollectProbe = "\(head)：原生发 err=\(err)"
            probeSet = true
            guard err == "无" || err == "0" else {
                throw QishuiError.server(
                    "汽水音乐\(collected ? "收藏" : "取消收藏")失败（err \(err)）")
            }
        } catch {
            if !probeSet {
                lastUncollectProbe = "\(head)：原生发 抛错 "
                    + String(error.localizedDescription.prefix(40))
            }
            throw error
        }
    }

    /// v87：原生写回包 err 文本——顶层与 data 层依次找
    /// err / status_code / code / err_code 首个存在键的
    /// 值，无则「无」（collectErrText 的原生回包版：写路
    /// 回的是整包而非 platform 的 data 层）。
    private static func nativeWriteErrText(
        _ root: [String: Any]
    ) -> String {
        for dict in [root, QishuiJSON.obj(root, "data")] {
            for key in ["err", "status_code", "code",
                        "err_code"] {
                if dict[key] != nil {
                    return QishuiJSON.str(dict, key)
                }
            }
        }
        return "无"
    }

    /// 收藏 / 取消收藏（/media/collect/，签名）。v35 起播放页爱心
    /// 真调本方法（旧注「无收藏切换 UI」已过期）。
    /// v40（ITEM Q4）：与安卓 setSongCollection 逐项对照——端点
    /// /media/collect/、body{media:[{id,type:"track"}],scene:"",
    /// collect_action 1/0}、签名——完全同形，安卓收藏与取消也
    /// 只差 collect_action 一位，无第二条取消通道。故「取消不
    /// 同步」的病根不在本调用：喜欢列表拉不到（Q1）时
    /// FavoritesState 里根本没有汽水歌，播放页 contains() 恒
    /// false、爱心恒空心，用户点「取消」实际发出的永远是
    /// collect_action=1，取消请求无从触发；Q1 修好后 contains
    /// 为真、action=0 才发得出去。id 侧已按安卓链补齐兜底
    /// （见 songFromCollectionEntry）。
    /// v43（ITEM W1）：v42 后列表通了、action=0 也真发了，原平台
    /// 仍不取消——smali 复核（见 V43-NOTES）确认安卓取消就是这一
    /// 发、无歌单删歌通道；但本账号两套集合分开（收藏集 total 0、
    /// 喜欢歌单有歌），按 track id 删收藏集对歌单条目天然无操作。
    /// 故取消时除安卓同形的 track id 一发外，若歌带条目级
    /// media_id（歌单命名空间的身份，解析时已挂 Song.qishuiMediaID）
    /// 且与 track id 不同，再补发一发 action=0、id=media_id——对
    /// 不在该命名空间的 id 是服务端无操作（err 0、无副作用，现行
    /// 行为已证），对歌单条目则命中其真实身份。另按安卓口径补
    /// 硬校验：id 非 [0-9]{1,30} 直接抛「汽水音乐歌曲标识无效」，
    /// 不再静默发坏 id 装成功。发法记进 lastUncollectProbe。
    /// v64（汽水附记）：用户 15:09 在 v62 实测收藏可同步、取消
    /// 仍不同步，而安卓全树写口只有 /media/collect/ 一条、iOS
    /// 又一直把回包 `_ =` 丢弃——服务器对 action=0 到底回了什
    /// 么从没人看过。本版三件：① 每发回包留痕（data 顶层 err/
    /// status_code/code 类键值 + 前 8 键名，抛错记摘要），收与
    /// 取消都记进 lastUncollectProbe；② 取消补第三发——经
    /// trackEntity（签名）拿 track_entity 的 id，与 track id、
    /// 条目 media_id 都不同才补发 action=0（mget 失败静默跳
    /// 过）；③ 取消后写后复查：静置 1.2 秒，绕缓存现拉喜欢歌
    /// 单详情（只读判定，不触发收敛/发布），按 track id 与条
    /// 目 media_id 双键判成员，结论拼探针尾。端点/body 形状、
    /// 收藏（action=1）的发法与抛错语义不变。
    /// v66（任务一/三）：v65 设备实证取消仍不落库，且 v64 留
    /// 痕显示只发了 1 发（无条目 media_id 可补）、回包无错
    /// （顶层 collected_media/playlists）却未变——取消疑似要
    /// 的根本不是 track id，而是收藏记录自身的 id。本版把
    /// 取消改成**多变体接力**：第 1 发 track id、第 2 发条
    /// 目级 media_id、第 3 发 mget 规范实体 id、第 4 发条目
    /// 原样收录型（type 字面非 "track" 时）或带 playlist_id
    /// （我喜欢歌单 id）一发；**每发后即**静置 1.2 秒绕缓存
    /// 现拉复查、歌消失即停，逐发记「消变N 尾… err 复查变/
    /// 未变」进探针——哪一发删成、用的什么 id，下版据此定
    /// 版。回包摘要扩为全文留痕（见 collectResponseSummary），
    /// 探针整体上限放宽到 500 字。收藏（action=1）仍单发同
    /// 形，请求体一字未改；抛错语义不变（任一发请求抛错即
    /// 整单抛错、探针照记）。
    /// v67（任务一/二/三/四）：v66 设备实证——media_entity
    /// 只三键 {media_id, media_type, track_entity}，取消两发
    /// （track 名义 id 与 media_id 实为同值）回包均 err=无、
    /// 回包 collected_media 仍含 1 条（服务器自报仍收藏），
    /// 复查未变。从没试过的 id 是 track_entity 嵌套对象自
    /// 身的 id，回显 collected_media[0].id 的值也从没被捕
    /// 获过。本版：解析双 id 并存（Song.qishuiTrackID，
    /// attachMediaID 挂载）；取消改接力 v2——第 1 发 track
    /// 实体 id（与 media_id 同值跳过并记明）、第 2 发
    /// media_id（现行路对照）、第 3 发任一发回包回显的
    /// collected_media[0].id、第 4 发 collect_action 以
    /// JSON 布尔 false 发送（id 用 track 实体 id）；逐发记
    /// 「消变N 用<种>尾… 回显尾… 复查变/未变」。开打前加
    /// mget 只读探针（用 media_id 查目标歌实体，记首实体
    /// id 尾 + 收藏类键名）。v66 的原型/单id 两发退役。收
    /// 藏路仍单发同形、请求体一字未改；抛错语义不变。
    /// v68（任务一/二）：v67 设备定版——media_id 与 track
    /// 实体 id 同值（唯一 id）、整数 action=0 无错接受但不
    /// 落库、布尔被 err 28001007 拒；id 与 action 形态均已
    /// 穷尽，问题在端点。外部实证（官方 PC 3.7.0 合同）：
    /// 取消喜欢是独立端点 POST /me/collection/media/delete、
    /// body 只有 media（无 scene、无 collect_action）。本版
    /// 取消改端点接力 v3：第 1 发 /me/collection/media/
    /// delete、第 2 发 /media/collect/delete/（同族猜测
    /// 口）、第 3 发现行 /media/collect/ + action=0 兜底；
    /// 逐发复查、变即停；单发 err/抛错只记探针不中断接
    /// 力，三发全抛错才按失败收尾。v67 的 id 接力与布尔发
    /// 退役；收藏路仍单发同形一字未改；mget 探针保留。另
    /// 探针改粘性（MusicSourceAPI 页脚组装不再读后清）。
    /// v69（任务一/二/三）：v68 设备验收——取消三发全灭，
    /// 删集/删media 两发均抛「数据格式有误」：该错出自底层
    /// http() 在回包正文 JSON 解析失败时（HTTP 2xx 已过），
    /// 服务器原话被扔掉没人看过。本版只做取证：① http()
    /// 解析失败时把原始回包摘要（HTTP 状态/字节数/正文前
    /// 120 字）写入静态暂存 lastRawPeek，抛错文案与所有路
    /// 径行为不变；② 取消接力改四发（删集裸 body → 删集
    /// 带 scene 变体 → 删media → 旧 action0），每发前清暂
    /// 存、抛错即取走拼进该发探针「原话[…]」，判明 /delete
    /// 两发的回包到底是网关错误页、空包还是异形成功包；
    /// ③ mget 探针失败留因（错误文案前 40 字）。收藏路仍
    /// 单发同形一字未改。
    /// v70（任务一/二）：v69 定版——/delete 两发的原话全是
    /// HTTP200 长 3635 的「抖音开放平台」首页 HTML：网关对
    /// 白名单外 path 一律回门户页，这两个原生删除端点在开
    /// 放面不存在。原生合同还剩「歌单路」一条候选（普通歌
    /// 单删歌 /me/playlist/media/delete{playlist_id,media}；
    /// 喜欢单在原生被特判回收藏路，但开放面没有收藏删除
    /// 口，歌单路是最后的候选）。本版：① 拉喜欢时把选中
    /// 的 type==1 单 id 原值存进 lastLikedPlaylistID；② 取
    /// 消接力改 v5——第 1 发 /me/playlist/media/delete 带
    /// playlist_id（单 id 为空跳过并记明）、第 2 发
    /// /playlist/media/delete/ 同 body、第 3 发 /media/
    /// delete/、第 4 发现行 action=0 兜底；判据机械：回
    /// HTML=端点不存在、回 JSON=进入业务层。RawPeek/
    /// mget 留因/探针粘性全保留；收藏路仍单发同形一字未改。
    /// v72：新线索（ly-music-source 逐行实读）——原生删除
    /// 口可只带 passport 会话 Cookie 调用（无 x-helios/
    /// x-medusa）。本版接力前面加「原生删」为第一发：App
    /// 内 passport 扫码登录（独立 Keychain 键）拿到会话
    /// 后，POST api.qishui.com/luna/pc/me/collection/
    /// media/delete + pcQuery + Cookie、body 无 scene；
    /// 取证/复查/收敛与 v5 完全同轨，探针段记「原生删
    /// [回<err> 复查变/未变 原话[…]]」；无 Cookie 时不
    /// 发、只记「原生删[未原生登录]」，其余行为与 v70
    /// 逐字同。收藏路仍单发同形一字未改。
    func setCollected(
        song: Song, collected: Bool, record: QishuiRecord
    ) async throws {
        let trackID = song.id
        guard Self.isValidQishuiTrackID(trackID) else {
            throw QishuiError.server("汽水音乐歌曲标识无效")
        }
        var outcomes: [String] = []
        let operation = collected ? "收藏" : "取消收藏"
        defer {
            let isConfirmed = nativeHeader.map {
                hasConfirmedWebAccount(header: $0, scanUID: record.uid)
            } ?? false
            favoriteWriteReport = "\(operation) · 曲目 \(Self.shortHash(trackID))"
                + " · 网页会话 \(passportCookie == nil ? "无" : "有")"
                + " · 手动确认 \(isConfirmed ? "有效" : "无")"
                + "\n" + outcomes.joined(separator: "\n")
        }
        let action = collected ? 1 : 0
        var kinds: [String] = []
        var summaries: [String] = []
        var shotNotes: [String] = []
        var sentIDs: Set<String> = []
        // v67（任务三）：最近一发回包回显的 collected_media[0]
        //（服务器自报仍收藏的那条记录）；sendOne 每发更新，
        // 取消接力第 3 发拿它当弹药。
        var lastEcho: (id: String, type: String)?
        // v67（任务四）：mget 只读探针结论（取消开打前查一
        // 次），probeText 拼在尾段。
        var mgetNote = ""
        // v70（任务二）：歌单路删除发用的喜欢单 id 记账
        //（尾 6 位或「单id无」），probeText 拼在尾段。
        var playlistNote = ""
        // v67（任务一）：条目 media_id 的实值——挂载值优先，
        // 否则 qishuiId 本体即是它（解析口径：qishuiId 取自
        // media_id，挂载只在不同值时另存）；track 实体 id 为
        // 解析新捕获的 Song.qishuiTrackID。
        let mediaIDValue = song.qishuiMediaID.flatMap {
            Self.isValidQishuiTrackID($0) ? $0 : nil
        } ?? trackID
        let entityIDValue = song.qishuiTrackID.flatMap {
            Self.isValidQishuiTrackID($0) ? $0 : nil
        }
        // v67（任务二）：这首歌的全部已知身份（复查判成员
        // 用）——qishuiId 本体 + 挂载的 media_id / track 实体
        // id（有才算），接力每发再并入本发 id。
        var knownIDs: Set<String> = [trackID]
        if let mediaID = song.qishuiMediaID {
            knownIDs.insert(mediaID)
        }
        if let entityID = entityIDValue {
            knownIDs.insert(entityID)
        }
        // 单发：body 与安卓同形（media/scene/collect_action）；
        // 取消接力 v2 第 4 发可经 boolAction 把 collect_
        // action 换成 JSON 布尔 false（v67 任务二）。回包摘
        // 要一律全文留痕（任务一），成功才记已发 id 并返回
        // data。
        func sendOne(
            id: String, kind: String, type: String = "track",
            extra: [String: Any] = [:], boolAction: Bool = false,
            path: String = "/media/collect/", bareBody: Bool = false,
            withScene: Bool = false, playlistID: String = ""
        ) async throws -> [String: Any] {
            kinds.append(kind)
            var body: [String: Any]
            if bareBody {
                // v68（任务一）：原生合同的 /delete 形——body
                // 只有 media，无 scene、无 collect_action。
                body = ["media": [["id": id, "type": type]]]
                // v69（任务二）：删集 scene 变体——开放面或需
                // 与收藏同形 body，裸 body 基础上只补 scene。
                if withScene { body["scene"] = "" }
                // v70（任务二）：歌单路删除形——裸 body 基
                // 础上补 playlist_id（非空才补，默认参下所
                // 有既有调用请求体逐字不变）。
                if !playlistID.isEmpty {
                    body["playlist_id"] = playlistID
                }
            } else {
                body = [
                    "media": [["id": id, "type": type]],
                    "scene": "", "collect_action": action,
                ]
                if boolAction { body["collect_action"] = false }
                for (key, value) in extra { body[key] = value }
            }
            do {
                let data = try await platform(
                    path: path, body: body,
                    signed: true, record: record
                )
                summaries.append(Self.collectResponseSummary(data))
                if let echo = Self.collectEcho(data) {
                    lastEcho = echo
                }
                sentIDs.insert(id)
                return data
            } catch {
                summaries.append(
                    "回[抛错 \(String(error.localizedDescription.prefix(24)))]"
                )
                throw error
            }
        }
        func probeText() -> String {
            let head = collected ? "上次收" : "上次取消"
            var text = "\(head)：发\(kinds.count)发"
            if !collected, !kinds.isEmpty {
                text += "（\(kinds.joined(separator: "+"))）"
            }
            if !summaries.isEmpty {
                text += " " + summaries.joined(separator: "·")
            }
            if !shotNotes.isEmpty {
                text += " " + shotNotes.joined(separator: "·")
            }
            // v67（任务四）：mget 只读探针尾段。
            if !mgetNote.isEmpty {
                text += " " + mgetNote
            }
            // v70（任务二）：喜欢单 id 记账尾段。
            if !playlistNote.isEmpty {
                text += " " + playlistNote
            }
            // v66（任务一）：上限 240 → 500（接力多发 + 回包
            // 全文摘要要装得下）。
            // v67：再放宽到 700（回显段 + 消变新记法 + mget
            // 尾段要装得下）。
            // v69：再放宽到 1200（四发接力 + 逐发原话段，
            // 不放宽会被尾部截断丢掉取证本意）。
            return text.count > 1200
                ? String(text.prefix(1200)) + "…" : text
        }
        // v70（任务二）：取消接力 v5 单发——v69 的 v4 全部
        // 取证口径原样保留（发前清 lastRawPeek 暂存、抛错
        // 立即取走拼本发探针「原话[…]」、回包 err 只记账、
        // 抛错 catch 记账绝不冒泡、静置 1.2 秒复查、逐发
        // 记「消变N 用<简称> err=… 回显尾… 复查变/未变/
        // 未知」；返回 true = 歌已消失停），只改弹药：歌
        // 单路两发经 playlistID 把喜欢单 id 塞进 body。
        // 抛错次数由 shotThrows 累计、实发数由 shotsFired
        // 累计（第 1 发可能因单 id 为空被跳过），末错存
        // lastShotError，实发全抛错才由调用方按失败收尾。
        // id 恒用 media_id；复查按全部已知 id 集判成员。
        var shotThrows = 0
        var shotsFired = 0
        var lastShotError: Error?
        func relayShotV5(
            seq: Int, path: String, kind: String,
            bareBody: Bool, playlistID: String = "", id: String? = nil
        ) async -> Bool {
            guard !Task.isCancelled else { return false }
            shotsFired += 1
            Self.lastRawPeek = ""
            var data: [String: Any]?
            var peek = ""
            do {
                data = try await sendOne(
                    id: id ?? mediaIDValue, kind: kind, path: path,
                    bareBody: bareBody, playlistID: playlistID)
            } catch {
                shotThrows += 1
                lastShotError = error
                peek = Self.lastRawPeek
            }
            guard let reply = data else {
                outcomes.append("\(kind)：请求失败")
                return false
            }
            let code = Self.collectErrText(reply)
            guard code == "无" || code == "0" else {
                outcomes.append("\(kind)：业务码 \(Int64(code).map(String.init) ?? "异常")")
                return false
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let verdict = await verifyUncollectGone(
                ids: knownIDs, record: record
            )
            outcomes.append("\(kind)：\(verdict)")
            let gone = verdict == "复查 已变"
            let verdictText = gone ? "复查变"
                : (verdict == "复查 未变" ? "复查未变" : "复查未知")
            let errText = data.map {
                "err=\(Self.collectErrText($0))"
            } ?? "err=抛错"
            let echoText = lastEcho.map {
                "回显尾\($0.id.suffix(6))"
            } ?? "回显无"
            var note = "消变\(seq) 用\(kind) \(errText)"
                + " \(echoText) \(verdictText)"
            if !peek.isEmpty {
                note += " 原话[\(peek)]"
            }
            shotNotes.append(note)
            return gone
        }
        // v72：原生删单发——记账口径与 sendOne 完全一致
        //（kinds/summaries/lastEcho/sentIDs 同组），弹药
        // 换成 nativeDeleteRequest（原生删除口 + passport
        // Cookie、body 无 scene）。
        func sendNativeDelete(
            id: String, kind: String, cookie: String
        ) async throws -> [String: Any] {
            kinds.append(kind)
            do {
                let data = try await nativeDeleteRequest(
                    id: id, cookie: cookie, expectedUID: record.uid)
                summaries.append(Self.collectResponseSummary(data))
                if let echo = Self.collectEcho(data) {
                    lastEcho = echo
                }
                sentIDs.insert(id)
                return data
            } catch {
                summaries.append(
                    "回[抛错 \(String(error.localizedDescription.prefix(24)))]"
                )
                throw error
            }
        }
        // v72：原生删 = 取消接力第一发——取证口径与
        // relayShotV5 完全同轨（发前清 lastRawPeek 暂存、
        // 抛错立即取走拼原话、计数器共用 shotsFired/
        // shotThrows/lastShotError、静置 1.2 秒复查、复查
        // 变即停），探针段形为「原生删[回<err> 复查变/未
        // 变/未知 原话[…]]」。仅当 Keychain 有 passport
        // Cookie 时才发；无则不发、只记未登录、接力照旧。
        func relayShotNative(id: String) async -> Bool {
            guard !Task.isCancelled else { return false }
            guard let cookie = passportCookie, !cookie.isEmpty else {
                shotNotes.append("原生删[未原生登录]")
                return false
            }
            shotsFired += 1
            Self.lastRawPeek = ""
            var data: [String: Any]?
            var peek = ""
            do {
                data = try await sendNativeDelete(
                    id: id, kind: "原生删", cookie: cookie)
            } catch {
                shotThrows += 1
                lastShotError = error
                peek = Self.lastRawPeek
                outcomes.append("官网删除：\(Self.favoriteFailureSummary(error))")
                return false
            }
            guard let reply = data else { return false }
            let code = Self.nativeWriteErrText(reply)
            guard (code == "无" || code == "0"), Self.nativeEnvelopeError(reply) == 0 else {
                outcomes.append("官网删除：服务端拒绝")
                return false
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let verdict = await verifyUncollectGone(
                ids: knownIDs, record: record
            )
            let receipt = reply.isEmpty ? "成功状态但无正文" : "有响应正文"
            outcomes.append("官网删除（\(receipt)）：\(verdict)")
            let gone = verdict == "复查 已变"
            let verdictText = gone ? "复查变"
                : (verdict == "复查 未变" ? "复查未变" : "复查未知")
            let errText = data.map {
                "回\(Self.collectErrText($0))"
            } ?? "回抛错"
            var note = "原生删[\(errText) \(verdictText)"
            if !peek.isEmpty {
                note += " 原话[\(peek)]"
            }
            note += "]"
            shotNotes.append(note)
            return gone
        }
        do {
            if collected {
                do {
                    _ = try await sendOne(id: entityIDValue ?? trackID, kind: "收藏")
                } catch {
                    outcomes.append("收藏：\(Self.favoriteFailureSummary(error))")
                    throw error
                }
                for _ in 0..<2 {
                    try await Task.sleep(nanoseconds: 1_200_000_000)
                    if await collectionMembership(
                        ids: knownIDs, record: record, includeWeb: false
                    ) == true {
                        outcomes.append("已确认收藏")
                        shotNotes.append("复查 已收藏")
                        lastUncollectProbe = probeText()
                        return
                    }
                }
                throw QishuiError.server("汽水音乐尚未确认收藏，请刷新后核对")
            }
            // v67（任务四）：mget 只读探针——开打前用
            // media_id 查一次目标歌实体，记首实体 id 尾 +
            // 实体/base_info 两层含 collect 的键名（is_
            // collected 类字段在不在、叫什么）；失败只记
            // 「mget[败]」，不拦接力。只读不写。
            // v69（任务三）：失败改记原因（错误文案前 40
            // 字），如「mget[败 数据格式有误]」。
            do {
                let entity = try await trackEntity(
                    id: mediaIDValue, record: record, signed: true
                )
                var firstID = QishuiJSON.str(
                    QishuiJSON.obj(entity, "base_info"), "id")
                if firstID.isEmpty {
                    firstID = QishuiJSON.str(entity, "id")
                }
                var collectKeys: [String] = []
                for dict in [entity,
                             QishuiJSON.obj(entity, "base_info")] {
                    for key in dict.keys.sorted()
                    where key.lowercased().contains("collect")
                        && !collectKeys.contains(key) {
                        collectKeys.append(key)
                    }
                }
                mgetNote = "mget[尾"
                    + (firstID.isEmpty
                        ? "无" : String(firstID.suffix(6)))
                    + " 收藏键"
                    + (collectKeys.isEmpty
                        ? "无" : collectKeys.joined(separator: ","))
                    + "]"
            } catch {
                mgetNote = "mget[败 "
                    + String(error.localizedDescription.prefix(40))
                    + "]"
            }
            // v70（任务二）：歌单路接力四发。v69 定版：收
            // 藏命名空间的 /delete 两端点在开放面不存在
            //（网关回门户 HTML）；原生合同还剩歌单路——普
            // 通歌单删歌端点带 playlist_id。喜欢单 id 取
            // 本轮存档（任务一），探针记尾 6 位备查。第 1
            // 发 /me/playlist/media/delete 带 playlist_id
            //（单 id 为空跳过并记明）、第 2 发 /playlist/
            // media/delete/ 同 body（单 id 为空时 body 无
            // playlist_id、只验端点存亡）、第 3 发
            // /media/delete/、第 4 发现行 action=0 兜底；
            // 任一发复查变即停，判据：回 HTML=不存在、回
            // JSON=进入业务层（原话取证见 relayShotV5）。
            let likedID = (try? await accountPlaylists(record: record))
                .flatMap { Self.pickLikedPlaylist(from: $0)?.id } ?? ""
            playlistNote = likedID.isEmpty
                ? "单id无"
                : "单尾\(likedID.suffix(6))"
            // 有原生会话时优先用专用删除接口，其次用签名取消。
            // 各路复查均通过后结束，避免继续写同一首歌。
            try Task.checkCancellation()
            var stopped = await relayShotNative(id: entityIDValue ?? trackID)
            if !stopped, mediaIDValue != (entityIDValue ?? trackID),
               !(passportCookie ?? "").isEmpty {
                stopped = await relayShotNative(id: mediaIDValue)
            }
            if !stopped {
                stopped = await relayShotV5(
                    seq: 1, path: "/media/collect/",
                    kind: "取消收藏", bareBody: false, id: trackID)
            }
            if !stopped, mediaIDValue != trackID {
                stopped = await relayShotV5(
                    seq: 2, path: "/media/collect/",
                    kind: "取消收藏·条目", bareBody: false)
            }
            if likedID.isEmpty {
                shotNotes.append("消变3 跳过 单id无")
            } else if !stopped {
                stopped = await relayShotV5(
                    seq: 3, path: "/me/playlist/media/delete",
                    kind: "删单", bareBody: true,
                    playlistID: likedID)
            }
            if !stopped {
                stopped = await relayShotV5(
                    seq: 4, path: "/playlist/media/delete/",
                    kind: "删单2", bareBody: true,
                    playlistID: likedID)
            }
            if !stopped {
                stopped = await relayShotV5(
                    seq: 5, path: "/media/delete/",
                    kind: "删媒", bareBody: true)
            }
            try Task.checkCancellation()
            if !stopped, outcomes.contains(where: { $0.contains("复查 ") }) {
                // 服务端同步可能晚于第一轮复查。
                try await Task.sleep(nanoseconds: 1_500_000_000)
                let verdict = await verifyUncollectGone(
                    ids: knownIDs, record: record)
                shotNotes.append(verdict)
                outcomes.append("延迟\(verdict)")
                stopped = verdict == "复查 已变"
            }
            guard stopped else {
                if shotsFired > 0, shotThrows >= shotsFired,
                   let shotError = lastShotError {
                    throw shotError
                }
                if outcomes.contains(where: { $0.contains("当前扫码账号无法核对") }) {
                    throw QishuiError.server("汽水官网账号尚未确认，请在设置点「核对并启用官网账号」后重试")
                }
                throw QishuiError.server(
                    passportCookie == nil
                        ? "汽水未确认取消收藏。可在设置补充汽水官网登录后重试"
                        : "汽水音乐尚未确认取消收藏，可在设置导出日志")
            }
            lastUncollectProbe = probeText()
        } catch {
            lastUncollectProbe = probeText()
            throw error
        }
    }

    /// v66（任务一）：/media/collect/ 回包 err 类键值（err/
    /// status_code/code/err_code 中首个存在的），无则「无」。
    private static func collectErrText(
        _ data: [String: Any]
    ) -> String {
        for key in ["err", "status_code", "code", "err_code"] {
            if data[key] != nil {
                return QishuiJSON.str(data, key)
            }
        }
        return "无"
    }

    /// v66（任务一）：回包某键的值摘要——数组记个数 + 首元素
    /// 键名集、字典记键数 + 键名集、标量记短值、空记「空」；
    /// 键不存在返回 nil。只记形状与键名，不记任何 id 全值。
    private static func collectKeyValueForm(
        _ data: [String: Any], _ key: String
    ) -> String? {
        guard let value = data[key] else { return nil }
        if let array = value as? [Any] {
            var text = "\(key):数\(array.count)"
            if let first = array.first as? [String: Any] {
                text += "首键[" + first.keys.sorted().prefix(8)
                    .joined(separator: ",") + "]"
            }
            return text
        }
        if let dict = value as? [String: Any] {
            return "\(key):典\(dict.count)键["
                + dict.keys.sorted().prefix(8)
                    .joined(separator: ",") + "]"
        }
        if value is NSNull { return "\(key):空" }
        return "\(key):标"
            + String(QishuiJSON.str(data, key).prefix(12))
    }

    /// v67（任务三）：/media/collect/ 回包 collected_media[0]
    /// 的 id/type 原值——服务器取消后回包 err=无、自报「仍
    /// 收藏」时，回显的正是这条记录，它的 id 此前从没被捕
    /// 获过（摘要只记了个数与键名）。取消接力第 3 发就打
    /// 它；探针里只记尾 6 位。
    private static func collectEcho(
        _ data: [String: Any]
    ) -> (id: String, type: String)? {
        guard let list = data["collected_media"] as? [Any],
              let first = list.first as? [String: Any] else {
            return nil
        }
        let id = QishuiJSON.str(first, "id")
        guard !id.isEmpty else { return nil }
        return (id, QishuiJSON.str(first, "type"))
    }

    /// v64（汽水附记）：/media/collect/ 回包（platform 返回的
    /// data 对象）摘要——err/status_code/code/err_code 中首个
    /// 存在的键值 + 顶层键名前 8 个（排序后）。只记键名与码
    /// 值，不记任何 id/token。
    /// v66（任务一）：全文留痕扩容——再加 collected_media 与
    /// playlists 两键的值摘要（类型/个数/首元素键名集）：服
    /// 务器无错回包却不落库时，回包里这两处到底装了什么（空
    /// 数组？原样弹回？）是判读关键。
    /// v67（任务三）：再加回显段——collected_media[0] 的 id
    /// 尾 6 位与 type 原值（collectEcho），收/取消每发回包
    /// 都留，取消接力上下文另从原 data 取全值用。
    private static func collectResponseSummary(
        _ data: [String: Any]
    ) -> String {
        let keys = data.keys.sorted().prefix(8).joined(separator: ",")
        var text = "回[err=\(collectErrText(data))"
            + " 键\(keys.isEmpty ? "空" : keys)"
        for key in ["collected_media", "playlists"] {
            if let form = collectKeyValueForm(data, key) {
                text += " " + form
            }
        }
        if let echo = collectEcho(data) {
            text += " 显尾\(echo.id.suffix(6))"
                + (echo.type.isEmpty ? "" : "/\(echo.type)")
        }
        return text + "]"
    }

    private func verifyUncollectGone(
        ids: Set<String>, record: QishuiRecord
    ) async -> String {
        switch await collectionMembership(ids: ids, record: record) {
        case true?: return "复查 未变"
        case false?: return "复查 已变"
        case nil: return "复查 未知"
        }
    }

    /// 使用与首页相同的账号和收藏来源核对。只有完整读取后才能确认歌曲不存在。
    private func collectionMembership(
        ids: Set<String>, record: QishuiRecord, includeWeb: Bool = true
    ) async -> Bool? {
        func containsTarget(_ songs: [Song]) -> Bool {
            songs.contains { !ids.isDisjoint(with: Self.collectionTrackIDs($0)) }
        }

        return await DefaultMusicSourceAPI.$bypassResponseCache.withValue(true) {
            await DefaultMusicSourceAPI.$bustServerCache.withValue(true) {
                var complete = true
                if let playlists = try? await accountPlaylists(record: record),
                   let liked = Self.pickLikedPlaylist(from: playlists) {
                    let candidates = [liked] + playlists.filter {
                        $0.id != liked.id && ($0.type == 1 || $0.type == 4)
                    }
                    for playlist in candidates {
                        guard !Task.isCancelled else { return nil }
                        do {
                            let songs = try await likedPlaylistSongs(
                                playlistID: playlist.id, ownerID: playlist.ownerID,
                                record: record, signed: true, requireComplete: true)
                            if containsTarget(songs) { return true }
                        } catch {
                            complete = false
                        }
                    }
                } else {
                    complete = false
                }
                let itemTypes: [[String]?] = [["track"], nil]
                for types in itemTypes {
                    guard !Task.isCancelled else { return nil }
                    do {
                        let collection = try await collectedSongsVariant(
                            record: record, itemTypes: types,
                            scanAll: true, requireComplete: true)
                        if containsTarget(collection.songs) { return true }
                    } catch {
                        complete = false
                    }
                }
                if includeWeb {
                    do {
                        if let native = try await matchingNativeCollection(record: record),
                           containsTarget(native) { return true }
                    } catch {
                        complete = false
                    }
                }
                return complete ? false : nil
            }
        }
    }

    /// 安卓 setSongCollection 的 id 硬校验同款：1–30 位纯数字。
    private static func isValidQishuiTrackID(_ id: String) -> Bool {
        id.count >= 1 && id.count <= 30
            && id.allSatisfy { $0.isNumber && $0.isASCII }
    }

    // MARK: - v87 原生取址（track_v2）与歌词

    /// v87：取址改原生（Mineradio fetchQishuiPcTrackV2 +
    /// resolveQishuiDownloadInfo）：POST /luna/pc/track_v2
    /// 先行（失败或信封非 0 换 GET 同端点）；流收集 =
    /// track.audio_info.play_info_list + bit_rates +
    /// player.video_model 全树 + player.url_player_info
    /// 二跳（整罐 Cookie）；选取照 qishuiBetterStream-
    /// Candidate（时长差 >1s 定胜负 → 音质档 → 码率 →
    /// 体积），未加密可直放的流优先（现行 playableWithout-
    /// Decryption 口径）、全带加密标记时退全集最优，域名
    /// 白名单沿用现行 isTrustedURL。开放面 mget 旧路
    ///（下方 resolvePlayURL(song:record:)）留树休眠。
    func resolvePlayURL(song: Song) async throws -> String {
        do {
            let posted = try await nativeTrackV2Post(id: song.id)
            if Self.nativeEnvelopeError(posted) == 0,
               let url = await nativeBestPlayURL(fromTrackV2: posted) {
                return url
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
        }
        let payload = try await nativeTrackV2Get(id: song.id)
        guard let url = await nativeBestPlayURL(fromTrackV2: payload) else {
            throw QishuiError.server("汽水官网没有返回可直接播放的地址")
        }
        return url
    }

    private func nativeTrackV2Post(
        id: String
    ) async throws -> [String: Any] {
        try await nativePOST(path: "/luna/pc/track_v2", body: [
            "track_id": id, "media_type": "track",
            "queue_type": "favorite_track_playlist",
            "scene_name": "library",
        ])
    }

    private func nativeTrackV2Get(
        id: String
    ) async throws -> [String: Any] {
        try await nativeGET(
            path: "/luna/pc/track_v2",
            extra: [("track_id", id), ("media_type", "track")])
    }

    /// v87：原生流候选（Mineradio qishuiStreamFromObject
    /// 的字段口径；clear = 未加密可直放）。
    private struct NativeStream {
        var url: String
        var bitrateKbps: Int64
        var size: Int64
        var durationSec: Int64
        var quality: String
        var format: String
        var clear: Bool
    }

    private static func nativeStreamURL(
        _ dict: [String: Any]
    ) -> String {
        for key in ["main_play_url", "MainPlayUrl", "main_url",
                    "MainUrl", "url", "URL", "play_url",
                    "PlayURL", "playable_url", "PlayableUrl"] {
            let value = QishuiJSON.str(dict, key)
            if !value.isEmpty { return value }
        }
        for key in ["backup_play_url", "BackupPlayUrl",
                    "backup_url", "BackupUrl", "backup_url_1",
                    "backup_url_2", "backup_url_3"] {
            let value = QishuiJSON.str(dict, key)
            if !value.isEmpty { return value }
        }
        for key in ["backup_urls", "url_list", "UrlList"] {
            if let list = dict[key] as? [Any] {
                for element in list {
                    if let text = element as? String,
                       text.hasPrefix("http") { return text }
                }
            }
        }
        return ""
    }

    /// Mineradio qishuiNormalizeDurationSeconds /
    /// qishuiNormalizeBitrateKbps 同口径：>1000 视为
    /// ms / bps，整除换算。
    private static func nativeNormalizeUnits(
        _ value: Int64
    ) -> Int64 {
        value > 1000 ? value / 1000 : value
    }

    private static func nativeStream(
        from dict: [String: Any], inheritedDuration: Int64 = 0
    ) -> NativeStream? {
        let raw = nativeStreamURL(dict)
        guard !raw.isEmpty else { return nil }
        var url = raw
        if !isTrustedURL(url),
           let decoded = Data(base64Encoded: raw),
           let text = String(data: decoded, encoding: .utf8),
           isTrustedURL(text) {
            url = text
        }
        guard isTrustedURL(url) else { return nil }
        let meta = QishuiJSON.obj(dict, "video_meta")
        var duration = QishuiJSON.num(dict, "duration")
        if duration == 0 { duration = QishuiJSON.num(dict, "Duration") }
        if duration == 0 { duration = inheritedDuration }
        var bitrate: Int64 = 0
        for source in [dict, meta] {
            for key in ["bitrate", "Bitrate", "real_bitrate",
                        "RealBitrate", "br", "BR", "bit_rate",
                        "BitRate"] {
                let value = QishuiJSON.num(source, key)
                if value > 0 { bitrate = value; break }
            }
            if bitrate > 0 { break }
        }
        var size = QishuiJSON.num(dict, "size")
        if size == 0 { size = QishuiJSON.num(dict, "Size") }
        if size == 0 { size = QishuiJSON.num(dict, "file_size") }
        if size == 0 { size = QishuiJSON.num(meta, "size") }
        var quality = ""
        for key in ["quality", "Quality", "definition",
                    "Definition", "quality_type", "QualityType"] {
            let value = QishuiJSON.str(dict, key)
            if !value.isEmpty { quality = value; break }
        }
        var format = ""
        for key in ["format", "Format", "vtype", "VType",
                    "file_format", "FileFormat"] {
            let value = QishuiJSON.str(dict, key)
            if !value.isEmpty { format = value; break }
        }
        if format.isEmpty { format = QishuiJSON.str(meta, "format") }
        return NativeStream(
            url: url,
            bitrateKbps: nativeNormalizeUnits(bitrate),
            size: size,
            durationSec: nativeNormalizeUnits(duration),
            quality: quality, format: format,
            clear: playableWithoutDecryption(dict))
    }

    private static func parseJSONValue(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(
                with: data) else { return nil }
        return value
    }

    /// v87：video_model 全树收集流（Mineradio qishui-
    /// CollectVideoModelStreams）：节点可为对象 / JSON
    /// 字符串 / 数组，逐节点试解流，时长由 video_
    /// duration / duration 键向下继承，深度 ≤8。
    private static func collectNativeStreams(
        from value: Any, inheritedDuration: Int64,
        into out: inout [NativeStream], depth: Int
    ) {
        guard depth <= 8 else { return }
        var node = value
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(
                in: .whitespaces)
            guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
                  let parsed = parseJSONValue(trimmed)
            else { return }
            node = parsed
        }
        if let array = node as? [Any] {
            for element in array {
                collectNativeStreams(
                    from: element,
                    inheritedDuration: inheritedDuration,
                    into: &out, depth: depth + 1)
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }
        var duration = QishuiJSON.num(dict, "video_duration")
        if duration == 0 { duration = QishuiJSON.num(dict, "duration") }
        if duration == 0 { duration = QishuiJSON.num(dict, "Duration") }
        if duration == 0 { duration = inheritedDuration }
        if let stream = nativeStream(
            from: dict, inheritedDuration: duration) {
            out.append(stream)
        }
        for child in dict.values {
            collectNativeStreams(
                from: child, inheritedDuration: duration,
                into: &out, depth: depth + 1)
        }
    }

    /// v87：音质档排名（Mineradio qishuiQualityRank 逐项）。
    private static func nativeQualityRank(
        quality: String, format: String, bitrateKbps: Int64
    ) -> Int {
        let q = quality.lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        let f = format.lowercased()
        let losslessFormat = f.contains("flac")
            || f.contains("alac") || f.contains("wav")
        let losslessLabel = q.contains("lossless")
            || q.contains("flac") || q.contains("sq")
            || q.contains("svip")
        let hiresLabel = q.contains("hires")
            || q.contains("master")
        if hiresLabel && (losslessFormat || bitrateKbps >= 900) {
            return 110
        }
        if losslessLabel || losslessFormat || bitrateKbps >= 900 {
            return 100
        }
        if hiresLabel { return 90 }
        if q.contains("atmos") || q.contains("dolby")
            || q.contains("spatial") { return 88 }
        if q.contains("highest") || q.contains("excellent")
            || q.contains("superhigh") || q.contains("hq") {
            return 80
        }
        if q.contains("higher") || q.contains("high")
            || q.contains("320") || bitrateKbps >= 320 {
            return 70
        }
        if q.contains("standard") || q.contains("medium")
            || q.contains("normal") || q.contains("128")
            || bitrateKbps >= 128 { return 50 }
        if q.contains("low") || q.contains("preview") {
            return 10
        }
        return bitrateKbps > 0 ? 20 : 0
    }

    /// Mineradio qishuiBetterStreamCandidate 逐项：时长
    /// 差 >1s 定胜负，其次音质档、码率、体积。
    private static func nativeStreamIsBetter(
        _ a: NativeStream, than b: NativeStream
    ) -> Bool {
        if a.durationSec > 0 || b.durationSec > 0 {
            if a.durationSec > b.durationSec + 1 { return true }
            if b.durationSec > a.durationSec + 1 { return false }
        }
        let ar = nativeQualityRank(
            quality: a.quality, format: a.format,
            bitrateKbps: a.bitrateKbps)
        let br = nativeQualityRank(
            quality: b.quality, format: b.format,
            bitrateKbps: b.bitrateKbps)
        if ar != br { return ar > br }
        if a.bitrateKbps != b.bitrateKbps {
            return a.bitrateKbps > b.bitrateKbps
        }
        return a.size > b.size
    }

    private func nativeBestPlayURL(
        fromTrackV2 root: [String: Any]
    ) async -> String? {
        let data = QishuiJSON.obj(root, "data")
        var track = QishuiJSON.obj(data, "track")
        if track.isEmpty { track = QishuiJSON.obj(data, "track_info") }
        if track.isEmpty { track = QishuiJSON.obj(root, "track") }
        if track.isEmpty { track = QishuiJSON.obj(root, "track_info") }
        var player = QishuiJSON.obj(data, "track_player")
        if player.isEmpty {
            player = QishuiJSON.obj(root, "track_player")
        }
        if player.isEmpty {
            player = QishuiJSON.obj(track, "track_player")
        }
        var audioInfo = QishuiJSON.obj(track, "audio_info")
        if audioInfo.isEmpty {
            audioInfo = QishuiJSON.obj(root, "audio_info")
        }
        var streams: [NativeStream] = []
        for holder in [audioInfo, track] {
            for key in ["play_info_list", "PlayInfoList",
                        "playInfoList", "bit_rates", "bitRates"] {
                for item in QishuiJSON.arr(holder, key) {
                    if let stream = Self.nativeStream(from: item) {
                        streams.append(stream)
                    }
                }
            }
        }
        for holder in [player, track] {
            for key in ["video_model", "VideoModel", "videoModel"] {
                if let model = holder[key] {
                    Self.collectNativeStreams(
                        from: model, inheritedDuration: 0,
                        into: &streams, depth: 0)
                }
            }
        }
        // url_player_info 二跳（Mineradio fetchQishuiPlayerInfo）。
        var playerInfoURL = ""
        for key in ["url_player_info", "URLPlayerInfo",
                    "urlPlayerInfo"] {
            let value = QishuiJSON.str(player, key)
            if !value.isEmpty { playerInfoURL = value; break }
        }
        if !playerInfoURL.isEmpty,
           let info = await nativePlayerInfo(
            urlString: playerInfoURL) {
            let result = QishuiJSON.obj(info, "Result")
            var infoData = QishuiJSON.obj(result, "Data")
            if infoData.isEmpty {
                infoData = QishuiJSON.obj(result, "data")
            }
            if infoData.isEmpty {
                infoData = QishuiJSON.obj(info, "data")
            }
            if infoData.isEmpty {
                infoData = QishuiJSON.obj(info, "Data")
            }
            for holder in [infoData, info] {
                for item in QishuiJSON.arr(holder, "PlayInfoList") {
                    if let stream = Self.nativeStream(from: item) {
                        streams.append(stream)
                    }
                }
            }
        }
        let clear = streams.filter { $0.clear }
        guard var best = clear.first else { return nil }
        for stream in clear.dropFirst()
        where Self.nativeStreamIsBetter(stream, than: best) {
            best = stream
        }
        return best.url
    }

    /// v87：url_player_info 二跳（Mineradio 同形：整罐
    /// Cookie + Referer https://api.qishui.com/ + Web
    /// UA；失败静默回 nil，由调用方按已收集流定夺）。
    private func nativePlayerInfo(
        urlString: String
    ) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var headers: [String: String] = [
            "User-Agent": Self.nativeWebUA,
            "Accept": "application/json,text/plain,*/*",
            "Referer": "https://api.qishui.com/",
        ]
        if let jar = Self.loadPassportCookie(), !jar.isEmpty {
            headers["Cookie"] = jar
        }
        guard let (data, response) = try? await passportRawRequest(
            url: url, method: "GET", headers: headers),
              (200..<300).contains(response.statusCode)
        else { return nil }
        return QishuiJSON.parse(data)
    }

    /// v87：歌词改原生（Mineradio handleQishuiLyric 的
    /// 前两路）：① /luna/pc/track_v2 GET 回包全树找词；
    /// ② 官方公开 seo_track（beta-luna.douyin.com、无需
    /// 登录）兜底。KRC 形（[start,dur] 行头）转行级 LRC
    ///（现行 lrcFromKRC）。开放面 mget 旧路（下方
    /// lyrics(song:record:)）留树休眠。
    func lyrics(song: Song) async throws -> String {
        if let payload = try? await nativeTrackV2Get(id: song.id),
           let text = Self.nativeLyricText(in: payload) {
            return Self.nativeLyricNormalized(text)
        }
        if let payload = await nativeSeoTrack(id: song.id),
           let text = Self.nativeLyricText(in: payload) {
            return Self.nativeLyricNormalized(text)
        }
        throw SourceError.noURLReturned
    }

    private func nativeSeoTrack(
        id: String
    ) async -> [String: Any]? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "beta-luna.douyin.com"
        components.path = "/luna/h5/seo_track"
        components.queryItems = [
            URLQueryItem(name: "track_id", value: id),
            URLQueryItem(name: "device_platform", value: "web"),
        ]
        guard let url = components.url else { return nil }
        let headers = [
            "Accept": "application/json,text/plain,*/*",
            "User-Agent": Self.nativeWebUA,
            "Referer": "https://www.douyin.com/",
        ]
        guard let (data, response) = try? await passportRawRequest(
            url: url, method: "GET", headers: headers),
              (200..<300).contains(response.statusCode)
        else { return nil }
        return QishuiJSON.parse(data)
    }

    private static func nativeLyricNormalized(
        _ text: String
    ) -> String {
        let cleaned = text.replacingOccurrences(
            of: "\0", with: "")
        if cleaned.range(
            of: "\\[\\d+,\\d+\\]",
            options: .regularExpression) != nil,
           let lrc = lrcFromKRC(cleaned) {
            return lrc
        }
        return cleaned
    }

    /// v87：全树找歌词原文（Mineradio extractQishuiLyrics
    /// 的原文侧）：深度 ≤7、节点预算 600；键名含 lyric
    /// 的节点取文本，路径含 translat / tlyric 的归译文
    /// 跳过（本路只回原文）；album_tracks 等大列表键不下钻。
    private static func nativeLyricText(
        in root: [String: Any]
    ) -> String? {
        var found: String?
        var visited = 0
        func textFromNode(_ value: Any) -> String {
            if let text = value as? String {
                let trimmed = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                return trimmed.hasPrefix("http") ? "" : trimmed
            }
            guard let dict = value as? [String: Any]
            else { return "" }
            var entity = QishuiJSON.obj(dict, "lyric_entity")
            if entity.isEmpty {
                entity = QishuiJSON.obj(dict, "original_lyric")
            }
            if entity.isEmpty { entity = dict }
            for key in ["content", "lyric_text", "lyricText",
                        "text", "original_content",
                        "originalContent"] {
                if let child = entity[key] {
                    let text = textFromNode(child)
                    if !text.isEmpty { return text }
                }
            }
            return ""
        }
        func visit(_ node: Any, path: String, depth: Int) {
            guard found == nil, depth <= 7, visited < 600
            else { return }
            visited += 1
            if let dict = node as? [String: Any] {
                for (key, child) in dict {
                    if found != nil { return }
                    let childPath = path.isEmpty
                        ? key : path + "." + key
                    let lowered = key.lowercased()
                    if lowered.contains("lyric") {
                        let isTranslation = childPath.lowercased()
                            .contains("translat")
                            || lowered.contains("tlyric")
                        if !isTranslation {
                            let text = textFromNode(child)
                            if !text.isEmpty {
                                found = text
                                return
                            }
                        }
                    }
                    if ["album_tracks", "artist_tracks",
                        "chart_tracks", "comments", "prompts",
                        "recommend_media_list"].contains(lowered) {
                        continue
                    }
                    visit(child, path: childPath,
                          depth: depth + 1)
                }
            } else if let array = node as? [Any] {
                for element in array {
                    if found != nil { return }
                    visit(element, path: path, depth: depth + 1)
                }
            }
        }
        visit(root, path: "", depth: 0)
        return found
    }

    // MARK: 取址（mget → player_info.full.video_model_info → 白名单直链）

    /// 取单曲完整实体（/media/mget/，签名）。
    func trackEntity(id: String, record: QishuiRecord?, signed: Bool) async throws -> [String: Any] {
        let data = try await platform(path: "/media/mget/", body: [
            "media_list": [["id": id, "type": "track"]],
            "card_context": [String: Any](),
        ], signed: signed, record: record)
        let list = QishuiJSON.arr(data, "media_list")
        guard let first = list.first else {
            throw QishuiError.server("汽水音乐没有返回歌曲信息")
        }
        let entity = QishuiJSON.obj(first, "track_entity")
        return entity.isEmpty ? first : entity
    }

    /// 取播放直链：优先实体内嵌的 video_model 候选，其次 url_player_info
    /// 二跳（Result.Data.PlayInfoList）；所有候选必须过可信域名 + 未加密校验。
    /// v37（ITEM Q2）：对齐安卓 source() 的双路取址——安卓是
    /// listOf(true, false) 循环：先签名（登录）路取实体+解析，
    /// 请求失败或响应异常就换未签名（公开，client_token）路再来
    /// 一次，两路都败才算失败（错误收集成「登录：…；公开：…」）。
    /// iOS 此前只有签名一路：签名被服务端拒（回登录失效码）就
    /// 直接判死、报「登录失效」，而 mget 实体本身公开路可读
    /// （歌词路一直是未签名 mget 且正常）——这就是「新登录、能
    /// 搜、喜欢能拉、唯独播不了」的最后一环。现两路都试：公开
    /// 路救回时清掉签名路误置的 ticketExpired 标记；两路全败抛
    /// 合并错误（两路原文都在，含原始 err code，可直接定因）。
    func resolvePlayURL(song: Song, record: QishuiRecord?) async throws -> String {
        guard let record, record.isUsable else {
            throw QishuiError.server("汽水音乐需要登录后播放，请先扫码登录")
        }
        var failures: [String] = []
        var routes: [String] = []
        defer {
            playbackRouteReport = "播放取址 · 曲目 \(Self.shortHash(song.id)) · "
                + routes.joined(separator: " / ")
        }

        if let header = nativeHeader,
           await acceptsWebAccount(header: header, scanUID: record.uid) {
            do {
                let trackID = song.qishuiTrackID.flatMap {
                    Self.isValidQishuiTrackID($0) ? $0 : nil
                } ?? song.id
                let payload = try await nativePCRequest(
                    path: "/luna/pc/track_v2", cookieHeader: header,
                    body: ["track_id": trackID, "media_type": "track",
                           "queue_type": "favorite_track_playlist", "scene_name": "library"])
                if let url = await nativeBestPlayURL(fromTrackV2: payload) {
                    routes.append("PC 接口成功")
                    return url
                }
                routes.append("PC 接口未提供可直接播放的地址")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                routes.append("PC 接口失败：\(Self.favoriteFailureSummary(error))")
                failures.append("PC：\(error.localizedDescription)")
            }
            do {
                let url = try await resolvePlayURL(song: song)
                routes.append("官网成功")
                return url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                routes.append("官网失败")
                failures.append("官网：\(error.localizedDescription)")
            }
        } else {
            routes.append("官网未连接同一账号")
        }
        for signed in [true, false] {
            let label = signed ? "扫码登录" : "公开接口"
            do {
                try Task.checkCancellation()
                let url = try await resolvePlayURLOnce(
                    song: song, record: record, signed: signed)
                routes.append("\(label)成功")
                return url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                routes.append("\(label)失败：\(Self.favoriteFailureSummary(error))")
                failures.append("\(label)：\(error.localizedDescription)")
            }
        }
        throw QishuiError.server(
            "汽水音乐播放失败。可在设置重新扫码或使用同一账号完成汽水官网登录。"
            + failures.joined(separator: "；"))
    }

    /// 单路取址（签名与否由 signed 决定），逻辑与旧 resolvePlayURL 一致。
    private func resolvePlayURLOnce(
        song: Song, record: QishuiRecord, signed: Bool
    ) async throws -> String {
        let trackID = song.qishuiTrackID.flatMap {
            Self.isValidQishuiTrackID($0) ? $0 : nil
        } ?? song.id
        let response = try await trackEntity(id: trackID, record: record, signed: signed)
        let entity = Self.trackEntity(from: response)
        let playerInfo = QishuiJSON.obj(entity, "player_info")
        let full = QishuiJSON.obj(playerInfo, "full")
        let modelInfo = QishuiJSON.obj(full, "video_model_info")
        guard !modelInfo.isEmpty else {
            throw QishuiError.server("汽水音乐没有完整播放信息")
        }
        // video_model 可能是对象，也可能是 JSON 字符串（安卓双路）。
        var model: [String: Any] = [:]
        if let object = modelInfo["video_model"] as? [String: Any] {
            model = object
        } else if let text = modelInfo["video_model"] as? String,
                  let parsed = QishuiJSON.parse(Data(text.utf8)) {
            model = parsed
        }
        if let url = Self.clearURL(fromCandidates: Self.candidates(model, key: "video_list")) {
            return url
        }
        let playerInfoURL = QishuiJSON.str(modelInfo, "url_player_info")
        guard !playerInfoURL.isEmpty, Self.isTrustedURL(playerInfoURL),
              let url = URL(string: playerInfoURL) else {
            throw QishuiError.server("汽水音乐没有返回可播放地址")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await urlSession.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let json = QishuiJSON.parse(data) else {
            throw QishuiError.server("汽水音乐播放信息获取失败")
        }
        let resultData = QishuiJSON.obj(QishuiJSON.obj(json, "Result"), "Data")
        let root = resultData.isEmpty ? QishuiJSON.obj(json, "data") : resultData
        guard let playURL = Self.clearURL(
            fromCandidates: Self.candidates(root, key: "PlayInfoList")
        ) else {
            throw QishuiError.server("汽水音乐没有返回可播放地址")
        }
        return playURL
    }

    /// 候选集：值是数组取对象元素；是对象取其值里的对象（安卓 videoCandidates）。
    static func candidates(_ container: [String: Any], key: String) -> [[String: Any]] {
        if let array = container[key] as? [[String: Any]] { return array }
        if let object = container[key] as? [String: Any] {
            return object.values.compactMap { $0 as? [String: Any] }
        }
        return []
    }

    /// 第一条「未加密 + 可信」的直链（字段序 main_url → MainPlayUrl →
    /// backup_url → BackupPlayUrl；每字段先原值后 Base64 解码重试）。
    static func clearURL(fromCandidates candidates: [[String: Any]]) -> String? {
        for candidate in candidates where playableWithoutDecryption(candidate) {
            for field in ["main_url", "MainPlayUrl", "backup_url", "BackupPlayUrl"] {
                let raw = QishuiJSON.str(candidate, field)
                if !raw.isEmpty, isTrustedURL(raw) { return raw }
                if let decoded = Data(base64Encoded: raw),
                   let text = String(data: decoded, encoding: .utf8),
                   isTrustedURL(text) { return text }
            }
        }
        return nil
    }

    private static func flagged(_ value: String) -> Bool {
        !value.isEmpty && !["0", "false", "none", "null"].contains(value.lowercased())
    }

    static func playableWithoutDecryption(_ candidate: [String: Any]) -> Bool {
        let encryptInfo = QishuiJSON.obj(candidate, "encrypt_info")
        let checks = [
            QishuiJSON.str(encryptInfo, "encrypt"),
            QishuiJSON.str(encryptInfo, "spade_a"),
            QishuiJSON.str(candidate, "spade_a"),
            QishuiJSON.str(candidate, "PlayAuth"),
            QishuiJSON.str(candidate, "play_auth"),
            QishuiJSON.str(candidate, "Encrypt"),
            QishuiJSON.str(candidate, "EncryptionMethod"),
            QishuiJSON.str(candidate, "encryption_method"),
        ]
        return !checks.contains(where: flagged)
    }

    /// 安卓 qishuiTrustedUrl：https、端口 443、无账密、域名白名单
    /// （相等或 "."+域名 后缀）。URL.port 为 nil 时按 https 默认 443 放行。
    static func isTrustedURL(_ string: String) -> Bool {
        guard let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if let port = url.port, port != 443 { return false }
        let allowed = [
            "365yg.com", "douyinvod.com", "douyinscdn.com", "bytefcdn.com",
            "bytecdn.cn", "byteicdn.com", "ibytedtos.com", "pstatp.com",
            "snssdk.com", "bytedance.com", "bytetos.com", "volcvideo.com",
            "volccdn.com", "volces.com", "volcengineapi.com", "douyin.com",
            "qishui.com", "zijieapi.com", "zjcdn.com",
        ]
        return allowed.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    // MARK: 歌词（实体 display_info.lyric_info.lyric_entity）

    /// 取歌词文本（未签名 mget，与安卓 QishuiLyricsMatchSource 同路）：
    /// type=lrc/"" 时 content 本身就是 LRC；type=krc 时按 KRC 行格式
    /// 转成行级 LRC（逐字时间丢弃，显示是行级的，够用）。
    func lyrics(song: Song, record: QishuiRecord?) async throws -> String {
        let entity = try await trackEntity(
            id: song.id, record: record, signed: false
        )
        let display = QishuiJSON.obj(entity, "display_info")
        let lyricInfo = QishuiJSON.obj(display, "lyric_info")
        let lyricEntity = QishuiJSON.obj(lyricInfo, "lyric_entity")
        let content = QishuiJSON.str(lyricEntity, "content")
            .replacingOccurrences(of: "\0", with: "")
        let type = QishuiJSON.str(lyricEntity, "type").lowercased()
        guard !content.isEmpty else { throw SourceError.noURLReturned }
        if type == "krc" {
            return Self.lrcFromKRC(content) ?? content
        }
        return content
    }

    /// KRC 行形：[startMs,durationMs] 后跟 <offset,duration,0>字 段。
    /// 只保留行时间轴，拼成标准 LRC 行。
    static func lrcFromKRC(_ krc: String) -> String? {
        var lines: [String] = []
        for rawLine in krc.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else {
                continue
            }
            let header = line[line.index(after: line.startIndex)..<close]
            let headerParts = header.split(separator: ",")
            guard let startText = headerParts.first,
                  let startMs = Int(startText) else { continue }
            var text = String(line[line.index(after: close)...])
            // 去掉 <off,dur,0> 逐字标记，只留字面。
            while let open = text.firstIndex(of: "<"),
                  let shut = text[open...].firstIndex(of: ">") {
                text.removeSubrange(open...shut)
            }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let minutes = startMs / 60000
            let seconds = (startMs % 60000) / 1000
            let centis = (startMs % 1000) / 10
            lines.append(String(
                format: "[%02d:%02d.%02d]%@", minutes, seconds, centis, trimmed
            ))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

// MARK: - v103 WebView 通道探针（WKWebView 页内 fetch 对照）

/// WebView 通道一发的结果：reply = 拿到 HTTP 状态
/// 与回包原文；failure = 通道侧失败（错误描述原文，
/// 供轨迹段附记）。
private enum QishuiWebFetchOutcome {
    case reply(status: Int, body: String)
    case failure(String)
}

/// 一次性续体门：NSLock 保只 resume 一次（fetch 的
/// JS 完成与看门狗竞速，先到者赢、后到者静默丢弃）。
private final class QishuiWebResumeGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// 主帧加载等待：didFinish / didFail 两路与外部超时
/// 任一先到即 fire（只响一次）。非隔离 NSObject 口
/// 径照 QishuiWebLoginView.Coordinator 先例——回调
/// 恒在主队列、arm/fire 恒自主线程上下文调用。
private final class QishuiWebLoadWaiter: NSObject,
    WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false

    func arm(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func fire() {
        guard !fired else { return }
        fired = true
        continuation?.resume()
        continuation = nil
    }

    func webView(
        _ webView: WKWebView, didFinish navigation: WKNavigation!
    ) {
        fire()
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!, withError error: Error
    ) {
        fire()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        fire()
    }
}

/// v103：一次性 WKWebView 宿主——把胜者 sessionid
/// 写进 default store 的 cookie 罐，在 music.douyin.
/// com 官方网页源里以页内 fetch 打一发收藏请求，
/// 回 (HTTP 状态, 回包原文)。宿主随调用新建、用完
/// 释放（defer 里停载、摘代理、移出视图层级）。
/// 数据存储显式用 WKWebsiteDataStore.default()：
/// 与网页登录收割、与 v100 捞罐所读的签名器罐是同
/// 一个 default store 单例（签名器用默认 configura-
/// tion，其 store 即 .default()）。刻意不设
/// customUserAgent：默认 WebKit UA 与 WebKit TLS
/// 指纹同属被测的「通道」变量。
/// v104：入参改一源的 cookie 集；发射前先清仓内
/// qishui.com 域下受管名字旧值（防上一源 / 历史旧
/// 枚遮蔽本源），再逐枚写入本源集。宿主仍一发一
/// 个（新建 + defer 释放，不跨发复用 WebView 本
/// 体）；跨发共享的只有 default store 单例，这正
/// 是每发必须重跑卫生删除的原因。仓内名字清单由
/// qishuiStoreCookieNames 供驱动侧在开打前记段。
@MainActor
private final class QishuiWebChannel {
    /// v104：仓内受管 cookie 名——发射前先删这五名
    /// 的 qishui.com 域旧值防遮蔽（规格点名
    /// sessionid / sessionid_ss / sid_tt / sid_guard
    /// 四名；uid_tt 是源一写入集成员，不删会漏进
    /// 源二污染对照，一并纳入，见 V104-NOTES）。
    private static let managedCookieNames: Set<String> = [
        "sessionid", "sessionid_ss", "sid_tt",
        "sid_guard", "uid_tt",
    ]

    /// getAllCookies 的续体封装。
    private static func allCookies(
        of store: WKHTTPCookieStore
    ) async -> [HTTPCookie] {
        await withCheckedContinuation { (
            continuation: CheckedContinuation<
                [HTTPCookie], Never>
        ) in
            store.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
    }

    /// 仓卫生：删 qishui.com 域下受管名字的既有
    /// cookie（逐枚等删除完成），他域一概不动。
    private static func purgeManagedCookies(
        from store: WKHTTPCookieStore
    ) async {
        let existing = await allCookies(of: store)
        for cookie in existing
        where cookie.domain.hasSuffix("qishui.com")
            && managedCookieNames.contains(cookie.name) {
            await withCheckedContinuation { (
                continuation: CheckedContinuation<Void, Never>
            ) in
                store.delete(cookie) {
                    continuation.resume()
                }
            }
        }
    }

    /// setCookie 的续体封装（v112 裸发的单枚写入 /
    /// 快照恢复用；既有发射路的内联写法不动）。
    private static func setCookie(
        _ cookie: HTTPCookie, in store: WKHTTPCookieStore
    ) async {
        await withCheckedContinuation { (
            continuation: CheckedContinuation<Void, Never>
        ) in
            store.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    /// delete 的续体封装（v112 裸发的清仓 / 恢复
    /// 用）。
    private static func deleteCookie(
        _ cookie: HTTPCookie, from store: WKHTTPCookieStore
    ) async {
        await withCheckedContinuation { (
            continuation: CheckedContinuation<Void, Never>
        ) in
            store.delete(cookie) {
                continuation.resume()
            }
        }
    }

    /// v104：仓内 qishui.com 域 cookie 的名字清单
    /// （去重排序，只记名不记值）——供轮转驱动在
    /// 开打前记入轨迹，先于任何一发的卫生删除与
    /// 写入。
    static func qishuiStoreCookieNames() async -> [String] {
        let store = WKWebsiteDataStore.default()
            .httpCookieStore
        let names = await allCookies(of: store)
            .filter { $0.domain.hasSuffix("qishui.com") }
            .map { $0.name }
        return Set(names).sorted()
    }

    /// v105：仓快照——qishui.com 域 cookie 的名字清
    /// 单 + 全部 sessionid 值（按仓内原序，含同名多
    /// 枚）。供轮转驱动在任何一发之前读取：仓指纹与
    /// 源·仓的发射资格都以此为准（卫生删除后仓原值
    /// 不可复得）。sessionid 值只在调用方内部用于组
    /// 装指纹，绝不落盘明文。
    static func qishuiStoreSnapshot() async
        -> (names: [String], sessionIDs: [String]) {
        let store = WKWebsiteDataStore.default()
            .httpCookieStore
        let cookies = await allCookies(of: store)
            .filter { $0.domain.hasSuffix("qishui.com") }
        return (
            names: Set(cookies.map { $0.name }).sorted(),
            sessionIDs: cookies
                .filter { $0.name == "sessionid" }
                .map { $0.value })
    }

    static func fetchCollection(
        cookies: [(name: String, value: String)]?,
        target: URL
    ) async -> QishuiWebFetchOutcome {
        // v104：发射前先清仓（删 qishui.com 域下受管
        // 五名旧值防遮蔽，见 purgeManagedCookies），
        // 再逐枚写入本源的 cookie 集（.qishui.com /
        // path / / secure / +7 天，同 v103 单枚口径
        // 扩到整集）；整集一枚都构造不出按 v103 的
        // cookie 构造失败口径回 failure。
        // v105：cookies 为 nil = 源·仓——完全不删不
        // 写，仓保持进轮转时的原样，凭仓内既有
        // cookie 发射（下方清仓 / 写入整段跳过）。
        // v112：清仓 / 写入仍在本函数（store 取
        // default 单例，与宿主 WebView 同一仓）；建
        // WebView + 加载 + 页内 fetch 抽到
        // fetchViaLoadedPage 与裸发共用，行为等价。
        if let cookies {
            let cookieStore = WKWebsiteDataStore.default()
                .httpCookieStore
            await Self.purgeManagedCookies(from: cookieStore)
            let httpCookies = cookies.compactMap {
                pair -> HTTPCookie? in
                HTTPCookie(properties: [
                    .domain: ".qishui.com",
                    .path: "/",
                    .name: pair.name,
                    .value: pair.value,
                    .secure: "TRUE",
                    .expires: Date(
                        timeIntervalSinceNow: 7 * 24 * 3600),
                ])
            }
            guard !httpCookies.isEmpty else {
                return .failure("err:cookie 构造失败")
            }
            for httpCookie in httpCookies {
                await withCheckedContinuation { (
                    continuation: CheckedContinuation<Void, Never>
                ) in
                    cookieStore.setCookie(httpCookie) {
                        continuation.resume()
                    }
                }
            }
        }
        return await fetchViaLoadedPage(target: target)
    }

    /// v112：裸发——Mineradio 收藏口径是请求头只有
    /// `sessionid=<value>;` 一枚（取证报告 §4 #1：
    /// 整罐触发风控 / 接口错误）。WebKit fetch 按仓
    /// 自动附 cookie，做不到「只带一枚」除非仓里就
    /// 只剩一枚：故五步——① 快照 default store 里
    /// qishui.com / douyin.com 两系全部 cookie；
    /// ② 逐枚删净；③ 只写一枚 sessionid（.qishui.
    /// com / path / / secure / +7 天，与既有写入同
    /// 构造口径）；④ 经 fetchViaLoadedPage 发射；
    /// ⑤ 恢复快照。④ 全程回 outcome 不抛错、与 ⑤
    /// 之间无其他抛错点，故成功 / 失败 / 回包异常
    /// 所有出口必达 ⑤：先清两系现存（临时那枚与发
    /// 射期间页面新种的一并清），再逐枚写回——以
    /// HTTPCookie(properties:) 按原 properties 重
    /// 建（domain / path / expires / secure 逐项带
    /// 回），重建失败回落写回原 cookie 对象。
    static func fetchCollectionBare(
        sessionID: String, target: URL
    ) async -> QishuiWebFetchOutcome {
        let store = WKWebsiteDataStore.default()
            .httpCookieStore
        func twoDomainCookies(
            _ cookies: [HTTPCookie]
        ) -> [HTTPCookie] {
            cookies.filter {
                $0.domain.hasSuffix("qishui.com")
                    || $0.domain.hasSuffix("douyin.com")
            }
        }
        // ① 快照。
        let snapshot = twoDomainCookies(
            await allCookies(of: store))
        // ② 清仓。
        for cookie in snapshot {
            await deleteCookie(cookie, from: store)
        }
        // ③ 只写一枚。
        if let single = HTTPCookie(properties: [
            .domain: ".qishui.com",
            .path: "/",
            .name: "sessionid",
            .value: sessionID,
            .secure: "TRUE",
            .expires: Date(
                timeIntervalSinceNow: 7 * 24 * 3600),
        ]) {
            await setCookie(single, in: store)
        }
        // ④ 发射。
        let outcome = await fetchViaLoadedPage(
            target: target)
        // ⑤ 恢复快照（所有出口必达，见函数头注）。
        for cookie in twoDomainCookies(
            await allCookies(of: store)) {
            await deleteCookie(cookie, from: store)
        }
        for cookie in snapshot {
            let rebuilt = cookie.properties.flatMap {
                HTTPCookie(properties: $0)
            }
            await setCookie(rebuilt ?? cookie, in: store)
        }
        return outcome
    }

    /// v112：宿主发射体（fetchCollection 与裸发共
    /// 用，v112 前为 fetchCollection 函数体后半段，
    /// 逐字抽出行为等价）——新建宿主 WebView（用完
    /// defer 释放）、挂 key window、加载官方网页
    /// 源、页内 fetch 一发，回 (HTTP 状态, 回包原
    /// 文) 或 failure。本函数不碰 cookie 仓：写什么
    /// 由两个入口各自在调用前备好。
    private static func fetchViaLoadedPage(
        target: URL
    ) async -> QishuiWebFetchOutcome {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(
            frame: .zero, configuration: configuration)
        let waiter = QishuiWebLoadWaiter()
        webView.navigationDelegate = waiter
        // 挂当前 key window（隐藏）避免离屏 WebView
        // 被系统挂起；拿不到 window 时裸跑兜底。
        webView.isHidden = true
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        window?.addSubview(webView)
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.removeFromSuperview()
        }
        // 加载官方网页源，等主帧完成（上限 15 秒，
        // 超时 / 失败都继续发射，只等不等死）。
        await withCheckedContinuation { (
            continuation: CheckedContinuation<Void, Never>
        ) in
            waiter.arm(continuation)
            if let pageURL = URL(
                string: "https://music.douyin.com/") {
                webView.load(URLRequest(url: pageURL))
            } else {
                waiter.fire()
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: 15_000_000_000)
                waiter.fire()
            }
        }
        // 页内 fetch：URL 经 arguments 传入（零拼接、
        // 零转义面）；20 秒看门狗与 JS 完成竞速。
        return await withCheckedContinuation { (
            continuation: CheckedContinuation<
                QishuiWebFetchOutcome, Never>
        ) in
            let gate = QishuiWebResumeGate(continuation)
            Task {
                try? await Task.sleep(
                    nanoseconds: 20_000_000_000)
                gate.resume(.failure("err:web 通道 fetch 超时"))
            }
            webView.callAsyncJavaScript(
                "const response = await fetch(target, "
                    + "{credentials: 'include', headers: "
                    + "{'Accept': 'application/json,"
                    + "text/plain,*/*'}});\n"
                    + "const body = await response.text();\n"
                    + "return {status: response.status, "
                    + "body: body};",
                arguments: ["target": target.absoluteString],
                in: nil,
                in: .page
            ) { result in
                switch result {
                case .success(let value):
                    guard let dict = value as? [String: Any],
                          let body = dict["body"] as? String
                    else {
                        gate.resume(
                            .failure("err:web 通道回包形状异常"))
                        return
                    }
                    let status = (dict["status"] as? NSNumber)?
                        .intValue ?? 0
                    gate.resume(
                        .reply(status: status, body: body))
                case .failure(let error):
                    gate.resume(
                        .failure("err:" + error.localizedDescription))
                }
            }
        }
    }
}
