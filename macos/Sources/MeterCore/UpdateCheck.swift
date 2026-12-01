import Foundation

// Checks the public GitHub repository for a newer release of the app. Contacts only github.com with a
// generic User-Agent (never the user's name or email); the repository is public, so no token is needed.
// Off nothing personal leaves the Mac. The panel offers to download the release DMG and open it.

/// A GitHub release newer than the running app.
public struct ReleaseInfo: Equatable, Sendable {
    public let version: String   // "0.3.0" (tag without the leading "v")
    public let tag: String       // "v0.3.0"
    public let notes: String     // release body
    public let dmgURL: URL        // the .dmg asset to download
    public let pageURL: URL       // the release page on github.com

    public init(version: String, tag: String, notes: String, dmgURL: URL, pageURL: URL) {
        self.version = version
        self.tag = tag
        self.notes = notes
        self.dmgURL = dmgURL
        self.pageURL = pageURL
    }
}

public enum UpdateError: Error, Equatable, Sendable {
    case network(String)
    case http(Int)
    case noRelease   // response had no usable release
    case noAsset     // release has no .dmg to install
}

public enum UpdateCheck {
    public static let repo = "mavrizio/claude-meter"
    static var latestURL: URL { URL(string: "https://api.github.com/repos/\(repo)/releases/latest")! }

    /// The latest release, but only when it is newer than `current` (e.g. MeterVersion.marketing).
    public static func latestIfNewer(than current: String, session: URLSession = .shared) async throws -> ReleaseInfo? {
        let info = try await fetchLatest(session: session)
        return isNewer(info.version, than: current) ? info : nil
    }

    public static func fetchLatest(session: URLSession = .shared) async throws -> ReleaseInfo {
        var req = URLRequest(url: latestURL, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("claude-meter/\(MeterVersion.marketing)", forHTTPHeaderField: "User-Agent")

        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: req) } catch {
            throw UpdateError.network(error.localizedDescription)
        }
        guard let http = resp as? HTTPURLResponse else { throw UpdateError.noRelease }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }
        return try parseRelease(data)
    }

    /// Parses GitHub's "latest release" JSON (drafts and pre-releases are already excluded by the API).
    static func parseRelease(_ data: Data) throws -> ReleaseInfo {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String, !tag.isEmpty else { throw UpdateError.noRelease }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let notes = obj["body"] as? String ?? ""
        let page = (obj["html_url"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "https://github.com/\(repo)/releases")!
        let assets = obj["assets"] as? [[String: Any]] ?? []
        guard let dmg = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true }),
              let dmgStr = dmg["browser_download_url"] as? String,
              let dmgURL = URL(string: dmgStr) else { throw UpdateError.noAsset }
        return ReleaseInfo(version: version, tag: tag, notes: notes, dmgURL: dmgURL, pageURL: page)
    }

    /// Numeric "a.b.c" comparison; true when `lhs` is a later version than `rhs`.
    public static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        let a = parts(lhs), b = parts(rhs)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func parts(_ s: String) -> [Int] {
        let core = s.hasPrefix("v") ? String(s.dropFirst()) : s
        return core.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
}
