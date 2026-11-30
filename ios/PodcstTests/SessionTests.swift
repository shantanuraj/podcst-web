import AuthenticationServices
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import Podcst

@MainActor
final class RelatedPodcastsAPITests: XCTestCase {
    func testReadsPublicRecommendationsWithExactCanonicalIdentitiesAndArtwork() async throws {
        for signedIn in [false, true] {
            let (api, credentials) = fixture(signedIn: signedIn)
            defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
            GuestLibraryURLProtocol.handler = { pending in
                XCTAssertEqual(pending.request.url?.path, "/api/feed/related")
                XCTAssertEqual(pending.request.httpMethod, "GET")
                let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(pending.request.url), resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertEqual(query, [URLQueryItem(name: "id", value: "9223372036854775807"), URLQueryItem(name: "locale", value: "nl")])
                XCTAssertNil(pending.request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertFalse(pending.request.httpShouldHandleCookies)
                let body = #"[{"id":"9007199254740993","itunes_id":"123","feed":"https://example.test/first.xml","title":"First show","author":"First author","cover":"https://example.test/first.jpg","thumbnail":"https://example.test/first-small.jpg","categories":[],"explicit":"explicit","count":27,"genre":{"id":1526,"name":"Daily News"},"category":{"id":1489,"name":"News"}},{"id":"9007199254740994","feed":"https://example.test/second.xml","title":"Second show","author":"Second author","cover":"https://example.test/second.jpg","thumbnail":null,"categories":[],"explicit":"notExplicit","count":8}]"#
                pending.complete(.success((Data(body.utf8), ["Set-Cookie": "session=unexpected-session; Path=/; HttpOnly"])))
            }

            let podcasts = try await api.related(podcastID: Int.max, locale: "nl")

            XCTAssertEqual(podcasts.compactMap(\.id), [9_007_199_254_740_993, 9_007_199_254_740_994])
            XCTAssertEqual(podcasts.map(\.title), ["First show", "Second show"])
            XCTAssertEqual(podcasts.map(\.author), ["First author", "Second author"])
            XCTAssertEqual(podcasts.map(\.feed), ["https://example.test/first.xml", "https://example.test/second.xml"])
            XCTAssertEqual(podcasts.map(\.thumbnail), ["https://example.test/first-small.jpg", "https://example.test/second.jpg"])
            XCTAssertEqual(podcasts.map(\.episodeCount), [27, 8])
            XCTAssertEqual(podcasts.map(\.explicit), [true, false])
            XCTAssertTrue(podcasts.allSatisfy { $0.episodes.isEmpty && $0.freshness == nil && $0.isPrivate != true })
            XCTAssertEqual(credentials.read(), signedIn ? "listener-session" : nil)
        }
    }

    func testEmptyRecommendationsAreCachedAndUncachedErrorsRemainDistinct() async throws {
        let (api, _) = fixture()
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        XCTAssertNil(api.cachedRelated(podcastID: 42))
        GuestLibraryURLProtocol.handler = { pending in
            pending.complete(.success((Data("[]".utf8), [:])))
        }
        let empty = try await api.related(podcastID: 42)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(api.cachedRelated(podcastID: 42), [])

        GuestLibraryURLProtocol.handler = { pending in pending.fail(URLError(.notConnectedToInternet)) }
        let cached = try await api.related(podcastID: 42)
        XCTAssertTrue(cached.isEmpty)
        do {
            _ = try await api.related(podcastID: 43)
            XCTFail("Transport failures must remain available to the caller")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionURLProtocol.self]
        let failing = APIClient(baseURL: URL(string: "https://status-401.example.test")!, session: URLSession(configuration: configuration), keychain: MemorySessionCredentials(), defaults: cacheDefaults())
        do {
            _ = try await failing.related(podcastID: 42)
            XCTFail("HTTP failures must retain their status and message")
        } catch {
            XCTAssertEqual((error as? APIError)?.statusCode, 401)
            XCTAssertEqual((error as? APIError)?.message, "Expired")
        }
    }

    func testCachedRecommendationsSurviveClientRestartAndPublicSessionChanges() async throws {
        let defaults = cacheDefaults()
        let (api, _) = fixture(defaults: defaults)
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { pending in try pending.respond(self.recommendations) }
        let loaded = try await api.related(podcastID: 42, locale: "NL")
        XCTAssertEqual(api.cachedRelated(podcastID: 42, locale: "nl"), loaded)
        api.clearSession()
        let (restored, _) = fixture(signedIn: true, defaults: defaults)
        defer { restored.clearSession() }
        XCTAssertEqual(restored.cachedRelated(podcastID: 42, locale: "NL"), loaded)
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Fresh persisted recommendations must not request again") }
        let reused = try await restored.related(podcastID: 42, locale: "nl")
        XCTAssertEqual(reused, loaded)
    }

    func testRecommendationCacheSeparatesSourcesLocalesAndServers() async throws {
        let defaults = cacheDefaults()
        let (api, _) = fixture(defaults: defaults)
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        var requests = 0
        GuestLibraryURLProtocol.handler = { pending in
            requests += 1
            let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(pending.request.url), resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertTrue(query.contains(URLQueryItem(name: "locale", value: "nl")) || query.contains(URLQueryItem(name: "locale", value: "us")))
            try pending.respond(self.recommendations)
        }
        _ = try await api.related(podcastID: 42, locale: "NL")
        XCTAssertNil(api.cachedRelated(podcastID: 43, locale: "nl"))
        XCTAssertNil(api.cachedRelated(podcastID: 42, locale: "us"))
        _ = try await api.related(podcastID: 42, locale: "nl")
        XCTAssertEqual(requests, 1)
        _ = try await api.related(podcastID: 43, locale: "nl")
        _ = try await api.related(podcastID: 42, locale: "us")
        XCTAssertEqual(requests, 3)
        let (otherServer, _) = fixture(defaults: defaults, baseURL: "https://other-related.example.test")
        let (otherDefaults, _) = fixture()
        XCTAssertNil(otherServer.cachedRelated(podcastID: 42, locale: "nl"))
        XCTAssertNil(otherDefaults.cachedRelated(podcastID: 42, locale: "nl"))
    }

    func testStaleRecommendationsRemainVisibleWhileRefreshingAndAreReplaced() async throws {
        var date = Date(timeIntervalSince1970: 1000)
        let (api, _) = fixture(now: { date })
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { pending in try pending.respond(self.recommendations) }
        let first = try await api.related(podcastID: 42)
        date.addTimeInterval(3600)
        let started = expectation(description: "Stale recommendations refresh started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in pending = request; started.fulfill() }
        let refresh = Task { try await api.related(podcastID: 42) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(api.cachedRelated(podcastID: 42), first)
        try XCTUnwrap(pending).respond([Podcast]())
        let updated = try await refresh.value
        XCTAssertTrue(updated.isEmpty)
        XCTAssertEqual(api.cachedRelated(podcastID: 42), [])
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Successful refresh must renew cache freshness") }
        let cached = try await api.related(podcastID: 42)
        XCTAssertTrue(cached.isEmpty)
    }

    func testStaleRecommendationsSurviveTransientFailuresButNotAccessDenials() async throws {
        var date = Date(timeIntervalSince1970: 1000)
        let (api, _) = fixture(now: { date })
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { pending in try pending.respond(self.recommendations) }
        let first = try await api.related(podcastID: 42)
        date.addTimeInterval(3600)
        GuestLibraryURLProtocol.handler = { pending in pending.fail(URLError(.notConnectedToInternet)) }
        let offline = try await api.related(podcastID: 42)
        XCTAssertEqual(offline, first)
        for status in [429, 503] {
            GuestLibraryURLProtocol.handler = { pending in pending.respondHTTP(status, Data(#"{"message":"Try later"}"#.utf8), [:]) }
            let retained = try await api.related(podcastID: 42)
            XCTAssertEqual(retained, first)
        }
        GuestLibraryURLProtocol.handler = { pending in pending.fail(URLError(.cancelled)) }
        do {
            _ = try await api.related(podcastID: 42)
            XCTFail("Cancellation must not return cached success")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
        XCTAssertEqual(api.cachedRelated(podcastID: 42), first)
        GuestLibraryURLProtocol.handler = { pending in pending.respondHTTP(404, Data(#"{"message":"Podcast not found"}"#.utf8), [:]) }
        do {
            _ = try await api.related(podcastID: 42)
            XCTFail("Unavailable podcasts must not retain cached recommendations")
        } catch {
            XCTAssertEqual((error as? APIError)?.statusCode, 404)
        }
        XCTAssertNil(api.cachedRelated(podcastID: 42))
    }

    func testConcurrentRecommendationsShareRequestAndCancelledCallerDoesNotSucceed() async throws {
        let (api, _) = fixture()
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        let started = expectation(description: "Recommendations request started")
        let joined = expectation(description: "Second recommendations caller joined")
        var pending: GuestLibraryRequest?
        var requests = 0
        GuestLibraryURLProtocol.handler = { request in
            requests += 1
            pending = request
            started.fulfill()
        }
        let first = Task { try await api.related(podcastID: 42, locale: "NL") }
        await fulfillment(of: [started], timeout: 2)
        let second = Task {
            joined.fulfill()
            return try await api.related(podcastID: 42, locale: "nl")
        }
        await fulfillment(of: [joined], timeout: 2)
        first.cancel()
        try XCTUnwrap(pending).respond(recommendations)
        do {
            _ = try await first.value
            XCTFail("Cancelled caller must not return success")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let result = try await second.value
        XCTAssertEqual(result, recommendations)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(api.cachedRelated(podcastID: 42, locale: "nl"), recommendations)
    }

    func testRecommendationCacheRetainsOnlyFortyNewestSources() async throws {
        var date = Date(timeIntervalSince1970: 1000)
        let defaults = cacheDefaults()
        let (api, _) = fixture(defaults: defaults, now: { date })
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { pending in try pending.respond(self.recommendations) }
        let (otherServer, _) = fixture(defaults: defaults, now: { date }, baseURL: "https://related.example.test.other")
        _ = try await otherServer.related(podcastID: 1)
        for id in 1...41 {
            _ = try await api.related(podcastID: id)
            date.addTimeInterval(1)
        }
        let (restored, _) = fixture(defaults: defaults, now: { date })
        XCTAssertNil(restored.cachedRelated(podcastID: 1))
        for id in 2...41 { XCTAssertEqual(restored.cachedRelated(podcastID: id), recommendations) }
        XCTAssertEqual(otherServer.cachedRelated(podcastID: 1), recommendations)
    }

    func testInvalidSourceIdentityDoesNotMakeARequest() async throws {
        let (api, _) = fixture()
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Invalid podcast identities must not be requested") }
        for id in [0, -1] {
            XCTAssertNil(api.cachedRelated(podcastID: id))
            do {
                _ = try await api.related(podcastID: id)
                XCTFail("Invalid podcast identity must be rejected")
            } catch {
                XCTAssertEqual((error as? APIError)?.statusCode, 400)
            }
        }
    }

    private var recommendations: [Podcast] { [Podcast(id: 51, feed: "https://example.test/related.xml", title: "Related show")] }

    private func cacheDefaults() -> UserDefaults {
        let name = "RelatedPodcasts-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func fixture(signedIn: Bool = false, defaults: UserDefaults? = nil, now: @escaping () -> Date = Date.init, baseURL: String = "https://related.example.test") -> (APIClient, MemorySessionCredentials) {
        let credentials = MemorySessionCredentials()
        if signedIn { credentials.write("listener-session") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: baseURL)!, session: URLSession(configuration: configuration), keychain: credentials, defaults: defaults ?? cacheDefaults(), now: now)
        api.restoreAccount(signedIn ? "listener" : nil)
        return (api, credentials)
    }
}

@MainActor
final class EpisodeChaptersAPITests: XCTestCase {
    func testReadsChaptersByDatabaseIdentityWithCurrentAccountCredentials() async throws {
        for accountID: String? in [nil, "listener"] {
            let (api, _) = fixture(accountID: accountID)
            defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
            for source in ["embedded", "shownotes", "none"] {
                GuestLibraryURLProtocol.handler = { pending in
                    XCTAssertEqual(pending.request.url?.path, "/api/episodes/42/chapters")
                    XCTAssertNil(pending.request.url?.query)
                    XCTAssertEqual(pending.request.httpMethod, "GET")
                    XCTAssertEqual(pending.request.cachePolicy, .reloadIgnoringLocalCacheData)
                    XCTAssertFalse(pending.request.httpShouldHandleCookies)
                    XCTAssertEqual(pending.request.value(forHTTPHeaderField: "Cookie"), accountID.map { "session=\($0)-session" })
                    let body = source == "none"
                        ? #"{"source":"none","chapters":[]}"#
                        : #"{"source":"SOURCE","chapters":[{"title":"Opening","start":0},{"title":"Topic","start":12.5}]}"#.replacingOccurrences(of: "SOURCE", with: source)
                    pending.complete(.success((Data(body.utf8), ["Cache-Control": "private, no-store"])))
                }
                let result = try await api.chapters(for: episode(isPrivate: accountID != nil))
                XCTAssertEqual(result.source.rawValue, source)
                XCTAssertEqual(result.chapters, source == "none" ? [] : [Chapter(title: "Opening", start: 0), Chapter(title: "Topic", start: 12.5)])
            }
        }
    }

    func testUnavailableIdentityPrivateGuestsAndDeletionBlockDoNotRequestChapters() async throws {
        let (api, credentials) = fixture()
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Unavailable chapters must not make a request") }
        var local = episode()
        local.id = nil
        let missing = try await api.chapters(for: local)
        XCTAssertEqual(missing, EpisodeChapters(chapters: [], source: .none))
        do {
            _ = try await api.chapters(for: episode(isPrivate: true))
            XCTFail("Private episodes require a restored account")
        } catch {
            XCTAssertEqual((error as? APIError)?.statusCode, 401)
        }
        credentials.write("listener-session")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let restoring = APIClient(baseURL: URL(string: "https://chapters.example.test")!, session: URLSession(configuration: configuration), keychain: credentials)
        do {
            _ = try await restoring.chapters(for: episode(isPrivate: true))
            XCTFail("Saved credentials alone must not grant private access")
        } catch {
            XCTAssertEqual((error as? APIError)?.statusCode, 401)
        }
        restoring.restoreAccount("listener")
        restoring.deletionBlocked = { $0 == "listener" }
        do {
            _ = try await restoring.chapters(for: episode(isPrivate: true))
            XCTFail("Deletion-blocked accounts must not request chapters")
        } catch {
            XCTAssertEqual(error as? DurableStateFailure, .suspended)
        }
    }

    func testRetiredChapterResponsesCannotCrossAccountsOrRestoreCookies() async throws {
        for next: String? in [nil, "other"] {
            let (api, credentials) = fixture(accountID: "listener")
            defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
            let started = expectation(description: "Chapter request started")
            var pending: GuestLibraryRequest?
            GuestLibraryURLProtocol.handler = { request in
                pending = request
                started.fulfill()
            }
            let episode = episode(isPrivate: true)
            let chapters = Task { try await api.chapters(for: episode) }
            await fulfillment(of: [started], timeout: 2)
            if let next { api.restoreAccount(next) }
            else { api.clearSession() }
            let body = Data(#"{"source":"embedded","chapters":[{"title":"Opening","start":0},{"title":"Private topic","start":15}]}"#.utf8)
            try XCTUnwrap(pending).complete(.success((body, ["Set-Cookie": "session=retired-session; Path=/; HttpOnly"])))
            do {
                _ = try await chapters.value
                XCTFail("Retired account chapters must be discarded")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(api.accountID, next)
            XCTAssertEqual(credentials.read(), next == nil ? nil : "listener-session")
        }
    }

    func testRejectsMalformedChapterTimelines() async throws {
        let (api, _) = fixture()
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        let payloads = [
            #"{"source":"embedded","chapters":[]}"#,
            #"{"source":"embedded","chapters":[{"title":"Opening","start":0}]}"#,
            #"{"source":"embedded","chapters":[{"title":"Opening","start":-1},{"title":"Topic","start":15}]}"#,
            #"{"source":"shownotes","chapters":[{"title":"Opening","start":15},{"title":"Topic","start":15}]}"#,
            #"{"source":"shownotes","chapters":[{"title":"Opening","start":30},{"title":"Topic","start":15}]}"#,
        ]
        for body in payloads {
            GuestLibraryURLProtocol.handler = { pending in
                pending.complete(.success((Data(body.utf8), [:])))
            }
            do {
                _ = try await api.chapters(for: episode())
                XCTFail("Malformed chapter response must be rejected: \(body)")
            } catch {
                XCTAssertEqual(error as? DurableStateFailure, .protocolViolation)
            }
        }
    }

    func testSourcesWithoutATimelineReadAsNoChapters() async throws {
        let (api, _) = fixture()
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        let payloads = [
            #"{"source":"x-future","chapters":[{"title":"Opening","start":0},{"title":"Topic","start":15}],"x-future":{"added":true}}"#,
            #"{"source":"x-future","chapters":[]}"#,
            #"{"source":"none","chapters":[{"title":"Opening","start":0},{"title":"Topic","start":15}]}"#,
        ]
        for body in payloads {
            GuestLibraryURLProtocol.handler = { pending in
                pending.complete(.success((Data(body.utf8), [:])))
            }
            let result = try await api.chapters(for: episode())
            XCTAssertEqual(result, EpisodeChapters(chapters: [], source: .none), body)
        }
    }

    private func fixture(accountID: String? = nil) -> (APIClient, MemorySessionCredentials) {
        let credentials = MemorySessionCredentials()
        if let accountID { credentials.write("\(accountID)-session") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://chapters.example.test")!, session: URLSession(configuration: configuration), keychain: credentials)
        api.restoreAccount(accountID)
        return (api, credentials)
    }

    private func episode(isPrivate: Bool = false) -> Episode {
        Episode(id: 42, podcastId: 7, guid: "episode-42", feed: "https://example.test/private-feed", title: "Example", file: EpisodeFile(url: "https://example.test/private-audio.mp3"), isPrivate: isPrivate)
    }
}

@MainActor
final class SessionTests: XCTestCase {
    func testPasskeyRegistrationBindsFlowAndRetiresCancelledOrChangedAccounts() async throws {
        for outcome in ["success", "cancel", "switch"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [GuestLibraryURLProtocol.self]
            let credentials = MemorySessionCredentials()
            credentials.write("synthetic-session")
            let api = APIClient(baseURL: URL(string: "https://passkeys.example.test")!, session: URLSession(configuration: config), keychain: credentials)
            api.restoreAccount("listener")
            var requests = 0
            GuestLibraryURLProtocol.handler = { pending in
                requests += 1
                XCTAssertEqual(pending.request.value(forHTTPHeaderField: "X-Podcst-Client"), "native")
                XCTAssertEqual(pending.request.url?.path, "/api/auth/register")
                var body = pending.request.httpBody ?? Data()
                if let stream = pending.request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        body.append(buffer, count: count)
                    }
                }
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                if requests == 1 {
                    XCTAssertTrue(payload.isEmpty)
                    let data = Data(#"{"flowId":"synthetic-flow","options":{"challenge":"Y2hhbGxlbmdl","rp":{"id":"passkeys.example.test"},"user":{"id":"bGlzdGVuZXI","name":"listener@example.test"},"excludeCredentials":[]}}"#.utf8)
                    pending.complete(.success((data, ["Content-Type": "application/json"])))
                } else {
                    XCTAssertEqual(payload["flowId"] as? String, "synthetic-flow")
                    XCTAssertNil(payload["visitorId"])
                    let response = try XCTUnwrap(payload["response"] as? [String: Any])
                    let attestation = try XCTUnwrap(response["response"] as? [String: Any])
                    XCTAssertEqual(attestation["attestationObject"] as? String, "YXR0ZXN0YXRpb24")
                    try pending.respond(["verified": true])
                }
            }
            defer { GuestLibraryURLProtocol.handler = nil }
            api.passkeyAuthorizer = { request in
                let registration = try XCTUnwrap(request as? ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest)
                XCTAssertEqual(registration.relyingPartyIdentifier, "passkeys.example.test")
                XCTAssertEqual(registration.challenge, Data("challenge".utf8))
                XCTAssertEqual(registration.userID, Data("listener".utf8))
                XCTAssertEqual(registration.userVerificationPreference, .required)
                if outcome == "cancel" { throw CancellationError() }
                if outcome == "switch" { api.clearSession() }
                return PasskeyCredential(id: "aWQ", rawId: "aWQ", response: PasskeyCredentialResponse(clientDataJSON: "e30", attestationObject: "YXR0ZXN0YXRpb24"))
            }
            do {
                try await api.registerPasskey()
                XCTAssertEqual(outcome, "success")
            } catch is CancellationError {
                XCTAssertNotEqual(outcome, "success")
            }
            XCTAssertEqual(requests, outcome == "success" ? 2 : 1)
        }
    }

    func testOnboardingChartsSurviveGuestSessionRestoration() async throws {
        let fixture = try await guestFixture(podcasts: [], restoreSession: false)
        defer { fixture.cleanUp() }
        let locale = "onboarding-\(UUID().uuidString.lowercased())"
        defer { PodcastSnapshotCache(namespace: "top", lifetime: 3600).remove("\(locale)-30") }
        let podcast = Podcast(id: 9201, feed: "https://example.test/onboarding", title: "Onboarding show", cover: "https://example.test/onboarding.jpg")
        let started = expectation(description: "Onboarding chart request started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            switch request.request.url?.path {
            case "/api/top":
                pending = request
                started.fulfill()
            case "/api/auth/session":
                try request.respond(["user": Optional<User>.none])
            default:
                XCTFail("Unexpected onboarding request")
                request.fail(URLError(.unsupportedURL))
            }
        }

        let charts = Task { try await fixture.api.top(locale: locale) }
        await fulfillment(of: [started], timeout: 2)
        await fixture.session.restore()
        XCTAssertNil(fixture.session.user)
        XCTAssertFalse(fixture.session.isLoading)
        try XCTUnwrap(pending).respond([podcast])

        let result = try await charts.value
        XCTAssertEqual(result, [podcast])
        XCTAssertEqual(fixture.api.cachedTop(locale: locale), [podcast])
    }

    func testOnboardingPresentationLoadsChartsWithoutEnvironmentObjects() async throws {
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        let locale = "onboarding-\(UUID().uuidString.lowercased())"
        fixture.defaults.set(locale, forKey: DiscoveryRegion.key)
        defer { PodcastSnapshotCache(namespace: "top", lifetime: 3600).remove("\(locale)-30") }
        let loaded = expectation(description: "Presented onboarding loads charts")
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/top")
            let query = URLComponents(url: request.request.url!, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(query?.first { $0.name == "locale" }?.value, locale)
            try request.respond([Podcast]())
            loaded.fulfill()
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Color.clear
            .fullScreenCover(isPresented: .constant(true)) {
                OnboardingView(api: fixture.api, session: fixture.session) {}
            }
            .defaultAppStorage(fixture.defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertNotNil(host.presentedViewController)
    }

    func testPublicChartsDoNotSendOrAcceptSessionCredentials() async throws {
        let credentials = MemorySessionCredentials()
        credentials.write("listener-session")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://charts.example.test")!, session: URLSession(configuration: configuration), keychain: credentials)
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/top")
            XCTAssertNil(request.request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertFalse(request.request.httpShouldHandleCookies)
            try request.respond([Podcast](), headers: ["Set-Cookie": "session=unexpected-session; Path=/; HttpOnly"])
        }

        let locale = "credentials-\(UUID().uuidString.lowercased())"
        defer { PodcastSnapshotCache(namespace: "top", lifetime: 3600).remove("\(locale)-30") }
        let charts = try await api.top(locale: locale)

        XCTAssertTrue(charts.isEmpty)
        XCTAssertEqual(credentials.read(), "listener-session")
    }

    func testRetiredAccountResponseCannotRestoreCredentials() async throws {
        let credentials = MemorySessionCredentials()
        credentials.write("listener-session")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://progress.example.test")!, session: URLSession(configuration: configuration), keychain: credentials)
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        let started = expectation(description: "Authenticated progress request started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            XCTAssertEqual(request.request.value(forHTTPHeaderField: "Cookie"), "session=listener-session")
            pending = request
            started.fulfill()
        }

        let progress = Task { try await api.currentProgress() }
        await fulfillment(of: [started], timeout: 2)
        api.clearSession()
        try XCTUnwrap(pending).respond(Optional<PlaybackProgress>.none, headers: ["Set-Cookie": "session=retired-session; Path=/; HttpOnly"])

        do {
            _ = try await progress.value
            XCTFail("Retired account responses must be rejected")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertNil(credentials.read())
        XCTAssertFalse(api.hasSession)
    }

    func testCachedAccountSurvivesOfflineRestoreAndSignsOutOffline() async throws {
        let fixture = try fixture()
        defer { fixture.cleanUp() }
        let session = SessionStore(api: fixture.api, storageURL: fixture.url)
        XCTAssertEqual(session.user?.id, "listener")
        XCTAssertEqual(fixture.api.accountID, "listener")
        await session.restore()
        XCTAssertEqual(session.user?.id, "listener")
        var transitions: [String?] = []
        session.prepareAccountChange = { transitions.append($0) }
        await session.signOut()
        XCTAssertNil(session.user)
        XCTAssertNil(fixture.api.accountID)
        XCTAssertFalse(fixture.api.hasSession)
        XCTAssertEqual(transitions.count, 1)
        XCTAssertNil(transitions.first ?? nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.path))
        XCTAssertNil(SessionStore(api: fixture.api, storageURL: fixture.url).user)
    }

    func testRepeatedAccountRestorationKeepsWorkRunningOnlineAndOffline() async throws {
        for status: Int? in [200, nil] {
            let fixture = try fixture(status: status)
            defer { fixture.cleanUp() }
            let session = SessionStore(api: fixture.api, storageURL: fixture.url)
            session.suspendAccountWork = { XCTFail("Revalidating an unchanged account must not suspend its work") }
            session.prepareAccountChange = { _ in XCTFail("Revalidating an unchanged account must not retire its resources") }
            session.resumeAccountWork = { XCTAssertEqual($0, "listener") }

            await session.restore()
            await session.restore()

            XCTAssertEqual(session.user?.id, "listener")
            XCTAssertFalse(session.isLoading)
            XCTAssertEqual(session.error == nil, status == 200)
        }
    }

    func testRepeatedGuestRestorationKeepsWorkRunning() async throws {
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        fixture.session.suspendAccountWork = { XCTFail("Revalidating a guest must not suspend its work") }
        fixture.session.prepareAccountChange = { _ in XCTFail("Revalidating a guest must not retire its resources") }
        fixture.session.resumeAccountWork = { XCTAssertNil($0) }

        await fixture.session.restore()
        await fixture.session.restore()

        XCTAssertNil(fixture.session.user)
        XCTAssertFalse(fixture.session.isLoading)
        XCTAssertNil(fixture.session.error)
    }

    func testRefusedSessionKeepsTheRememberedAccountAndItsResources() async throws {
        let fixture = try fixture(status: 401)
        defer { fixture.cleanUp() }
        let session = SessionStore(api: fixture.api, storageURL: fixture.url)
        session.suspendAccountWork = { XCTFail("A session that ends without the user asking must not suspend the account") }
        session.prepareAccountChange = { _ in XCTFail("A session that ends without the user asking must not retire the account") }
        var resumed: [String?] = []
        session.resumeAccountWork = { resumed.append($0) }
        await session.restore()
        XCTAssertEqual(session.user?.id, "listener")
        XCTAssertEqual(fixture.api.accountID, "listener")
        XCTAssertTrue(session.signInRequired)
        XCTAssertNil(session.verifiedAccountID)
        XCTAssertEqual(session.signInNotice, SignInNotice(email: "listener@example.test"))
        XCTAssertFalse(fixture.api.hasSession)
        XCTAssertNil(fixture.keychain.read())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.url.path))
        XCTAssertTrue(session.accountWorkAllowed)
        XCTAssertNil(session.error)
        XCTAssertEqual(resumed, ["listener"])
    }

    func testRefusalSpeaksOnlyForTheCredentialTheRequestCarried() async throws {
        let credentials = MemorySessionCredentials()
        credentials.write("old-session")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://fence.example.test")!, session: URLSession(configuration: configuration), keychain: credentials)
        api.restoreAccount("listener")
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        let started = expectation(description: "Request with the old credential started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/auth/session" {
                try request.respond(["user": User(id: "listener", email: "listener@example.test")])
            } else {
                XCTAssertEqual(request.request.value(forHTTPHeaderField: "Cookie"), "session=old-session")
                pending = request
                started.fulfill()
            }
        }
        let progress = Task { try await api.currentProgress() }
        await fulfillment(of: [started], timeout: 2)
        _ = try await api.sessionUser()
        XCTAssertEqual(credentials.read(), "listener-session")
        let refusal = Data(#"{"code":"unauthenticated","message":"Unauthorized"}"#.utf8)
        try XCTUnwrap(pending).respondHTTP(401, refusal, [:])
        do {
            _ = try await progress.value
            XCTFail("A refused request cannot succeed")
        } catch {
            XCTAssertTrue(error.unauthenticated)
        }
        XCTAssertEqual(credentials.read(), "listener-session")
        XCTAssertTrue(api.hasSession)

        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.value(forHTTPHeaderField: "Cookie"), "session=listener-session")
            request.respondHTTP(401, refusal, [:])
        }
        do {
            _ = try await api.currentProgress()
            XCTFail("A refused request cannot succeed")
        } catch {
            XCTAssertTrue(error.unauthenticated)
        }
        XCTAssertNil(credentials.read())
        XCTAssertFalse(api.hasSession)
        XCTAssertEqual(api.accountID, "listener")
        GuestLibraryURLProtocol.handler = { _ in XCTFail("A required route was called without a credential") }
        do {
            _ = try await api.currentProgress()
            XCTFail("A required route cannot succeed without a credential")
        } catch {
            XCTAssertTrue(error.unauthenticated)
        }
    }

    func testSignOutCancelsAnUnresponsiveStartupRestore() async throws {
        let fixture = try fixture(status: 999)
        defer { fixture.cleanUp() }
        let session = SessionStore(api: fixture.api, storageURL: fixture.url)
        let started = expectation(forNotification: Notification.Name("SessionTestRequestStarted"), object: nil)
        let restore = Task { await session.restore() }
        await fulfillment(of: [started], timeout: 2)
        await session.signOut()
        await restore.value
        XCTAssertNil(session.user)
        XCTAssertFalse(fixture.api.hasSession)
        XCTAssertFalse(session.isLoading)
    }

    func testUserSnapshotWithoutACredentialRestoresTheAccountAsSignInRequired() throws {
        let fixture = try fixture()
        defer { fixture.cleanUp() }
        fixture.keychain.delete()
        let api = APIClient(keychain: fixture.keychain)
        let session = SessionStore(api: api, storageURL: fixture.url)
        XCTAssertEqual(session.user?.id, "listener")
        XCTAssertEqual(api.accountID, "listener")
        XCTAssertFalse(api.hasSession)
        XCTAssertTrue(session.signInRequired)
        XCTAssertNil(session.verifiedAccountID)
    }

    func testLibraryWaitsForAccountRestoreWhenOnlyCredentialsRemain() async throws {
        let fixture = try fixture(status: 200)
        defer { fixture.api.clearSession(); fixture.cleanUp() }
        try FileManager.default.removeItem(at: fixture.url)
        let defaultsName = "LibraryBootstrap-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = SessionStore(api: fixture.api, storageURL: fixture.url)
        let library = LibraryStore(api: fixture.api, session: session, defaults: defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))

        XCTAssertTrue(fixture.api.hasSession)
        XCTAssertNil(session.user)
        XCTAssertTrue(session.isLoading)
        XCTAssertFalse(library.hasLoaded)
        await library.load()
        XCTAssertFalse(library.hasLoaded)
        XCTAssertTrue(library.podcasts.isEmpty)

        await session.restore()
        XCTAssertEqual(session.user?.id, "listener")
        XCTAssertFalse(session.isLoading)
        XCTAssertFalse(library.hasLoaded)
        await library.load(forceRefresh: true)
        XCTAssertTrue(library.hasLoaded)
        XCTAssertEqual(library.podcasts.map(\.title), ["Restored show"])
        XCTAssertEqual(library.newReleases.map(\.title), ["Restored episode"])
    }

    func testRetiredImportPickerCannotStageInputInANewerActivity() async throws {
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        let activity = fixture.api.activityToken
        fixture.api.beginAuthentication()
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Retired picker must not make requests") }
        await fixture.library.importFeeds(["https://example.invalid/retired"], expectedActivity: activity)
        XCTAssertTrue(fixture.library.durable.pendingImportFeeds.isEmpty)
        XCTAssertNotNil(fixture.library.error)
    }

    func testImportInputSurvivesOfflineAccountBootstrapBeforeAnyResolution() async throws {
        let fixture = try fixture()
        defer { fixture.cleanUp() }
        let session = SessionStore(api: fixture.api, storageURL: fixture.url)
        await session.restore()
        let directory = fixture.url.deletingLastPathComponent().appendingPathComponent("imports")
        let defaultsName = "ImportBootstrap-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let library = LibraryStore(api: fixture.api, session: session, defaults: defaults, progressDirectory: directory)
        let feed = "https://example.invalid/offline-import"
        await library.importFeeds([feed])
        XCTAssertNotNil(library.error)
        let data = try Data(contentsOf: directory.appendingPathComponent("durable-state-v1.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let accounts = try XCTUnwrap(root["accounts"] as? [String: [String: Any]])
        XCTAssertEqual(accounts["listener"]?["importFeeds"] as? [String], [feed])
        let follows = try XCTUnwrap(accounts["listener"]?["follows"] as? [String: Any])
        XCTAssertEqual((follows["queued"] as? [Any])?.count, 0)
    }

    func testGuestLoadFetchesLatestEpisodesForSavedSubscriptions() async throws {
        let podcasts = (9071...9073).map { (id: Int) in
            Podcast(id: id, feed: "https://example.test/\(id)", title: "Show \(id)")
        }
        let episodes = podcasts.enumerated().map { index, podcast in
            [release(6 - index, podcast: podcast), release(3 - index, podcast: podcast)]
        }
        let fixture = try await guestFixture(podcasts: podcasts)
        defer { fixture.cleanUp() }
        var requestedIDs: [Int] = []
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/feed/episodes")
            XCTAssertEqual(request.request.httpMethod, "GET")
            let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.request.url), resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "2")
            XCTAssertEqual(query.first { $0.name == "sortBy" }?.value, "published")
            XCTAssertEqual(query.first { $0.name == "sortDir" }?.value, "desc")
            let id = try XCTUnwrap(query.first { $0.name == "podcastId" }?.value.flatMap(Int.init))
            let index = try XCTUnwrap(podcasts.firstIndex { $0.id == id })
            requestedIDs.append(id)
            try request.respond(EpisodePage(episodes: episodes[index], total: 100 + index, hasMore: true, nextCursor: 2))
        }

        XCTAssertTrue(fixture.library.newReleases.isEmpty)
        await fixture.library.load()

        XCTAssertEqual(Set(requestedIDs), Set(podcasts.compactMap(\.id)))
        XCTAssertEqual(requestedIDs.count, 3)
        XCTAssertEqual(fixture.library.newReleases, episodes.flatMap { $0 }.sorted { $0.published! > $1.published! })
        XCTAssertEqual(fixture.library.podcasts.map(\.episodeCount), [100, 101, 102])
        XCTAssertNil(fixture.library.error)
        XCTAssertFalse(fixture.library.isLoading)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, fixture.library.podcasts)
        XCTAssertEqual(restored.newReleases, fixture.library.newReleases)
    }

    func testNewReleasesSelectsTwoNewestEpisodesPerShowBeforeGlobalSorting() async throws {
        var first = Podcast(id: 9081, feed: "https://example.test/first", title: "First show")
        var second = Podcast(id: 9082, feed: "https://example.test/second", title: "Second show")
        first.episodes = [1, 4, 7].map { release($0, podcast: first) }
        second.episodes = [6, 2, 5].map { release($0, podcast: second) }
        let fixture = try await guestFixture(podcasts: [first, second])
        defer { fixture.cleanUp() }

        XCTAssertEqual(fixture.library.newReleases.map(\.title), [7, 6, 5, 4].map { "Episode \($0)" })
        XCTAssertEqual(fixture.library.podcasts, [first, second])
    }

    func testGuestFeedSubscriptionPersistsBeforeResolvingItsEpisodes() async throws {
        let original = Podcast(feed: "https://example.test/\(UUID().uuidString)", title: "Search result")
        var resolved = original
        resolved.id = 9091
        resolved.title = "Resolved show"
        resolved.freshness = fixtureFreshness
        resolved.episodeCount = 3
        resolved.episodes = [2, 1, 3].map { release($0, podcast: resolved) }
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        let started = expectation(description: "Guest feed resolution started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/feed")
            XCTAssertEqual(request.request.httpMethod, "GET")
            let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.request.url), resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(query.first { $0.name == "url" }?.value, original.feed)
            pending = request
            started.fulfill()
        }

        let subscription = Task { await fixture.library.toggleSubscription(original) }
        await fulfillment(of: [started], timeout: 2)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: "guest.library.podcasts"))
        XCTAssertEqual(try JSONDecoder().decode([Podcast].self, from: saved), [])
        XCTAssertEqual(fixture.library.durable.guestFollows + fixture.library.durable.unresolvedGuest, [original])
        try XCTUnwrap(pending).respond(resolved)
        await subscription.value

        XCTAssertEqual(fixture.library.podcasts, [resolved])
        XCTAssertEqual(fixture.library.newReleases.map(\.title), ["Episode 3", "Episode 2"])
        XCTAssertNil(fixture.library.error)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, [resolved])
    }

    func testGuestLoadRetainsCachedEpisodesWhenOneShowIsUnavailable() async throws {
        var unavailable = Podcast(id: 9101, feed: "https://example.test/unavailable-cached", title: "Cached show")
        unavailable.episodes = [release(1, podcast: unavailable)]
        let available = Podcast(id: 9102, feed: "https://example.test/available", title: "Available show")
        let updatedEpisodes = [3, 2].map { release($0, podcast: available) }
        let fixture = try await guestFixture(podcasts: [unavailable, available])
        defer { fixture.cleanUp() }
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/feed/episodes")
            let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.request.url), resolvingAgainstBaseURL: false)?.queryItems)
            if query.first(where: { $0.name == "podcastId" })?.value == "9101" {
                request.fail(URLError(.notConnectedToInternet))
            } else {
                try request.respond(EpisodePage(episodes: updatedEpisodes, total: 10, hasMore: true))
            }
        }

        await fixture.library.load()

        XCTAssertEqual(fixture.library.podcasts.first, unavailable)
        XCTAssertEqual(fixture.library.podcasts.last?.episodes, updatedEpisodes)
        XCTAssertEqual(fixture.library.newReleases.map(\.title), ["Episode 3", "Episode 2", "Episode 1"])
        XCTAssertNotNil(fixture.library.syncError)
        XCTAssertFalse(fixture.library.isLoading)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, fixture.library.podcasts)
    }

    func testGuestSubscriptionRemainsSavedWhenEpisodeLoadFailsAndRemovalNeedsNoRequest() async throws {
        let podcast = Podcast(id: 9111, feed: "https://example.test/new-subscription", title: "New subscription")
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        var requests = 0
        GuestLibraryURLProtocol.handler = { request in
            requests += 1
            XCTAssertEqual(request.request.url?.path, "/api/feed/episodes")
            request.fail(URLError(.notConnectedToInternet))
        }

        await fixture.library.toggleSubscription(podcast)

        XCTAssertEqual(requests, 1)
        XCTAssertEqual(fixture.library.podcasts, [podcast])
        XCTAssertNotNil(fixture.library.syncError)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, [podcast])

        await fixture.library.toggleSubscription(podcast)

        XCTAssertEqual(requests, 1)
        XCTAssertTrue(fixture.library.podcasts.isEmpty)
        XCTAssertNil(fixture.library.error)
        let removed = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertTrue(removed.podcasts.isEmpty)
    }

    func testGuestRefreshPersistsUpdatedEpisodesAndRetainsUnavailableShows() async throws {
        let unavailable = Podcast(id: 9031, feed: "https://example.test/unavailable", title: "Unavailable show")
        let original = Podcast(id: 9032, feed: "https://example.test/updated", title: "Original show")
        let episode = Episode(guid: "new", feed: original.feed, title: "New episode", file: EpisodeFile(url: "https://example.test/new.mp3"))
        let updated = Podcast(id: original.id, feed: original.feed, title: "Updated show", episodeCount: 1, episodes: [episode])
        let fixture = try await guestFixture(podcasts: [unavailable, original])
        defer { fixture.cleanUp() }
        var requests = 0
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/feed/refresh" {
                XCTAssertEqual(request.request.httpMethod, "POST")
                requests += 1
                if requests == 1 { request.fail(URLError(.notConnectedToInternet)); return }
            } else { XCTAssertEqual(request.request.httpMethod, "GET") }
            try request.respond(updated)
        }

        await fixture.library.load(forceRefresh: true)

        XCTAssertEqual(requests, 2)
        XCTAssertEqual(fixture.library.podcasts.map(\.title), [unavailable.title, updated.title])
        XCTAssertEqual(fixture.library.newReleases.map(\.title), [episode.title])
        XCTAssertNotNil(fixture.library.syncError)
        XCTAssertFalse(fixture.library.isLoading)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, fixture.library.podcasts)
    }

    func testGuestRefreshPreservesSubscriptionChangesDuringRequests() async throws {
        let removed = Podcast(id: 9041, feed: "https://example.test/removed", title: "Removed show")
        let kept = Podcast(id: 9042, feed: "https://example.test/kept", title: "Kept show")
        let added = Podcast(id: 9043, feed: "https://example.test/added", title: "Added show")
        var updated = kept
        updated.title = "Updated kept show"
        let fixture = try await guestFixture(podcasts: [removed, kept])
        defer { fixture.cleanUp() }
        let started = expectation(description: "Guest refresh started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/feed/episodes" {
                try request.respond(EpisodePage(episodes: [], total: 0, hasMore: false))
            } else if request.request.url?.path == "/api/feed/info" {
                let id = URLComponents(url: request.request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
                try request.respond(id == String(removed.id!) ? removed : updated)
            } else if pending == nil {
                pending = request
                started.fulfill()
            } else {
                try request.respond(updated)
            }
        }

        let refresh = Task { await fixture.library.load(forceRefresh: true) }
        await fulfillment(of: [started], timeout: 2)
        await fixture.library.toggleSubscription(removed)
        await fixture.library.toggleSubscription(added)
        try XCTUnwrap(pending).respond(removed)
        await refresh.value

        XCTAssertEqual(fixture.library.podcasts.map(\.title), [updated.title, added.title])
        XCTAssertNil(fixture.library.error)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, fixture.library.podcasts)
    }

    func testCancelledGuestRefreshDoesNotReplaceSavedPodcasts() async throws {
        let original = Podcast(id: 9051, feed: "https://example.test/cancelled", title: "Original show")
        var updated = original
        updated.title = "Updated show"
        let fixture = try await guestFixture(podcasts: [original])
        defer { fixture.cleanUp() }
        let started = expectation(description: "Guest refresh started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            pending = request
            started.fulfill()
        }

        let refresh = Task { await fixture.library.load(forceRefresh: true) }
        await fulfillment(of: [started], timeout: 2)
        refresh.cancel()
        try XCTUnwrap(pending).respond(updated)
        await refresh.value

        XCTAssertEqual(fixture.library.podcasts, [original])
        XCTAssertNil(fixture.library.error)
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        XCTAssertEqual(restored.podcasts, [original])
    }

    func testGuestRefreshDoesNotApplyAfterAccountRestore() async throws {
        let original = Podcast(id: 9061, feed: "https://example.test/account-change", title: "Guest show")
        let fixture = try await guestFixture(podcasts: [original])
        defer { fixture.cleanUp() }
        fixture.session.prepareAccountChange = { _ in await fixture.library.resetProgressSync() }
        let started = expectation(description: "Guest refresh started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/auth/session" {
                try request.respond(["user": User(id: "new-listener", email: "new@example.test")])
            } else {
                pending = request
                started.fulfill()
            }
        }

        let refresh = Task { await fixture.library.load(forceRefresh: true) }
        await fulfillment(of: [started], timeout: 2)
        await fixture.session.restore()
        try XCTUnwrap(pending).respond(original)
        await refresh.value

        XCTAssertEqual(fixture.session.user?.id, "new-listener")
        XCTAssertTrue(fixture.library.podcasts.isEmpty)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: "guest.library.podcasts"))
        XCTAssertEqual(try JSONDecoder().decode([Podcast].self, from: saved), [original])
    }

    func testGuestSubscriptionFailureDoesNotChangeRestoredAccount() async throws {
        let original = Podcast(id: 9121, feed: "https://example.test/subscription-account-change", title: "Guest subscription")
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        fixture.session.prepareAccountChange = { _ in await fixture.library.resetProgressSync() }
        let started = expectation(description: "Guest subscription started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/auth/session" {
                try request.respond(["user": User(id: "new-listener", email: "new@example.test")])
            } else {
                pending = request
                started.fulfill()
            }
        }

        let subscription = Task { await fixture.library.toggleSubscription(original) }
        await fulfillment(of: [started], timeout: 2)
        await fixture.session.restore()
        try XCTUnwrap(pending).fail(URLError(.notConnectedToInternet))
        await subscription.value

        XCTAssertEqual(fixture.session.user?.id, "new-listener")
        XCTAssertTrue(fixture.library.podcasts.isEmpty)
        XCTAssertNil(fixture.library.error)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: "guest.library.podcasts"))
        XCTAssertEqual(try JSONDecoder().decode([Podcast].self, from: saved), [])
        XCTAssertEqual(fixture.library.durable.guestFollows + fixture.library.durable.unresolvedGuest, [original])
    }

    func testForegroundProgressFlushRetriesWithoutReloadingLibraryOrPlayback() async throws {
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: directory)
        GuestLibraryURLProtocol.handler = { request in
            try request.respond(["user": User(id: "listener", email: "listener@example.test")])
        }
        await fixture.session.restore()
        try await library.durable.activate(accountID: "listener")
        var offlineRequests = 0
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.httpMethod, "PUT")
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            offlineRequests += 1
            request.fail(URLError(.notConnectedToInternet))
        }
        let episode = Episode(id: 42, guid: "downloaded", feed: "https://example.test/feed", title: "Downloaded", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        library.saveProgress(.init(episode: episode, position: 123, completed: false))
        await library.flushProgress()
        XCTAssertGreaterThan(offlineRequests, 0)
        XCTAssertNotNil(library.syncError)
        try await Task.sleep(for: .seconds(2.1))
        var retriedRequests = 0
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            if request.request.httpMethod == "PUT" { retriedRequests += 1 }
            try request.respond(["success": true])
        }
        await library.flushProgress()
        await library.flushProgress()
        XCTAssertEqual(retriedRequests, 1)
        XCTAssertNil(library.error)
    }

    func testForegroundProgressRestorationFetchesLatestWithoutLoadingSubscriptions() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let phone = Episode(id: 1, guid: "tal", feed: "https://example.test/tal", title: "TAL", file: EpisodeFile(url: "https://example.test/tal.mp3"))
        let web = Episode(id: 2, guid: "web", feed: "https://example.test/web", title: "Web", file: EpisodeFile(url: "https://example.test/web.mp3"))
        var latest = PlaybackProgress(episode: phone, position: 3672)
        var reads = 0
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.httpMethod, "GET")
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            reads += 1
            try request.respond(latest)
        }
        let launch = await fixture.library.restoreProgress()
        XCTAssertEqual(launch?.episode.id, 1)
        latest = PlaybackProgress(episode: web, position: 1271)
        let foreground = await fixture.library.restoreProgress()
        XCTAssertEqual(foreground?.episode.id, 2)
        XCTAssertEqual(foreground?.position, 1271)
        XCTAssertEqual(reads, 2)
    }

    func testProgressRestorationFlushesPendingWritesBeforeReadingServer() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "offline", feed: "https://example.test/feed", title: "Offline", file: EpisodeFile(url: "https://example.test/offline.mp3"))
        GuestLibraryURLProtocol.handler = { request in request.fail(URLError(.notConnectedToInternet)) }
        fixture.library.saveProgress(.init(episode: episode, position: 123, completed: false))
        await fixture.library.flushProgress()
        XCTAssertNotNil(fixture.library.syncError)
        try await Task.sleep(for: .seconds(2.1))
        var methods: [String] = []
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            let method = try XCTUnwrap(request.request.httpMethod)
            methods.append(method)
            if method == "PUT" { try request.respond(["success": true]) }
            else { try request.respond(PlaybackProgress(episode: episode, position: 123)) }
        }
        let latest = await fixture.library.restoreProgress()
        XCTAssertEqual(methods, ["PUT", "GET", "GET"])
        XCTAssertEqual(latest?.position, 123)
        XCTAssertNil(fixture.library.error)
    }

    func testUnsentProgressPreventsRestoringAnOlderServerPosition() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "offline", feed: "https://example.test/feed", title: "Offline", file: EpisodeFile(url: "https://example.test/offline.mp3"))
        var writes = 0
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.httpMethod, "PUT")
            writes += 1
            request.fail(URLError(.notConnectedToInternet))
        }
        fixture.library.saveProgress(.init(episode: episode, position: 123, completed: false))
        await fixture.library.flushProgress()
        let latest = await fixture.library.restoreProgress()
        XCTAssertNil(latest)
        XCTAssertGreaterThan(writes, 0)
        XCTAssertNotNil(fixture.library.syncError)
    }

    func testProgressRestorationCannotCrossAccountChanges() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        fixture.session.prepareAccountChange = { _ in await fixture.library.resetProgressSync() }
        let started = expectation(description: "Old account progress lookup started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/auth/session" {
                try request.respond(["user": User(id: "other", email: "other@example.test")])
            } else {
                pending = request
                started.fulfill()
            }
        }
        let restore = Task { await fixture.library.restoreProgress() }
        await fulfillment(of: [started], timeout: 2)
        await fixture.session.restore()
        try XCTUnwrap(pending).respond(PlaybackProgress(
            episode: Episode(id: 42, guid: "private", feed: "https://example.test/private", title: "Private", file: EpisodeFile(url: "https://example.test/private.mp3"), isPrivate: true),
            position: 123
        ))
        let latest = await restore.value
        XCTAssertNil(latest)
        XCTAssertEqual(fixture.session.user?.id, "other")
        XCTAssertNil(fixture.library.error)
    }

    func testProgressFlushCannotReplayRetiredAccountDuringOrAfterSwitch() async throws {
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: directory)
        GuestLibraryURLProtocol.handler = { request in
            try request.respond(["user": User(id: "first", email: "listener@example.test")])
        }
        await fixture.session.restore()
        try await library.durable.activate(accountID: "first")
        GuestLibraryURLProtocol.handler = { request in
            request.fail(URLError(.notConnectedToInternet))
        }
        let episode = Episode(id: 42, guid: "private", feed: "https://example.test/feed", title: "Private", file: EpisodeFile(url: "https://example.test/audio.mp3"), isPrivate: true)
        library.saveProgress(.init(episode: episode, position: 123, completed: false))
        await library.flushProgress()
        fixture.session.prepareAccountChange = { _ in
            await library.flushProgress()
            await library.resetProgressSync()
        }
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/auth/session")
            try request.respond(["user": User(id: "second", email: "listener@example.test")])
        }
        await fixture.session.restore()
        await library.flushProgress()
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/auth/session")
            try request.respond(["user": User(id: "first", email: "listener@example.test")])
        }
        await fixture.session.restore()
        await library.flushProgress()
        XCTAssertEqual(fixture.session.user?.id, "first")
    }

    func testPrivatePodcastsCannotEnterTheGuestLibrary() async throws {
        let podcast = Podcast(id: 9124, feed: "https://example.test/private", title: "Private", isPrivate: true)
        let fixture = try await guestFixture(podcasts: [podcast])
        defer { fixture.cleanUp() }
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Guest private subscription must not make a request") }
        XCTAssertTrue(fixture.library.podcasts.isEmpty)
        await fixture.library.toggleSubscription(podcast)
        XCTAssertTrue(fixture.library.podcasts.isEmpty)
        XCTAssertNotNil(fixture.library.syncError)
    }

    func testAuthenticatedRSSSearchAndImportUseBodiesAndPreservePrivacy() async throws {
        let feed = "https://example.test/\(UUID().uuidString)?token=a%2Bb"
        let podcast = Podcast(id: 9123, feed: feed, title: "Private show", isPrivate: true)
        let credentials = MemorySessionCredentials()
        credentials.write("private-session")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://private.example.test")!, session: URLSession(configuration: configuration), keychain: credentials)
        defer { api.clearSession(); GuestLibraryURLProtocol.handler = nil }
        var paths: [String] = []
        GuestLibraryURLProtocol.handler = { incoming in
            let request = incoming.request
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "session=private-session")
            let path = try XCTUnwrap(request.url?.path)
            paths.append(path)
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(body[path == "/api/search" ? "term" : "url"], feed)
            if path == "/api/search" { try incoming.respond([podcast]) }
            else { try incoming.respond(podcast) }
        }
        let results = try await api.search(term: feed)
        XCTAssertEqual(results.first?.isPrivate, true)
        let detail = try await api.podcast(feed: feed)
        XCTAssertEqual(detail.isPrivate, true)
        XCTAssertEqual(paths, ["/api/search", "/api/feed"])
    }

    func testArtworkRetentionIncludesOwnedEpisodeAndFallbackArt() {
        let libraryCover = "https://example.test/library.jpg"
        let fallback = "https://example.test/cover.jpg"
        let episodeArt = "https://example.test/episode.jpg?token=private"
        let episode = Episode(guid: "queued", feed: "https://example.test/feed", title: "Queued", cover: fallback, episodeArt: episodeArt, file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let snapshot = ArtworkRetentionSnapshot(
            accountID: "listener",
            podcasts: [Podcast(feed: "https://example.test/library", title: "Library", cover: libraryCover)],
            episodes: [episode, episode]
        )

        XCTAssertEqual(snapshot.urls, Set([libraryCover, fallback, episodeArt].compactMap(URL.init(string:))))
        XCTAssertEqual(snapshot.accountID, "listener")
    }

    func testArtworkRetentionKeepsSharedArtUntilItsLastOwnerLeaves() {
        let cover = "https://example.test/shared.jpg"
        let episode = Episode(guid: "download", feed: "https://example.test/feed", title: "Downloaded", cover: cover, file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let subscribed = Podcast(feed: episode.feed, title: "Subscribed", cover: cover)
        let both = ArtworkRetentionSnapshot(accountID: "listener", podcasts: [subscribed], episodes: [episode])
        let downloaded = ArtworkRetentionSnapshot(accountID: "listener", podcasts: [], episodes: [episode])
        let removed = ArtworkRetentionSnapshot(accountID: "listener", podcasts: [], episodes: [])

        XCTAssertEqual(both, downloaded)
        XCTAssertFalse(downloaded.urls.isEmpty)
        XCTAssertTrue(removed.urls.isEmpty)
        XCTAssertNotEqual(downloaded, ArtworkRetentionSnapshot(accountID: "other", podcasts: [], episodes: [episode]))
        XCTAssertNotEqual(downloaded, ArtworkRetentionSnapshot(accountID: "listener", podcasts: [], episodes: [episode], isActive: false))
    }

    func testLibraryProgressRefreshClearsItsTimeoutOnlyAfterARealSuccessfulRetry() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let timeout = URLError(.timedOut)
        GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
        XCTAssertNil(fixture.library.error)

        GuestLibraryURLProtocol.handler = { _ in XCTFail("An empty refresh must not make a request") }
        await fixture.library.loadProgress(for: [])
        XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)

        GuestLibraryURLProtocol.handler = { request in
            try request.respond([EpisodeProgress(episodeId: 42, position: 12, completed: false)])
        }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.progress(for: episode)?.position, 12)
        XCTAssertNil(fixture.library.syncError)
    }

    func testLibraryPlaybackRestorationClearsItsTimeoutWhenRetryReturnsNoCurrentEpisode() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let timeout = URLError(.timedOut)
        GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
        _ = await fixture.library.restoreProgress()
        XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
        XCTAssertNil(fixture.library.error)

        GuestLibraryURLProtocol.handler = { try $0.respond(Optional<PlaybackProgress>.none) }
        let latest = await fixture.library.restoreProgress()
        XCTAssertNil(latest)
        XCTAssertNil(fixture.library.syncError)
    }

    func testLibraryProgressReadRetriesDoNotClearEachOthersFailures() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let timeout = URLError(.timedOut)
        let disconnected = URLError(.networkConnectionLost)
        GuestLibraryURLProtocol.handler = { $0.fail(disconnected) }
        _ = await fixture.library.restoreProgress()
        GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
        await fixture.library.loadProgress(for: [episode])

        GuestLibraryURLProtocol.handler = {
            try $0.respondState(items: [["episodeId": "42", "progress": NSNull()]], revision: 0)
        }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.syncError, disconnected.localizedDescription)
        GuestLibraryURLProtocol.handler = { try $0.respond(Optional<PlaybackProgress>.none) }
        _ = await fixture.library.restoreProgress()
        XCTAssertNil(fixture.library.syncError)

        GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
        await fixture.library.loadProgress(for: [episode])
        GuestLibraryURLProtocol.handler = { try $0.respond(Optional<PlaybackProgress>.none) }
        _ = await fixture.library.restoreProgress()
        XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
    }

    func testLibraryProgressRefreshPreservesSubscriptionFailure() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let timeout = URLError(.timedOut)
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/subscriptions")
            request.fail(timeout)
        }
        await fixture.library.load()
        XCTAssertEqual(fixture.library.error, timeout.localizedDescription)

        GuestLibraryURLProtocol.handler = { try $0.respond([EpisodeProgress]()) }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.error, timeout.localizedDescription)
        XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
    }

    func testLibraryProgressRefreshPreservesPendingWriteFailure() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let disconnected = URLError(.networkConnectionLost)
        try fixture.library.durable.setProgress(id: 42, position: 12, event: .checkpoint)
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.httpMethod, "PUT")
            request.fail(disconnected)
        }
        await fixture.library.flushProgress()
        XCTAssertTrue(fixture.library.durable.progressPending)
        XCTAssertEqual(fixture.library.durable.error, disconnected.localizedDescription)

        GuestLibraryURLProtocol.handler = { try $0.respond([EpisodeProgress]()) }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.syncError, disconnected.localizedDescription)
        XCTAssertTrue(fixture.library.durable.progressPending)
        XCTAssertEqual(fixture.library.progress(for: episode)?.position, 12)
    }

    func testLibraryProgressRefreshErrorsRespectDurableGenerationRecovery() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "recovery", feed: "https://example.test/feed", title: "Recovery", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        await fixture.library.durable.flush(includeFollows: false)
        let originalActivity = fixture.library.durable.activityToken
        let started = expectation(description: "Retired generation progress read started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in pending = request; started.fulfill() }
        let older = Task { await fixture.library.loadProgress(for: [episode]) }
        await fulfillment(of: [started], timeout: 2)

        GuestLibraryURLProtocol.stateGeneration = "27adbd84-d0e4-4e2d-ad9f-b084efee3211"
        await fixture.library.durable.flush(includeFollows: false)
        XCTAssertEqual(fixture.library.durable.scope?.generation, GuestLibraryURLProtocol.stateGeneration)
        XCTAssertNotEqual(fixture.library.durable.activityToken, originalActivity)
        XCTAssertNil(fixture.library.syncError)
        let timeout = URLError(.timedOut)
        try XCTUnwrap(pending).fail(timeout)
        await older.value
        XCTAssertNil(fixture.library.syncError)

        GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
        let previousActivity = fixture.library.durable.activityToken
        GuestLibraryURLProtocol.stateGeneration = "37adbd84-d0e4-4e2d-ad9f-b084efee3211"
        GuestLibraryURLProtocol.handler = { try $0.respond([EpisodeProgress]()) }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.durable.scope?.generation, GuestLibraryURLProtocol.stateGeneration)
        XCTAssertNotEqual(fixture.library.durable.activityToken, previousActivity)
        XCTAssertEqual(fixture.library.progress(for: episode)?.position, 0)
        XCTAssertNil(fixture.library.syncError)
    }

    func testLibraryProgressReadErrorsUseTheLatestRequestOutcome() async throws {
        for restoring in [false, true] {
            for oldFails in [false, true] {
                let fixture = try await progressFixture()
                defer { fixture.cleanUp() }
                let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
                let read: @MainActor () async -> Void = {
                    if restoring { _ = await fixture.library.restoreProgress() }
                    else { await fixture.library.loadProgress(for: [episode]) }
                }
                let started = expectation(description: "Older progress read started")
                var pending: GuestLibraryRequest?
                GuestLibraryURLProtocol.handler = { request in pending = request; started.fulfill() }
                let older = Task { await read() }
                await fulfillment(of: [started], timeout: 2)
                let timeout = URLError(.timedOut)
                GuestLibraryURLProtocol.handler = { request in
                    if !oldFails { request.fail(timeout) }
                    else if restoring { try request.respond(Optional<PlaybackProgress>.none) }
                    else { try request.respond([EpisodeProgress]()) }
                }
                await read()
                let expected = oldFails ? nil : timeout.localizedDescription
                XCTAssertEqual(fixture.library.syncError, expected)

                let request = try XCTUnwrap(pending)
                if oldFails { request.fail(timeout) }
                else if restoring { try request.respond(Optional<PlaybackProgress>.none) }
                else { try request.respond([EpisodeProgress]()) }
                await older.value
                XCTAssertEqual(fixture.library.syncError, expected)
                XCTAssertNil(fixture.library.error)
            }
        }
    }

    func testLibraryCancelledProgressReadsPreserveTheirPreviousFailure() async throws {
        for restoring in [false, true] {
            let fixture = try await progressFixture()
            defer { fixture.cleanUp() }
            let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
            let read: @MainActor () async -> Void = {
                if restoring { _ = await fixture.library.restoreProgress() }
                else { await fixture.library.loadProgress(for: [episode]) }
            }
            let timeout = URLError(.timedOut)
            GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
            await read()
            XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
            GuestLibraryURLProtocol.handler = { $0.fail(URLError(.cancelled)) }
            await read()
            XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)

            let started = expectation(description: "Progress retry started")
            var pending: GuestLibraryRequest?
            GuestLibraryURLProtocol.handler = { request in pending = request; started.fulfill() }
            let retry = Task { await read() }
            await fulfillment(of: [started], timeout: 2)
            retry.cancel()
            let request = try XCTUnwrap(pending)
            if restoring { try request.respond(Optional<PlaybackProgress>.none) }
            else { try request.respond([EpisodeProgress]()) }
            await retry.value
            XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
        }
    }

    func testLibraryProgressReadErrorsCannotCrossAnAccountRoundTrip() async throws {
        for restoring in [false, true] {
            let fixture = try await progressFixture()
            defer { fixture.cleanUp() }
            fixture.session.prepareAccountChange = { _ in await fixture.library.resetProgressSync() }
            let episode = Episode(id: 42, guid: "retry", feed: "https://example.test/feed", title: "Retry", file: EpisodeFile(url: "https://example.test/audio.mp3"))
            let read: @MainActor () async -> Void = {
                if restoring { _ = await fixture.library.restoreProgress() }
                else { await fixture.library.loadProgress(for: [episode]) }
            }
            let timeout = URLError(.timedOut)
            GuestLibraryURLProtocol.handler = { $0.fail(timeout) }
            await read()
            XCTAssertEqual(fixture.library.syncError, timeout.localizedDescription)
            let started = expectation(description: "Previous account progress read started")
            var pending: GuestLibraryRequest?
            GuestLibraryURLProtocol.handler = { request in pending = request; started.fulfill() }
            let old = Task { await read() }
            await fulfillment(of: [started], timeout: 2)
            for accountID in ["other", "listener"] {
                GuestLibraryURLProtocol.handler = { request in
                    XCTAssertEqual(request.request.url?.path, "/api/auth/session")
                    try request.respond(["user": User(id: accountID, email: "listener@example.test")])
                }
                await fixture.session.restore()
                XCTAssertNil(fixture.library.syncError)
            }
            let disconnected = URLError(.networkConnectionLost)
            GuestLibraryURLProtocol.handler = { $0.fail(disconnected) }
            await read()
            XCTAssertEqual(fixture.library.syncError, disconnected.localizedDescription)
            try XCTUnwrap(pending).fail(timeout)
            await old.value
            XCTAssertEqual(fixture.library.syncError, disconnected.localizedDescription)
            XCTAssertNil(fixture.library.error)
        }
    }

    func testLibraryListeningEpisodesIncludesCurrentAndDeduplicatesNewReleases() async throws {
        var podcast = Podcast(id: 7, feed: "https://example.test/feed", title: "Show")
        let episodes = (1...3).map { release($0, podcast: podcast) }
        podcast.episodes = episodes
        let fixture = try await guestFixture(podcasts: [podcast])
        defer { fixture.cleanUp() }

        XCTAssertEqual(fixture.library.listeningEpisodes(including: episodes[0]), [episodes[0], episodes[2], episodes[1]])
        XCTAssertEqual(fixture.library.listeningEpisodes(including: episodes[1]), [episodes[1], episodes[2]])
        XCTAssertEqual(fixture.library.listeningEpisodes(including: nil), [episodes[2], episodes[1]])
    }

    func testLibraryRefreshRemovesRemotelyCompletedStoppedEpisodeOutsideNewReleases() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "older", feed: "https://example.test/feed", title: "Older episode", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        XCTAssertFalse(fixture.library.newReleases.contains(episode))
        XCTAssertEqual(fixture.library.continuingEpisode(episode, position: 4644), episode)
        var requested: [Int] = []
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            XCTAssertEqual(request.request.httpMethod, "GET")
            let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.request.url), resolvingAgainstBaseURL: false)?.queryItems)
            requested = try XCTUnwrap(query.first { $0.name == "episodeIds" }?.value).split(separator: ",").compactMap { Int($0) }
            try request.respond([EpisodeProgress(episodeId: 42, position: 4644, completed: true)])
        }

        await fixture.library.loadProgress(for: fixture.library.listeningEpisodes(including: episode))

        XCTAssertEqual(requested, [42])
        XCTAssertNil(fixture.library.continuingEpisode(episode, position: 4644))
        XCTAssertFalse(fixture.library.durable.progressPending)
    }

    func testLibraryKnownUnplayedProgressDoesNotReuseCachedPlayerPosition() async throws {
        let snapshots: [EpisodeProgress?] = [EpisodeProgress(episodeId: 42, position: 0, completed: false), nil]
        for snapshot in snapshots {
            let fixture = try await progressFixture()
            defer { fixture.cleanUp() }
            let episode = Episode(id: 42, guid: "reset", feed: "https://example.test/feed", title: "Reset episode", file: EpisodeFile(url: "https://example.test/audio.mp3"))
            XCTAssertEqual(fixture.library.continuingEpisode(episode, position: 120), episode)
            GuestLibraryURLProtocol.handler = { request in
                try request.respond(snapshot.map { [$0] } ?? [])
            }

            await fixture.library.loadProgress(for: fixture.library.listeningEpisodes(including: episode))

            XCTAssertEqual(fixture.library.progress(for: episode)?.position, 0)
            XCTAssertEqual(fixture.library.progress(for: episode)?.completed, false)
            XCTAssertNil(fixture.library.continuingEpisode(episode, position: 120))
            let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
            try await restored.durable.activate(accountID: "listener")
            XCTAssertNil(restored.continuingEpisode(episode, position: 120))
            XCTAssertEqual(restored.progress(for: episode)?.position, 0)
        }
    }

    func testLibraryPendingReplayRemainsContinuingAfterAuthoritativeRefresh() async throws {
        let snapshots: [EpisodeProgress?] = [EpisodeProgress(episodeId: 42, position: 4644, completed: true), nil]
        for snapshot in snapshots {
            let fixture = try await progressFixture()
            defer { fixture.cleanUp() }
            let episode = Episode(id: 42, guid: "replay", feed: "https://example.test/feed", title: "Replay episode", file: EpisodeFile(url: "https://example.test/audio.mp3"))
            try fixture.library.durable.setProgress(id: 42, position: 12, event: .replay)
            GuestLibraryURLProtocol.handler = { request in
                XCTAssertEqual(request.request.httpMethod, "GET")
                try request.respond(snapshot.map { [$0] } ?? [])
            }

            await fixture.library.loadProgress(for: fixture.library.listeningEpisodes(including: episode))

            XCTAssertEqual(fixture.library.continuingEpisode(episode, position: 4644), episode)
            XCTAssertEqual(fixture.library.progress(for: episode)?.position, 12)
            XCTAssertEqual(fixture.library.progress(for: episode)?.completed, false)
            XCTAssertTrue(fixture.library.durable.progressPending)
        }
    }

    func testLibraryReadsCompletedAndUnfinishedEpisodesInBoundedBatches() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episodes = (1...201).map { id in
            Episode(id: id, guid: String(id), feed: "https://example.test/feed", title: "Episode \(id)", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        }
        var batches: [[Int]] = []
        GuestLibraryURLProtocol.handler = { request in
            XCTAssertEqual(request.request.url?.path, "/api/progress")
            XCTAssertEqual(request.request.httpMethod, "GET")
            let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.request.url), resolvingAgainstBaseURL: false)?.queryItems)
            let ids = try XCTUnwrap(query.first { $0.name == "episodeIds" }?.value).split(separator: ",").compactMap { Int($0) }
            batches.append(ids)
            try request.respond(ids.map { EpisodeProgress(episodeId: $0, position: 0, completed: $0 == 201) })
        }
        await fixture.library.loadProgress(for: episodes + [episodes[0]])
        XCTAssertEqual(batches.map(\.count), [200, 1])
        XCTAssertEqual(fixture.library.progress(for: episodes[200])?.completed, true)
        XCTAssertEqual(fixture.library.progress(for: episodes[0])?.completed, false)
    }

    func testLibraryRefreshDoesNotOverwriteALocalCompletion() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "done", feed: "https://example.test/feed", title: "Done", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        let started = expectation(description: "Progress read started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.httpMethod == "GET" {
                if pending == nil { pending = request; started.fulfill() }
                else { try request.respond([EpisodeProgress(episodeId: 42, position: 0, completed: true)]) }
            } else {
                try request.respond(["success": true])
            }
        }
        let refresh = Task { await fixture.library.loadProgress(for: [episode]) }
        await fulfillment(of: [started], timeout: 2)
        fixture.library.saveProgress(.init(episode: episode, position: 0, completed: true))
        await fixture.library.flushProgress()
        try XCTUnwrap(pending).respondState(items: [["episodeId": "42", "progress": NSNull()]], revision: 0)
        await refresh.value
        XCTAssertEqual(fixture.library.progress(for: episode)?.completed, true)
    }

    func testLibraryLoadsPendingOfflineCompletionBeforeServerProgress() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        let episode = Episode(id: 42, guid: "done", feed: "https://example.test/feed", title: "Done", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        GuestLibraryURLProtocol.handler = { request in request.fail(URLError(.notConnectedToInternet)) }
        fixture.library.saveProgress(.init(episode: episode, position: 0, completed: true))
        await fixture.library.flushProgress()
        let restored = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        GuestLibraryURLProtocol.handler = { request in
            try request.respond([EpisodeProgress(episodeId: 42, position: 12, completed: false)])
        }
        await restored.loadProgress(for: [episode])
        XCTAssertEqual(restored.progress(for: episode)?.completed, true)
    }

    func testLibraryProgressIsClearedAndLateReadsAreRejectedOnAccountChange() async throws {
        let fixture = try await progressFixture()
        defer { fixture.cleanUp() }
        fixture.session.prepareAccountChange = { _ in await fixture.library.resetProgressSync() }
        let episode = Episode(id: 42, guid: "done", feed: "https://example.test/feed", title: "Done", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        GuestLibraryURLProtocol.handler = { request in
            try request.respond([EpisodeProgress(episodeId: 42, position: 0, completed: true)])
        }
        await fixture.library.loadProgress(for: [episode])
        XCTAssertEqual(fixture.library.progress(for: episode)?.completed, true)
        let started = expectation(description: "Old account release progress started")
        var pending: GuestLibraryRequest?
        GuestLibraryURLProtocol.handler = { request in
            if request.request.url?.path == "/api/auth/session" {
                try request.respond(["user": User(id: "another", email: "another@example.test")])
            } else {
                pending = request
                started.fulfill()
            }
        }
        let refresh = Task { await fixture.library.loadProgress(for: [episode]) }
        await fulfillment(of: [started], timeout: 2)
        await fixture.session.restore()
        try XCTUnwrap(pending).respond([EpisodeProgress(episodeId: 42, position: 0, completed: true)])
        await refresh.value
        XCTAssertNil(fixture.library.progress(for: episode))
    }

    func testLibraryGuestProgressDoesNotReadAccountHistory() async throws {
        let fixture = try await guestFixture(podcasts: [])
        defer { fixture.cleanUp() }
        GuestLibraryURLProtocol.handler = { _ in XCTFail("Guest must not request progress") }
        let episode = Episode(id: 42, guid: "guest", feed: "https://example.test/feed", title: "Guest", file: EpisodeFile(url: "https://example.test/audio.mp3"))
        await fixture.library.loadProgress(for: [episode])
        XCTAssertNil(fixture.library.progress(for: episode))
    }

    private func release(_ number: Int, podcast: Podcast) -> Episode {
        Episode(podcastId: podcast.id, guid: "episode-\(number)", feed: podcast.feed, podcastTitle: podcast.title, title: "Episode \(number)", published: Date(timeIntervalSince1970: Double(number) * 86400), file: EpisodeFile(url: "https://example.test/\(number).mp3"))
    }

    private func fixture(status: Int? = nil) throws -> SessionFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("session.json")
        try JSONEncoder().encode(User(id: "listener", email: "listener@example.test")).write(to: url)
        let keychain = MemorySessionCredentials()
        keychain.write("test-session")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionURLProtocol.self]
        let api = APIClient(baseURL: URL(string: status.map { "https://status-\($0).example.test" } ?? "https://offline.example.test")!, session: URLSession(configuration: configuration), keychain: keychain)
        return SessionFixture(api: api, keychain: keychain, url: url)
    }

    private func progressFixture() async throws -> GuestLibraryFixture {
        let fixture = try await guestFixture(podcasts: [])
        GuestLibraryURLProtocol.handler = { request in
            try request.respond(["user": User(id: "listener", email: "listener@example.test")])
        }
        await fixture.session.restore()
        let library = LibraryStore(api: fixture.api, session: fixture.session, defaults: fixture.defaults, progressDirectory: fixture.url.appendingPathExtension("progress"))
        try await library.durable.activate(accountID: "listener")
        return GuestLibraryFixture(api: fixture.api, session: fixture.session, library: library, defaults: fixture.defaults, defaultsName: fixture.defaultsName, url: fixture.url)
    }

    private func guestFixture(podcasts: [Podcast], restoreSession: Bool = true) async throws -> GuestLibraryFixture {
        GuestLibraryURLProtocol.stateAccountID = "listener"
        GuestLibraryURLProtocol.stateRevision = 0
        GuestLibraryURLProtocol.stateGeneration = "17adbd84-d0e4-4e2d-ad9f-b084efee3211"
        let defaultsName = "GuestLibrary-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defaults.set(try JSONEncoder().encode(podcasts), forKey: "guest.library.podcasts")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestLibraryURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://guest.example.test")!, session: URLSession(configuration: configuration), keychain: MemorySessionCredentials())
        GuestLibraryURLProtocol.handler = { request in
            try request.respond(["user": Optional<User>.none])
        }
        let session = SessionStore(api: api, storageURL: url)
        if restoreSession { await session.restore() }
        let library = LibraryStore(api: api, session: session, defaults: defaults, progressDirectory: url.appendingPathExtension("progress"))
        return GuestLibraryFixture(api: api, session: session, library: library, defaults: defaults, defaultsName: defaultsName, url: url)
    }
}

@MainActor
private struct GuestLibraryFixture {
    let api: APIClient
    let session: SessionStore
    let library: LibraryStore
    let defaults: UserDefaults
    let defaultsName: String
    let url: URL

    func cleanUp() {
        GuestLibraryURLProtocol.handler = nil
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("progress"))
    }
}

private final class GuestLibraryURLProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var handler: (@MainActor (GuestLibraryRequest) throws -> Void)?
    @MainActor static var stateAccountID = "listener"
    @MainActor static var stateRevision = 0
    @MainActor static var stateGeneration = "17adbd84-d0e4-4e2d-ad9f-b084efee3211"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let respond: @Sendable (Int, Data, [String: String]) -> Void = { [self] status, data, headers in
            let response = HTTPURLResponse(url: self.request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        let request = GuestLibraryRequest(request: request, respondHTTP: respond) { [self] result in
            switch result {
            case .success(let (data, headers)):
                respond(200, data, headers)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        Task { @MainActor in
            do {
                let query = URLComponents(url: request.request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                if query.contains(URLQueryItem(name: "view", value: "state")) && query.contains(URLQueryItem(name: "recent", value: "1")) {
                    try request.respondState(items: [], revision: 0)
                } else if query.contains(URLQueryItem(name: "view", value: "membership")) {
                    try request.respondState(items: [], revision: 0)
                } else { try GuestLibraryURLProtocol.handler?(request) }
            } catch { request.fail(error) }
        }
    }

    override func stopLoading() {}
}

private let fixtureFreshness = try! JSONDecoder().decode(FeedFreshness.self, from: Data(#"{"content":"cached","state":"fresh","checkedAtMs":1791499200000,"retryAtMs":null}"#.utf8))

private struct GuestLibraryRequest: Sendable {
    let request: URLRequest
    let respondHTTP: @Sendable (Int, Data, [String: String]) -> Void
    let complete: @Sendable (Result<(Data, [String: String]), Error>) -> Void

    @MainActor func respondState(items: [[String: Any]], revision: Int) throws {
        let data = try JSONSerialization.data(withJSONObject: ["protocol": 1, "accountId": GuestLibraryURLProtocol.stateAccountID, "generation": GuestLibraryURLProtocol.stateGeneration, "revision": String(revision), "items": items])
        complete(.success((data, ["Content-Type": "application/json"])))
    }

    @MainActor func respond<T: Encodable>(_ value: T, headers: [String: String] = [:]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var data = try encoder.encode(value)
        if var podcast = value as? Podcast {
            podcast.freshness = podcast.freshness ?? fixtureFreshness
            if request.url?.path == "/api/feed/refresh" {
                let freshness = try JSONSerialization.jsonObject(with: encoder.encode(podcast.freshness))
                data = try JSONSerialization.data(withJSONObject: ["podcastId": String(podcast.id ?? 0), "freshness": freshness])
            } else if request.url?.path == "/api/feed/episodes" {
                data = try encoder.encode(EpisodePage(episodes: podcast.episodes, total: podcast.episodeCount, hasMore: false, freshness: podcast.freshness))
            } else { data = try encoder.encode(podcast) }
        } else if var page = value as? EpisodePage {
            page.freshness = page.freshness ?? fixtureFreshness
            data = try encoder.encode(page)
        } else if let podcasts = value as? [Podcast], request.url?.path == "/api/subscriptions" {
            data = try encoder.encode(podcasts.map { original in var podcast = original; podcast.freshness = podcast.freshness ?? fixtureFreshness; return podcast })
        }
        var headers = headers
        if let object = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any], let user = object["user"] as? [String: Any], let id = user["id"] as? String {
            GuestLibraryURLProtocol.stateAccountID = id
            headers["Set-Cookie"] = "session=\(id)-session; Path=/; HttpOnly"
        }
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if request.url?.path == "/api/progress", request.httpMethod == "PUT" {
            let body: Data
            if let data = request.httpBody { body = data }
            else if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(buffer, count: count) }
                body = bytes
            } else { throw URLError(.badServerResponse) }
            let batch = try JSONDecoder().decode(StateBatch<StateProgressChange>.self, from: body)
            GuestLibraryURLProtocol.stateRevision += batch.changes.count
            let ack = StateAcknowledgement(protocol: 1, accountId: batch.accountId, generation: batch.generation, clientId: batch.clientId, sequence: batch.sequence, revision: try StateRevision(String(GuestLibraryURLProtocol.stateRevision)), results: batch.changes.map { StateProgressResult(episodeId: $0.episodeId, status: .applied) })
            complete(.success((try encoder.encode(ack), ["Content-Type": "application/json"])))
            return
        }
        if query.contains(URLQueryItem(name: "view", value: "state")) {
            let ids = query.first { $0.name == "episodeIds" }?.value?.split(separator: ",").compactMap { Int($0) } ?? []
            var rows = value as? [EpisodeProgress] ?? []
            if let latest = value as? PlaybackProgress, let id = latest.episode.id { rows = [EpisodeProgress(episodeId: id, position: latest.position, completed: false)] }
            let revision = max(1, GuestLibraryURLProtocol.stateRevision)
            let items: [[String: Any]] = ids.map { id in
                let row = rows.first { $0.episodeId == id }
                let progress: Any = row.map { ["positionSeconds": Int($0.position), "completed": $0.completed, "revision": String(revision), "updatedAtMs": NSNull()] as [String: Any] } ?? NSNull()
                return ["episodeId": String(id), "progress": progress]
            }
            try respondState(items: items, revision: revision)
            return
        }
        complete(.success((data, headers.merging(["Content-Type": "application/json"]) { first, _ in first })))
    }

    func fail(_ error: Error) {
        complete(.failure(error))
    }
}

@MainActor
private struct SessionFixture {
    let api: APIClient
    let keychain: MemorySessionCredentials
    let url: URL

    func cleanUp() {
        keychain.delete()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

private final class SessionURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        assert(!request.httpShouldHandleCookies)
        if let url = request.url, url.host == "status-200.example.test" {
            let payload: String
            switch url.path {
            case "/api/auth/session":
                payload = #"{"user":{"id":"listener","email":"listener@example.test","hasPasskey":false}}"#
            case "/api/subscriptions" where url.query?.contains("view=membership") == true:
                payload = #"{"protocol":1,"accountId":"listener","generation":"17adbd84-d0e4-4e2d-ad9f-b084efee3211","revision":"1","items":[{"podcastId":"9021","revision":"1","followedAtMs":null,"availability":"available"}]}"#
            case "/api/subscriptions":
                payload = #"[{"freshness":{"content":"cached","state":"fresh","checkedAtMs":1791499200000,"retryAtMs":null},"id":"9021","feed":"https://example.test/feed","title":"Restored show","author":"Author","cover":"","explicit":false,"episodes":[{"id":"9022","guid":"restored","title":"Restored episode","explicit":false,"file":{"url":"https://example.test/audio.mp3"}}]}]"#
            case "/api/progress":
                if url.query?.contains("view=state") == true { payload = #"{"protocol":1,"accountId":"listener","generation":"17adbd84-d0e4-4e2d-ad9f-b084efee3211","revision":"0","items":[]}"# }
                else { payload = "null" }
            default:
                client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(payload.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if request.url?.host == "status-999.example.test", request.url?.path == "/api/auth/session" {
            NotificationCenter.default.post(name: Notification.Name("SessionTestRequestStarted"), object: nil)
            return
        }
        guard let url = request.url, url.host == "status-401.example.test" else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"message\":\"Expired\"}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class MemorySessionCredentials: SessionCredentialStore {
    private var value: String?
    func read() -> String? { value }
    func write(_ value: String) { self.value = value }
    func delete() { value = nil }
}
