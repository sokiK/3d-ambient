//  UpdateChecker.swift
//  「アップデートを確認」ボタンを押したときだけ、GitHub Releases の最新版を問い合わせる。
//  自動では一切通信しない。送るのは GitHub API への通常の GET リクエストだけ。

import Foundation

enum UpdateChecker {
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/sokiK/3d-ambient/releases/latest")

    enum Result: Equatable {
        case upToDate(current: String)
        case available(version: String, page: URL)
    }

    enum CheckError: LocalizedError {
        case badResponse(Int)
        case badData

        var errorDescription: String? {
            switch self {
            case .badResponse(404): return "公開されているリリースが見つかりませんでした。"
            case .badResponse(let code): return "サーバーからエラーが返されました（\(code)）。"
            case .badData: return "最新版の情報を読み取れませんでした。"
            }
        }
    }

    private struct Release: Decodable {
        let tagName: String
        let htmlURL: URL

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }

    /// 現在のバージョン（CFBundleShortVersionString）
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static func check() async throws -> Result {
        guard let url = latestReleaseURL else { throw CheckError.badData }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw CheckError.badResponse(http.statusCode)
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { throw CheckError.badData }

        let current = currentVersion
        if isNewer(release.tagName, than: current) {
            return .available(version: normalized(release.tagName), page: release.htmlURL)
        }
        return .upToDate(current: current)
    }

    /// "v1.2.0" と "1.10" のような表記を数値で比べる（足りない桁は 0 とみなす）
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = components(candidate), b = components(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func normalized(_ version: String) -> String {
        version.hasPrefix("v") || version.hasPrefix("V") ? String(version.dropFirst()) : version
    }

    private static func components(_ version: String) -> [Int] {
        normalized(version)
            .split(separator: "-").first.map(String.init)?   // "1.2.0-beta" の後ろは無視
            .split(separator: ".")
            .map { Int($0) ?? 0 } ?? []
    }
}
