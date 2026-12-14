// Local TLS for itms-services. No online certificate service, shared key or custom trust override.
import Foundation
import CryptoKit
import Security
import SwiftASN1
import X509

enum OTAError: LocalizedError {
    case setup, deviceUnknown, keychain(OSStatus), listener, foreground, rejected, unconfirmed, lockdown, changedID, missingCache, wildcardUnavailable

    var errorDescription: String? {
        switch self {
        case .deviceUnknown: return "无法唯一确定本机 UDID。若设备已注册，请跳过注册，或在「安装与屏幕」填写本机 UDID。"
        case .setup: return "请先到 SideStore 设置 → 安装与屏幕，安装并完全信任本机 OTA 证书。"
        case .keychain(let status): return "无法读取本机 OTA 身份（钥匙串错误 \(status)）。"
        case .listener: return "无法启动本机 OTA 服务，请重试。"
        case .foreground: return "OTA 需要在前台逐个确认安装。请在「我的 App」里刷新，或改用配对／VPN 进行后台刷新。"
        case .rejected: return "系统未接受 OTA 请求，请检查安装限制或改用配对／VPN。"
        case .unconfirmed: return "安装已取消或未能确认完成。请检查主屏幕上的 App 和系统提示，再重试或改用配对／VPN。"
        case .lockdown: return "此操作需要设备配对。请在设置 → 安装与屏幕切换到配对／VPN，连接本地 VPN 并确认配对文件有效。"
        case .changedID: return "重签后的标识符与已安装 App 不同，已停止 OTA。请检查团队、证书和通配符描述文件。"
        case .missingCache: return "缺少重签所需的原始 App 缓存，请从原软件源或原 IPA 原地更新。"
        case .wildcardUnavailable: return "这个 App 使用通配符描述文件保留原 Bundle ID，但找不到可用的通配符描述文件（已过期、缺少私钥或不含本机）。请在 Settings → Advanced → Profiles Management 导入同团队的新通配符描述文件后再刷新。"
        }
    }
}

struct OTAIdentity: Codable, Sendable {
    let name: String
    let root: Data
    private let key: Data
    private let leaves: [Data]
    private let start: Date

    // Each leaf is valid for less than a year. Pre-issue overlapping replacements with
    // the same loopback-only SANs, then discard the issuer key forever.
    private static let interval = 350.0 * 86400
    private static let lifetime = 365.0 * 86400

    // iOS 27 appstored rejects itms-services manifests on 127.0.0.1 or localhost
    // ("The manifest URL isn't external", ASDErrorDomain 850). It accepts a public
    // name, so serve under names whose public DNS answer is 127.0.0.1. The first is
    // used; the others are already in the SANs so a later switch needs no re-trust.
    // A wrong DNS answer only fails TLS: no one else holds a leaf from this root.
    static let hostNames = ["127-0-0-1.sslip.io", "lvh.me", "localtest.me"]
    static var host: String {
        let chosen = UserDefaults.standard.string(forKey: "installation.ota.host") ?? ""
        return hostNames.contains(chosen) ? chosen : hostNames[0]
    }

    private static func generate() throws -> Self {
        let issuer = P256.Signing.PrivateKey()
        let server = P256.Signing.PrivateKey()
        let name = "SideStore OTA " + UUID().uuidString.prefix(8)
        let subject = try DistinguishedName { CommonName(name) }
        let start = Date().addingTimeInterval(-3600)
        let keyID = SubjectKeyIdentifier(hash: .init(issuer.publicKey))
        let root = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(issuer.publicKey),
            notValidBefore: start, notValidAfter: start.addingTimeInterval(5 * interval + lifetime),
            issuer: subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                keyID
            }, issuerPrivateKey: .init(issuer)
        )
        func encode(_ cert: Certificate) throws -> Data {
            var serializer = DER.Serializer()
            try serializer.serialize(cert)
            return Data(serializer.serializedBytes)
        }
        let leaves = try (0..<5).map { index -> Data in
            let from = start.addingTimeInterval(Double(index) * interval)
            let cert = try Certificate(
                version: .v3, serialNumber: .init(), publicKey: .init(server.publicKey),
                notValidBefore: from, notValidAfter: from.addingTimeInterval(lifetime),
                issuer: subject, subject: DistinguishedName { CommonName(hostNames[0]) },
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth])
                    SubjectAlternativeNames(hostNames.map { GeneralName.dnsName($0) }
                        + [.ipAddress(ASN1OctetString(contentBytes: [127, 0, 0, 1]))])
                    AuthorityKeyIdentifier(keyIdentifier: keyID.keyIdentifier)
                }, issuerPrivateKey: .init(issuer)
            )
            return try encode(cert)
        }
        return try Self(name: String(name), root: encode(root), key: server.x963Representation, leaves: leaves, start: start)
    }

    // Never put either the private key or a PKCS#12 file in Documents or iCloud.
    static func load(create: Bool = false) throws -> Self {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "SideStore.OTA.loopback",
            // v1 leaves only carried 127.0.0.1, which iOS 27 refuses for manifests.
            kSecAttrAccount as String: "identity-v2"
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            let stored = try PropertyListDecoder().decode(Self.self, from: data)
            if Date() < stored.start.addingTimeInterval(Double(stored.leaves.count - 1) * interval + lifetime) {
                return stored
            }
        } else if status != errSecItemNotFound {
            throw OTAError.keychain(status)
        }
        guard create else { throw OTAError.setup }
        let new = try generate()
        let attributes: [String: Any] = [
            kSecValueData as String: try PropertyListEncoder().encode(new),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let write = status == errSecItemNotFound
            ? SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
            : SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard write == errSecSuccess else { throw OTAError.keychain(write) }
        return new
    }

    func trustedIdentity() throws -> SecIdentity {
        let index = min(Int(Date().timeIntervalSince(start) / Self.interval), leaves.count - 1)
        var trust: SecTrust?
        guard leaves.indices.contains(index),
              let cert = SecCertificateCreateWithData(nil, leaves[index] as CFData),
              let ca = SecCertificateCreateWithData(nil, root as CFData),
              SecTrustCreateWithCertificates([cert, ca] as CFArray, SecPolicyCreateSSL(true, Self.host as CFString), &trust) == errSecSuccess,
              let trust, SecTrustEvaluateWithError(trust, nil) else { throw OTAError.setup }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        guard let privateKey = SecKeyCreateWithData(key as CFData, attributes as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, cert, privateKey) else { throw OTAError.setup }
        return identity
    }
}
