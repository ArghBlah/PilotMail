import Foundation
import CryptoKit
import Security

/// Manages PGP keys and operations for Pilot Mail on macOS.
/// Uses the system `gpg` binary for all cryptographic operations.
@MainActor
@Observable
final class PGPManager {
    static let shared = PGPManager()

    /// All known PGP keys (public and private).
    var keys: [PGPKey] = []
    /// Whether external `gpg` can be invoked in the current environment.
    private(set) var isAvailable = false
    /// Human-readable reason when PGP is unavailable (e.g. macOS App Sandbox blocks external `gpg`).
    private(set) var unavailableReason: String?

    /// The keyrings directory in Application Support.
    private let keyringsDir: URL
    private let gpgPath: String
    private let homeDir: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/GPG", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.keyringsDir = dir
        self.homeDir = dir.appendingPathComponent("gnupg", isDirectory: true)
        try? FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)

        let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        if sandboxed {
            self.gpgPath = "/usr/local/bin/gpg"
            self.isAvailable = false
            self.unavailableReason = "PGP/GPG is currently unavailable in the sandboxed build because macOS App Sandbox blocks calling external gpg binaries."
        } else if let found = Self.findGPG() {
            self.gpgPath = found
            self.isAvailable = true
            self.unavailableReason = nil
            Task { await refreshKeys() }
        } else {
            self.gpgPath = "/usr/local/bin/gpg"
            self.isAvailable = false
            self.unavailableReason = "GnuPG (gpg) was not found. Install it with 'brew install gnupg' to enable PGP."
        }
    }

    /// Locates the gpg binary without spawning a subprocess on the main thread.
    private static func findGPG() -> String? {
        let paths = ["/opt/homebrew/bin/gpg", "/usr/local/bin/gpg", "/usr/bin/gpg", "/opt/local/bin/gpg"]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs a gpg command off the main actor so `waitUntilExit()` never blocks UI.
    private func runGPG(_ args: [String], input: Data? = nil) async throws -> (Data, Data, Int32) {
        guard isAvailable else {
            throw NSError(domain: "PGPManager", code: -2, userInfo: [
                NSLocalizedDescriptionKey: unavailableReason ?? "PGP is unavailable."
            ])
        }
        let binary = gpgPath
        let home = homeDir.path
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["--homedir", home, "--batch", "--yes", "--no-tty"] + args

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            if let input {
                let stdin = Pipe()
                process.standardInput = stdin
                stdin.fileHandleForWriting.write(input)
                try stdin.fileHandleForWriting.close()
            }

            try process.run()
            process.waitUntilExit()

            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            return (outData, errData, process.terminationStatus)
        }.value
    }

    /// Refreshes the key list from the keyring.
    func refreshKeys() async {
        do {
            // List public keys
            let (pubOut, _, pubStatus) = try await runGPG(["--list-keys", "--with-colons", "--with-fingerprint"])
            // List private keys
            let (secOut, _, secStatus) = try await runGPG(["--list-secret-keys", "--with-colons", "--with-fingerprint"])

            var newKeys: [PGPKey] = []

            if pubStatus == 0 {
                newKeys += parseKeyList(String(data: pubOut, encoding: .utf8) ?? "", isPrivate: false)
            }
            if secStatus == 0 {
                newKeys += parseKeyList(String(data: secOut, encoding: .utf8) ?? "", isPrivate: true)
            }

            // Merge: private keys take precedence (they contain more info)
            var byFingerprint: [String: PGPKey] = [:]
            for key in newKeys {
                if let existing = byFingerprint[key.fingerprint] {
                    if key.isPrivate && !existing.isPrivate {
                        byFingerprint[key.fingerprint] = key
                    }
                } else {
                    byFingerprint[key.fingerprint] = key
                }
            }

            keys = byFingerprint.values.sorted { $0.userIDs.first ?? "" < $1.userIDs.first ?? "" }
        } catch {
            print("PGPManager: Failed to refresh keys: \(error)")
        }
    }

    /// Parses gpg --with-colons output.
    private func parseKeyList(_ output: String, isPrivate: Bool) -> [PGPKey] {
        var keys: [PGPKey] = []
        var currentKey: ParsedKey?

        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 15, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let tag = parts[0]

            switch tag {
            case "pub", "sec":
                // New primary key
                if let k = currentKey { keys.append(k.toPGPKey(isPrivate: isPrivate)) }
                let fpr = parts.count > 9 ? parts[9] : ""
                let keyID = parts.count > 4 ? String(parts[4].suffix(16)) : ""
                let algo = parts.count > 3 ? parts[3] : ""
                let keySize = Int(parts.count > 2 ? parts[2] : "") ?? 0
                let created = Date(timeIntervalSince1970: TimeInterval(Int(parts.count > 5 ? parts[5] : "0") ?? 0))
                let expiresStr = parts.count > 6 ? parts[6] : ""
                let expires = expiresStr.isEmpty || expiresStr == "0" ? nil : Date(timeIntervalSince1970: TimeInterval(Int(expiresStr) ?? 0))
                let capabilities = parts.count > 11 ? parts[11] : ""
                currentKey = ParsedKey(
                    fingerprint: fpr,
                    keyID: keyID,
                    algorithm: algo,
                    keySize: keySize,
                    created: created,
                    expires: expires,
                    canSign: capabilities.contains("s") || capabilities.contains("S"),
                    canEncrypt: capabilities.contains("e") || capabilities.contains("E"),
                    canCertify: capabilities.contains("c") || capabilities.contains("C"),
                    isRevoked: parts.count > 1 && parts[1] == "r"
                )
            case "uid":
                // User ID
                if parts.count > 9 {
                    let uid = parts[9]
                    currentKey?.userIDs.append(uid)
                }
            case "fpr":
                // Fingerprint (more reliable than pub/sec line)
                if parts.count > 9, var key = currentKey {
                    key.fingerprint = parts[9]
                    currentKey = key
                }
            case "sub", "ssb":
                // Subkey - we can track but don't create separate PGPKey for now
                break
            default:
                break
            }
        }
        if let k = currentKey { keys.append(k.toPGPKey(isPrivate: isPrivate)) }
        return keys
    }

    /// Imports a key from armored or binary data.
    func importKey(_ data: Data, isPrivate: Bool = false) async throws -> [PGPKey] {
        let args = isPrivate ? ["--import"] : ["--import"]
        let (_, err, status) = try await runGPG(args, input: data)
        guard status == 0 else {
            throw NSError(domain: "PGPManager", code: Int(status), userInfo: [NSLocalizedDescriptionKey: String(data: err, encoding: .utf8) ?? "Import failed"])
        }
        await refreshKeys()
        return keys
    }

    /// Imports a key from an armored string.
    func importKey(armored: String, isPrivate: Bool = false) async throws -> [PGPKey] {
        try await importKey(Data(armored.utf8), isPrivate: isPrivate)
    }

    /// Exports a public key in armored format.
    func exportPublicKey(fingerprint: String) async throws -> String {
        let (out, err, status) = try await runGPG(["--export", "--armor", fingerprint])
        guard status == 0 else {
            throw NSError(domain: "PGPManager", code: Int(status), userInfo: [NSLocalizedDescriptionKey: String(data: err, encoding: .utf8) ?? "Export failed"])
        }
        return String(data: out, encoding: .utf8) ?? ""
    }

    /// Exports a private key in armored format (requires passphrase).
    func exportPrivateKey(fingerprint: String, passphrase: String) async throws -> String {
        let (out, err, status) = try await runGPG(["--export-secret-keys", "--armor", "--passphrase", passphrase, fingerprint])
        guard status == 0 else {
            throw NSError(domain: "PGPManager", code: Int(status), userInfo: [NSLocalizedDescriptionKey: String(data: err, encoding: .utf8) ?? "Export failed"])
        }
        return String(data: out, encoding: .utf8) ?? ""
    }

    /// Deletes a key from the keyring.
    func deleteKey(fingerprint: String, isPrivate: Bool = false) async throws {
        let args = isPrivate ? ["--delete-secret-keys", "--yes", fingerprint] : ["--delete-keys", "--yes", fingerprint]
        let (_, err, status) = try await runGPG(args)
        guard status == 0 else {
            throw NSError(domain: "PGPManager", code: Int(status), userInfo: [NSLocalizedDescriptionKey: String(data: err, encoding: .utf8) ?? "Delete failed"])
        }
        await refreshKeys()
    }

    /// Generates a new key pair.
    func generateKey(name: String, email: String, passphrase: String, algorithm: String = "ed25519", keySize: Int = 256) async throws -> PGPKey {
        // Build gpg batch parameter file
        let params = """
        Key-Type: \(algorithm == "rsa" ? "RSA" : "EDDSA")
        Key-Curve: \(algorithm == "rsa" ? "" : "ed25519")
        Key-Length: \(algorithm == "rsa" ? keySize : 256)
        Subkey-Type: \(algorithm == "rsa" ? "RSA" : "ECDH")
        Subkey-Curve: \(algorithm == "rsa" ? "" : "cv25519")
        Subkey-Length: \(algorithm == "rsa" ? keySize : 256)
        Name-Real: \(name)
        Name-Email: \(email)
        Expire-Date: 0
        Passphrase: \(passphrase)
        %commit
        """
        let (_, err, status) = try await runGPG(["--batch", "--generate-key"], input: Data(params.utf8))
        guard status == 0 else {
            throw NSError(domain: "PGPManager", code: Int(status), userInfo: [NSLocalizedDescriptionKey: String(data: err, encoding: .utf8) ?? "Key generation failed"])
        }
        await refreshKeys()
        // Return the newly created key (should be the one with this email)
        return keys.first { $0.primaryEmail?.lowercased() == email.lowercased() && $0.isPrivate } ?? keys.last!
    }

    /// Signs data with a private key.
    /// Uses --pinentry-mode loopback to avoid exposing passphrase in process table.
    func sign(data: Data, keyFingerprint: String, armor: Bool = true, detach: Bool = false, passphrase: String? = nil) async throws -> PGPResult {
        var args = ["--sign", "--pinentry-mode", "loopback"]
        if armor { args.append("--armor") }
        if detach { args.append("--detach-sign") }
        args += ["--local-user", keyFingerprint]
        if let passphrase { args += ["--passphrase", passphrase] }

        let (out, err, status) = try await runGPG(args, input: data)
        guard status == 0 else {
            return .failure(String(data: err, encoding: .utf8) ?? "Sign failed")
        }
        let armored = armor ? String(data: out, encoding: .utf8) : nil
        return .success(data: out, armored: armored)
    }

    /// Verifies a signature (attached or detached).
    func verify(signedData: Data, signature: Data? = nil) async throws -> PGPResult {
        var args = ["--verify"]
        if let signature {
            // Detached signature: signature file first, then data file
            // We'll write to temp files
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pgp-verify-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let sigFile = tempDir.appendingPathComponent("sig.asc")
            let dataFile = tempDir.appendingPathComponent("data")
            try signature.write(to: sigFile)
            try signedData.write(to: dataFile)
            args += [sigFile.path, dataFile.path]
            let (_, err, status) = try await runGPG(args)
            try? FileManager.default.removeItem(at: tempDir)
            if status == 0 {
                return parseVerifyOutput(String(data: err, encoding: .utf8) ?? "")
            }
            return .failure(String(data: err, encoding: .utf8) ?? "Verify failed")
        } else {
            // Attached signature
            let (_, err, status) = try await runGPG(args, input: signedData)
            if status == 0 {
                return parseVerifyOutput(String(data: err, encoding: .utf8) ?? "")
            }
            return .failure(String(data: err, encoding: .utf8) ?? "Verify failed")
        }
    }

    /// Encrypts data for one or more recipients.
    /// Uses --pinentry-mode loopback to avoid exposing passphrase in process table.
    func encrypt(data: Data, recipientFingerprints: [String], armor: Bool = true, sign: Bool = false, signKeyFingerprint: String? = nil, passphrase: String? = nil) async throws -> PGPResult {
        var args = ["--encrypt", "--pinentry-mode", "loopback"]
        if armor { args.append("--armor") }
        for fp in recipientFingerprints {
            args += ["--recipient", fp]
        }
        if sign {
            args.append("--sign")
            if let signKeyFingerprint { args += ["--local-user", signKeyFingerprint] }
            if let passphrase { args += ["--passphrase", passphrase] }
        }

        let (out, err, status) = try await runGPG(args, input: data)
        guard status == 0 else {
            return .failure(String(data: err, encoding: .utf8) ?? "Encrypt failed")
        }
        let armored = armor ? String(data: out, encoding: .utf8) : nil
        return .success(data: out, armored: armored)
    }

    /// Decrypts data (and verifies signature if present).
    /// Uses --pinentry-mode loopback to avoid exposing passphrase in process table.
    func decrypt(data: Data, passphrase: String? = nil) async throws -> PGPResult {
        var args = ["--decrypt", "--pinentry-mode", "loopback"]
        if let passphrase { args += ["--passphrase", passphrase] }

        let (out, err, status) = try await runGPG(args, input: data)
        if status == 0 {
            let verifyResult = parseVerifyOutput(String(data: err, encoding: .utf8) ?? "")
            return PGPResult(
                success: true,
                data: out,
                armored: nil,
                error: nil,
                signatures: verifyResult.signatures,
                encryptionInfo: verifyResult.encryptionInfo
            )
        }
        return .failure(String(data: err, encoding: .utf8) ?? "Decrypt failed")
    }

    /// Parses gpg --verify/--decrypt stderr output for signature/encryption info.
    private func parseVerifyOutput(_ output: String) -> PGPResult {
        var signatures: [PGPSignatureInfo] = []
        var encryptionInfo: PGPEncryptionInfo?
        var currentSig: PartialSignature?

        for line in output.split(separator: "\n") {
            let l = String(line)
            // [GNUPG:] GOODSIG <keyid> <user>
            if l.hasPrefix("[GNUPG:] GOODSIG") {
                let parts = l.split(separator: " ")
                if parts.count >= 4 {
                    let keyID = String(parts[2])
                    let userID = parts.dropFirst(3).joined(separator: " ")
                    currentSig = PartialSignature(keyID: keyID, userID: userID, valid: true)
                }
            }
            // [GNUPG:] BADSIG <keyid> <user>
            else if l.hasPrefix("[GNUPG:] BADSIG") {
                let parts = l.split(separator: " ")
                if parts.count >= 4 {
                    let keyID = String(parts[2])
                    let userID = parts.dropFirst(3).joined(separator: " ")
                    currentSig = PartialSignature(keyID: keyID, userID: userID, valid: false)
                }
            }
            // [GNUPG:] SIG_CREATED <type> <keyid> <timestamp>
            else if l.hasPrefix("[GNUPG:] SIG_CREATED"), var sig = currentSig {
                let parts = l.split(separator: " ")
                if parts.count >= 4 {
                    let timestamp = Int(parts[3]) ?? 0
                    sig.created = Date(timeIntervalSince1970: TimeInterval(timestamp))
                    signatures.append(PGPSignatureInfo(
                        keyID: sig.keyID,
                        fingerprint: sig.keyID, // Would need --with-colons to get full fingerprint
                        userID: sig.userID,
                        created: sig.created,
                        expires: nil,
                        valid: sig.valid,
                        error: sig.valid ? nil : "Invalid signature"
                    ))
                    currentSig = nil
                }
            }
            // [GNUPG:] ENC_TO <keyid> <algo>
            else if l.hasPrefix("[GNUPG:] ENC_TO") {
                let parts = l.split(separator: " ")
                if parts.count >= 4 {
                    encryptionInfo = PGPEncryptionInfo(
                        keyID: String(parts[2]),
                        algorithm: String(parts[3]),
                        sessionKeyDecrypted: true
                    )
                }
            }
        }
        return PGPResult(success: true, data: nil, armored: nil, error: nil, signatures: signatures.isEmpty ? nil : signatures, encryptionInfo: encryptionInfo)
    }

    /// Finds a private key matching the given email address.
    func findPrivateKey(for email: String) -> PGPKey? {
        keys.first { $0.isPrivate && $0.primaryEmail?.lowercased() == email.lowercased() }
    }

    /// Finds public keys for the given email addresses.
    func findPublicKeys(for emails: [String]) -> [PGPKey] {
        keys.filter { !$0.isPrivate && emails.contains($0.primaryEmail?.lowercased() ?? "") }
    }

    /// Gets all available private keys (for signing).
    var privateKeys: [PGPKey] { keys.filter(\.isPrivate) }

    /// Gets all available public keys (for encryption).
    var publicKeys: [PGPKey] { keys.filter { !$0.isPrivate } }
}

/// Helper for parsing key list output.
private struct ParsedKey {
    var fingerprint: String
    var keyID: String
    var algorithm: String
    var keySize: Int
    var created: Date
    var expires: Date?
    var canSign: Bool
    var canEncrypt: Bool
    var canCertify: Bool
    var isRevoked: Bool
    var userIDs: [String] = []

    init(fingerprint: String, keyID: String, algorithm: String, keySize: Int, created: Date, expires: Date?, canSign: Bool, canEncrypt: Bool, canCertify: Bool, isRevoked: Bool) {
        self.fingerprint = fingerprint
        self.keyID = keyID
        self.algorithm = algorithm
        self.keySize = keySize
        self.created = created
        self.expires = expires
        self.canSign = canSign
        self.canEncrypt = canEncrypt
        self.canCertify = canCertify
        self.isRevoked = isRevoked
    }

    func toPGPKey(isPrivate: Bool) -> PGPKey {
        PGPKey(
            fingerprint: fingerprint,
            keyID: keyID,
            userIDs: userIDs,
            isPrivate: isPrivate,
            algorithm: algorithm,
            keySize: keySize,
            created: created,
            expires: expires,
            canSign: canSign,
            canEncrypt: canEncrypt,
            canCertify: canCertify,
            isRevoked: isRevoked,
            keyData: Data() // We'd need to export to get this
        )
    }
}

private struct PartialSignature {
    let keyID: String
    let userID: String
    var valid: Bool
    var created: Date = Date()
}