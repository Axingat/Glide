import Foundation

// MARK: - 版本

/// 数字逐段比较的版本号；同数字段时预发布低于正式版。
struct SemanticVersion: Equatable, Comparable, CustomStringConvertible {
    let numbers: [Int]
    let prerelease: [String]?

    init?(raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.first == "v" || text.first == "V" {
            text.removeFirst()
        }
        guard !text.isEmpty else { return nil }
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }

        var prerelease: [String]?
        if let dash = text.firstIndex(of: "-") {
            let suffix = String(text[text.index(after: dash)...])
            text = String(text[..<dash])
            guard !suffix.isEmpty else { return nil }
            let parts = suffix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            prerelease = parts
        }

        let segments = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return nil }
        var numbers: [Int] = []
        for segment in segments {
            guard !segment.isEmpty,
                  segment.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  let number = Int(segment) else { return nil }
            numbers.append(number)
        }
        while numbers.count > 1, numbers.last == 0 {
            numbers.removeLast()
        }
        self.numbers = numbers
        self.prerelease = prerelease
    }

    var description: String {
        var text = numbers.map(String.init).joined(separator: ".")
        if let prerelease {
            text += "-" + prerelease.joined(separator: ".")
        }
        return text
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.numbers.count, rhs.numbers.count)
        for index in 0..<count {
            let left = index < lhs.numbers.count ? lhs.numbers[index] : 0
            let right = index < rhs.numbers.count ? rhs.numbers[index] : 0
            if left != right { return left < right }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (nil, _):
            return false
        case (_, nil):
            return true
        case let (left?, right?):
            return prereleaseLess(left, right)
        }
    }

    private static func prereleaseLess(_ lhs: [String], _ rhs: [String]) -> Bool {
        for (left, right) in zip(lhs, rhs) where left != right {
            let leftNumber = Int(left)
            let rightNumber = Int(right)
            switch (leftNumber, rightNumber) {
            case let (left?, right?):
                return left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return left < right
            }
        }
        return lhs.count < rhs.count
    }
}

enum AppVersion {
    /// 读取构建产物 Info.plist 的 CFBundleShortVersionString。
    static func current(bundle: Bundle = .main) -> String? {
        guard let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return nil
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

// MARK: - Release

struct ReleaseInfo: Equatable {
    let tagName: String
    let version: SemanticVersion
    let htmlURL: URL?
}

enum ReleaseParseError: Error, Equatable {
    case invalidJSON
    case missingTag
    case invalidTag(String)
}

extension ReleaseInfo {
    static func parse(_ data: Data) throws -> ReleaseInfo {
        struct Payload: Decodable {
            let tagName: String?
            let htmlURL: String?

            enum CodingKeys: String, CodingKey {
                case tagName = "tag_name"
                case htmlURL = "html_url"
            }
        }

        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw ReleaseParseError.invalidJSON
        }
        guard let tag = payload.tagName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty else {
            throw ReleaseParseError.missingTag
        }
        guard let version = SemanticVersion(raw: tag) else {
            throw ReleaseParseError.invalidTag(tag)
        }
        let fallback = URL(string: "https://github.com/Axingat/Glide/releases/tag/\(tag)")
        let url = payload.htmlURL.flatMap(URL.init(string:)) ?? fallback
        return ReleaseInfo(tagName: tag, version: version, htmlURL: url)
    }
}

// MARK: - 更新检查

enum UpdateOutcome: Equatable {
    case newer(ReleaseInfo)
    case upToDate
}

enum UpdateCheckError: Error, Equatable, LocalizedError {
    case network(String)
    case invalidResponse
    case badStatus(Int)
    case invalidRelease(String)

    var errorDescription: String? {
        switch self {
        case .network(let message):
            return "网络错误：\(message)"
        case .invalidResponse:
            return "服务器响应无效"
        case .badStatus(let code):
            if code == 403 || code == 429 {
                return "服务器返回 HTTP \(code)（可能被 GitHub 限流）"
            }
            return "服务器返回 HTTP \(code)"
        case .invalidRelease(let detail):
            return "release 数据无效：\(detail)"
        }
    }
}

final class UpdateChecker {
    static let endpoint = URL(string: "https://api.github.com/repos/Axingat/Glide/releases/latest")!

    private let session: URLSession
    private let endpoint: URL

    init(session: URLSession = .shared, endpoint: URL = UpdateChecker.endpoint) {
        self.session = session
        self.endpoint = endpoint
    }

    /// 结果固定回主线程。
    func check(currentVersion: SemanticVersion,
               completion: @escaping (Result<UpdateOutcome, UpdateCheckError>) -> Void) {
        var request = URLRequest(url: endpoint,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Glide-UpdateCheck", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { data, response, error in
            let result = UpdateChecker.evaluate(data: data,
                                                response: response,
                                                error: error,
                                                currentVersion: currentVersion)
            DispatchQueue.main.async {
                completion(result)
            }
        }.resume()
    }

    static func evaluate(data: Data?,
                         response: URLResponse?,
                         error: Error?,
                         currentVersion: SemanticVersion) -> Result<UpdateOutcome, UpdateCheckError> {
        if let error {
            return .failure(.network(error.localizedDescription))
        }
        guard let http = response as? HTTPURLResponse else {
            return .failure(.invalidResponse)
        }
        guard http.statusCode == 200 else {
            return .failure(.badStatus(http.statusCode))
        }
        guard let data else {
            return .failure(.invalidRelease("空响应"))
        }
        do {
            let release = try ReleaseInfo.parse(data)
            return .success(release.version > currentVersion ? .newer(release) : .upToDate)
        } catch ReleaseParseError.invalidJSON {
            return .failure(.invalidRelease("JSON 解析失败"))
        } catch ReleaseParseError.missingTag {
            return .failure(.invalidRelease("缺少 tag_name"))
        } catch ReleaseParseError.invalidTag(let tag) {
            return .failure(.invalidRelease("无法解析版本号 \(tag)"))
        } catch {
            return .failure(.invalidRelease(error.localizedDescription))
        }
    }
}

enum UpdateThrottle {
    static let interval: TimeInterval = 24 * 60 * 60

    static func shouldCheck(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        // 时钟回拨时不要永久卡死。
        if lastCheck > now { return true }
        return now.timeIntervalSince(lastCheck) >= interval
    }
}

final class UpdateCheckStore {
    static let lastCheckKey = "update.lastCheck"

    private let defaults: UserDefaults
    private let now: () -> Date

    convenience init() {
        let defaults = UserDefaults(suiteName: SettingsStore.newDomain) ?? .standard
        self.init(defaults: defaults)
    }

    init(defaults: UserDefaults, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    var lastCheck: Date? {
        defaults.object(forKey: Self.lastCheckKey) as? Date
    }

    func shouldCheck() -> Bool {
        UpdateThrottle.shouldCheck(lastCheck: lastCheck, now: now())
    }

    func recordCheck() {
        defaults.set(now(), forKey: Self.lastCheckKey)
    }
}
