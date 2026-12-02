import Foundation
import Security

nonisolated enum CloudError: LocalizedError {
    case notSignedIn, badLogin, http(Int, String), badResponse(String)
    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Sign in to NASA Earthdata (gear menu) to read AVIRIS data"
        case .badLogin: return "Earthdata rejected the login (check username/password, or create a new token)"
        case .http(let c, let what): return "HTTP \(c) from \(what)"
        case .badResponse(let s): return s
        }
    }
}

/// Earthdata Login bearer token (stored in the Keychain) + resolution of protected DAAC URLs to signed
/// CloudFront/S3 URLs. The DAAC answers a request carrying the token with a 303 to a signed URL valid ~1 hour;
/// range requests then go straight to that URL without any auth header.
actor Earthdata {
    static let shared = Earthdata()

    nonisolated let session: URLSession
    private var token: String? = Keychain.get("earthdata-token")
    private var signed: [URL: (url: URL, expires: Date)] = [:]
    private var resolving: [URL: Task<URL, Error>] = [:]

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg)
    }

    var hasToken: Bool { token != nil }

    func setToken(_ t: String?) {
        let t = t?.trimmingCharacters(in: .whitespacesAndNewlines)
        token = (t?.isEmpty ?? true) ? nil : t
        if let token { Keychain.set("earthdata-token", token) } else { Keychain.delete("earthdata-token") }
        signed.removeAll()
    }

    /// Exchanges a username/password for a (long-lived) bearer token. The password is not stored.
    func signIn(user: String, password: String) async throws {
        var req = URLRequest(url: URL(string: "https://urs.earthdata.nasa.gov/api/users/find_or_create_token")!)
        req.httpMethod = "POST"
        req.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        let (d, r) = try await session.data(for: req)
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw CloudError.badLogin }
        guard code == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = j["access_token"] as? String else { throw CloudError.http(code, "Earthdata Login") }
        setToken(t)
    }

    /// Signed URL for a protected data URL (cached until shortly before it expires).
    func signedURL(_ url: URL, refresh: Bool = false) async throws -> URL {
        if !refresh, let s = signed[url], s.expires.timeIntervalSinceNow > 120 { return s.url }
        if let t = resolving[url] { return try await t.value }
        guard let token else { throw CloudError.notSignedIn }
        let t = Task { try await Self.resolve(url, token: token, session: session) }
        resolving[url] = t
        defer { resolving[url] = nil }
        let u = try await t.value
        let exp = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "Expires" || $0.name == "X-Amz-Expires" }?.value.flatMap(Double.init)
        // CloudFront gives an absolute epoch, S3 a lifetime in seconds.
        let expires = exp.map { $0 > 1e9 ? Date(timeIntervalSince1970: $0) : Date().addingTimeInterval($0) }
            ?? Date().addingTimeInterval(45 * 60)
        signed[url] = (u, expires)
        return u
    }

    private static func resolve(_ url: URL, token: String, session: URLSession) async throws -> URL {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (_, r) = try await session.data(for: req, delegate: NoRedirect.shared)
        guard let h = r as? HTTPURLResponse else { throw CloudError.badResponse("no HTTP response") }
        switch h.statusCode {
        case 301, 302, 303, 307, 308:
            guard let loc = h.value(forHTTPHeaderField: "Location"), let u = URL(string: loc, relativeTo: url) else {
                throw CloudError.badResponse("redirect without Location")
            }
            if u.host?.contains("urs.earthdata.nasa.gov") == true { throw CloudError.badLogin }  // token not accepted
            return u.absoluteURL
        case 200, 206: return url
        case 401, 403: throw CloudError.badLogin
        default: throw CloudError.http(h.statusCode, url.host ?? "DAAC")
        }
    }
}

private nonisolated final class NoRedirect: NSObject, URLSessionTaskDelegate {
    static let shared = NoRedirect()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A protected file in an Earthdata cloud bucket, read with HTTP range requests.
nonisolated struct RemoteFile: ByteSource {
    let url: URL

    func read(_ offset: UInt64, _ length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        for attempt in 0..<3 {
            let u = try await Earthdata.shared.signedURL(url, refresh: attempt > 0)
            var req = URLRequest(url: u)
            req.setValue("bytes=\(offset)-\(offset + UInt64(length) - 1)", forHTTPHeaderField: "Range")
            let (d, r) = try await Earthdata.shared.session.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            if code == 206 { return d }
            if code == 200 {      // server ignored the range
                guard d.count >= Int(offset) + length else { break }
                return d.subdata(in: Int(offset)..<Int(offset) + length)
            }
            if code == 403 || code == 401 || code >= 500 { continue }   // expired signature / transient: re-sign & retry
            throw CloudError.http(code, url.lastPathComponent)
        }
        throw CloudError.http(0, url.lastPathComponent)
    }
}

nonisolated enum Keychain {
    private static func query(_ k: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Handheld_IS", kSecAttrAccount as String: k]
    }
    static func get(_ k: String) -> String? {
        var q = query(k)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ k: String, _ v: String) {
        delete(k)
        var q = query(k)
        q[kSecValueData as String] = Data(v.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
    static func delete(_ k: String) { SecItemDelete(query(k) as CFDictionary) }
}
