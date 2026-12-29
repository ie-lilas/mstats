import CryptoKit
import Foundation
import Security

@objc(FanService) protocol FanService {
    func inspect(_ id: Int, reply: @escaping (Int, Int, Int, Int, Int) -> Void)
    @objc(applyFan:rpm:deadline:reply:)
    func apply(_ id: Int, rpm: Int, deadline: UInt64, reply: @escaping (Int, Int) -> Void)
    func revise(_ id: Int, rpm: Int, deadline: UInt64)
}

// The helper returns the matching FanResult from the Rust controller.
enum FanResult: Int {
    case applied, invalid, unavailable, modeRejected, targetRejected, restoreFailed, expired, inUse, previousKept
}

enum FanServiceIdentity {
    static let app = "io.github.ie-lilas.mstats"
    static let helper = app + ".FanHelper"
    static let automatic = -1

    // macOS code requirements use the SHA-1 fingerprint of the leaf certificate.
    static func requirement(for identifier: String) -> String? {
        var code: SecCode?
        var binary: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &binary) == errSecSuccess, let binary,
              SecCodeCopySigningInformation(binary, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        let fingerprint = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02x", $0) }.joined()
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(fingerprint)\""
    }
}
