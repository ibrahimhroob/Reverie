import Foundation
import Security

public enum AIProviderKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case claude, openAI
    public var id: String { rawValue }
    public var title: String { self == .claude ? "Claude" : "ChatGPT" }
    public var company: String { self == .claude ? "Anthropic" : "OpenAI" }
    public var keyPage: URL { URL(string: self == .claude ? "https://platform.claude.com/settings/keys" : "https://platform.openai.com/api-keys")! }
    var environmentKey: String { self == .claude ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY" }
    public var defaultModels: [String] {
        self == .claude ? ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5", "claude-fable-5-2"] : ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6-luna"]
    }
}

public enum Credential: Sendable {
    case apiKey(String)
    case bearer(String)
}

/// API keys live in the login keychain, never in project files or preferences.
public enum Credentials {
    private static func query(_ p: AIProviderKind) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "app.reverie.api-key", kSecAttrAccount: p.rawValue] }

    public static func storedKey(_ p: AIProviderKind) -> String? {
        var q = query(p); q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public static func store(_ key: String?, for p: AIProviderKind) throws {
        SecItemDelete(query(p) as CFDictionary)
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return }
        var q = query(p); q[kSecValueData] = Data(key.utf8)
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw ReverieError("The keychain refused the key: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")") }
    }

    /// Keychain first, then the environment, then (for Claude) a browser sign-in made with the `ant` command-line tool.
    public static func resolve(_ p: AIProviderKind) async -> Credential? {
        if let k = storedKey(p) { return .apiKey(k) }
        if let k = ProcessInfo.processInfo.environment[p.environmentKey], !k.isEmpty { return .apiKey(k) }
        return p == .claude ? await antToken().map(Credential.bearer) : nil
    }

    private static func antToken() async -> String? {
        let paths = ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/.local/bin/ant", NSHomeDirectory() + "/.ant/bin/ant"]
        guard let ant = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ant); p.arguments = ["auth", "print-credentials", "--access-token"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        return await withCheckedContinuation { c in
            p.terminationHandler = { p in
                let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                c.resume(returning: p.terminationStatus == 0 && !s.isEmpty ? s : nil)
            }
            do { try p.run() } catch { c.resume(returning: nil) }
        }
    }
}
