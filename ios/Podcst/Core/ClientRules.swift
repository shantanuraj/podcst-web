import Foundation

struct ClientRules: Decodable {
    struct Client: Decodable { let userAgent: String }
    struct Retry: Decodable {
        let initialSeconds: TimeInterval
        let maximumSeconds: TimeInterval
        let adviceLimitSeconds: TimeInterval

        func delay(failures: Int, advised: TimeInterval?) -> TimeInterval {
            min(adviceLimitSeconds, max(advised ?? 0, min(maximumSeconds, initialSeconds * pow(2, Double(min(failures, 32) - 1)))))
        }
    }
    struct Sync: Decodable { let foregroundTickSeconds: TimeInterval; let idleRefreshSeconds: TimeInterval; let retry: Retry }
    let client: Client
    let sync: Sync

    static let current: ClientRules = {
        guard let url = Bundle.main.url(forResource: "rules", withExtension: "json"),
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(ClientRules.self, from: data) else {
            preconditionFailure("Playback rules resource required")
        }
        return value
    }()

    static let userAgent = [("{version}", "CFBundleShortVersionString"), ("{build}", "CFBundleVersion")]
        .reduce(current.client.userAgent.replacingOccurrences(of: "{platform}", with: "iOS")) { agent, field in
            agent.replacingOccurrences(of: field.0, with: Bundle.main.object(forInfoDictionaryKey: field.1) as? String ?? "")
        }
}
