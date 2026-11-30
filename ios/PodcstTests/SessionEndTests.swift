import Foundation
import XCTest
@testable import Podcst

@MainActor
final class SessionEndTests: XCTestCase {
    private let listener = User(id: "3f9a6c2e8b1d4f7a0c5e9b2d6a8f1c3e7b4d0a92", email: "listener@example.com")
    private let other = User(id: "8c1d4f7a0c5e9b2d6a8f1c3e7b4d0a923f9a6c2e", email: "other@example.com")
    private let followed = Podcast(id: 9021, feed: "https://example.test/feed", title: "Followed show")
    private let discovered = Podcast(id: 9022, feed: "https://example.test/discovered", title: "Discovered show")
    private let downloaded = Episode(id: 41, podcastId: 9021, guid: "downloaded", feed: "https://example.test/feed", podcastTitle: "Followed show", title: "Downloaded", duration: 300, file: EpisodeFile(url: "https://example.test/downloaded.mp3"))
    private let queued = Episode(id: 42, podcastId: 9021, guid: "queued", feed: "https://example.test/feed", podcastTitle: "Followed show", title: "Queued", duration: 300, file: EpisodeFile(url: "https://example.test/queued.mp3"))
    private let saved = Episode(id: 43, podcastId: 9021, guid: "saved", feed: "https://example.test/feed", podcastTitle: "Followed show", title: "Saved", duration: 300, file: EpisodeFile(url: "https://example.test/saved.mp3"))
    private let detail = "listener@example.com was signed out. Downloads and changes stay on this device."
    private var server: SessionEndServer { SessionEndURLProtocol.server }
    private var directory: URL!
    private var suite: String!
    private var credentials: SessionEndCredentials!
    private var launches = 0

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(listener).write(to: directory.appendingPathComponent("session.json"))
        suite = "session-end-\(UUID())"
        credentials = SessionEndCredentials(value: "stored-session")
        launches = 0
        server.reset(users: [listener, other], sessions: ["stored-session": listener.id])
        server.seed(account: listener.id, follows: [9021], stars: [41], positions: [41: 77])
    }

    override func tearDown() async throws {
        ContractURLProtocol.reset()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    func testSharedSessionEndVectors() async throws {
        struct Vectors: Decodable {
            struct Case: Decodable {
                let name: String
                let request: String
                let status: Int?
                let outcome: String
            }
            let cases: [Case]
        }
        let source = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("contracts/api/session-end.json"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: source).cases
        let bodies = try XCTUnwrap((JSONSerialization.jsonObject(with: source) as? [String: Any])?["cases"] as? [[String: Any]]).map { $0["body"] }
        XCTAssertEqual(Set(vectors.map(\.outcome)), ["signed_in", "sign_in_required", "unchanged"])
        XCTAssertEqual(Set(vectors.map(\.request)), ["session", "required"])
        let confirmation = ContractResponse(status: 200, data: try JSONEncoder().encode(["user": listener]))
        let storage = directory.appendingPathComponent("session.json")

        for (vector, body) in zip(vectors, bodies) {
            try JSONEncoder().encode(listener).write(to: storage)
            let stored = SessionEndCredentials(value: "stored-session")
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ContractURLProtocol.self]
            let api = APIClient(baseURL: URL(string: "https://vector-\(UUID()).example.test")!, session: URLSession(configuration: configuration), keychain: stored)
            let session = SessionStore(api: api, storageURL: storage)
            session.prepareAccountChange = { _ in XCTFail("\(vector.name): the account was retired") }
            XCTAssertEqual(session.user, listener, vector.name)
            if vector.request == "required" {
                ContractURLProtocol.install([confirmation])
                await session.restore()
                XCTAssertEqual(session.verifiedAccountID, listener.id, vector.name)
            }
            let confirmed = session.verifiedAccountID
            let data: Data
            if let text = body as? String { data = Data(text.utf8) }
            else if let body, !(body is NSNull) { data = try JSONSerialization.data(withJSONObject: body) }
            else { data = Data() }
            ContractURLProtocol.install(vector.status.map { [ContractResponse(status: $0, data: data)] } ?? [])

            switch vector.request {
            case "session": await session.restore()
            case "required": _ = try? await api.progressState()
            default: XCTFail("Unknown request \(vector.request)")
            }

            let requests = ContractURLProtocol.requests()
            XCTAssertEqual(requests.map { $0.url?.path }, [vector.request == "session" ? "/api/auth/session" : "/api/progress"], vector.name)
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Cookie"), "session=stored-session", vector.name)
            XCTAssertEqual(session.user, listener, vector.name)
            XCTAssertEqual(api.accountID, listener.id, vector.name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: storage.path), vector.name)
            switch vector.outcome {
            case "signed_in":
                XCTAssertFalse(session.signInRequired, vector.name)
                XCTAssertEqual(session.verifiedAccountID, listener.id, vector.name)
                XCTAssertEqual(stored.value, "stored-session", vector.name)
            case "sign_in_required":
                XCTAssertTrue(session.signInRequired, vector.name)
                XCTAssertNil(session.verifiedAccountID, vector.name)
                XCTAssertEqual(session.signInNotice?.title, "Sign in again", vector.name)
                XCTAssertEqual(session.signInNotice?.detail, detail, vector.name)
                XCTAssertFalse(api.hasSession, vector.name)
                XCTAssertNil(stored.value, vector.name)
            case "unchanged":
                XCTAssertFalse(session.signInRequired, vector.name)
                XCTAssertEqual(session.verifiedAccountID, confirmed, vector.name)
                XCTAssertNil(session.signInNotice, vector.name)
                XCTAssertTrue(api.hasSession, vector.name)
                XCTAssertEqual(stored.value, "stored-session", vector.name)
                XCTAssertEqual(stored.deletes, 0, vector.name)
            default: XCTFail("Unknown outcome \(vector.outcome)")
            }
            XCTAssertEqual(stored.writes, 0, vector.name)
            ContractURLProtocol.reset()
        }
    }

    func testEndedSessionAtLaunchKeepsTheAccountItsDownloadsQueueAndPendingWork() async throws {
        let (model, _) = try await signedOut()
        let host = currentHost

        XCTAssertEqual(server.calls(host: host), [SessionEndServer.Call(host: host, method: "GET", path: "/api/auth/session", cookie: "stored-session")])
        XCTAssertNil(credentials.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session.json").path))
        try assertSignInRequired(model)
        XCTAssertEqual(model.playback.currentTime, 42)
        XCTAssertEqual(model.library.progress(for: downloaded)?.position, 77)
        XCTAssertNil(model.library.syncError)
        XCTAssertNil(model.stars.error)

        await model.refresh()
        await model.library.load(forceRefresh: true)
        await model.library.flushProgress()
        await model.library.loadProgress(for: [downloaded, queued])
        _ = await model.library.restoreProgress()
        await model.stars.retry()
        await model.stars.poll()
        await model.account.load(accountID: listener.id)
        model.library.mark(downloaded, played: true)
        XCTAssertTrue(model.stars.unstar(saved))
        await model.library.importFeeds(["https://example.test/imported.xml"])
        do { _ = try await model.api.refreshSubscriptions(); XCTFail("A required route was reachable without a credential") }
        catch { XCTAssertTrue(error.unauthenticated) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.calls(host: host).count, 1)
        XCTAssertEqual(model.library.progress(for: downloaded)?.completed, true)
        XCTAssertEqual(model.stars.stars.map(\.id), [41])
        XCTAssertEqual(model.library.durable.pendingImportFeeds, ["https://example.test/imported.xml"])
        XCTAssertTrue(model.library.syncPending)
        XCTAssertNil(model.library.syncError)

        _ = try await model.api.refreshTop(locale: "fixture-\(UUID())")
        XCTAssertEqual(server.calls(host: host).last, SessionEndServer.Call(host: host, method: "GET", path: "/api/top", cookie: nil))
        XCTAssertEqual(server.calls(host: host).count, 2)

        let car = CarPlayController(app: model)
        XCTAssertEqual(car.episodes(for: .downloads), [downloaded])
        XCTAssertEqual(car.episodes(for: .queue), [queued])
        XCTAssertEqual(car.episodes(for: .starred), [downloaded])
        XCTAssertTrue(car.play(downloaded, scope: model.api.activityToken))
        XCTAssertTrue(model.playback.isPlaybackRequested)
        XCTAssertEqual(model.playback.currentEpisode, downloaded)
    }

    func testOfflineRelaunchKeepsSignInRequiredWithoutAnyRequest() async throws {
        let (first, _) = try await signedOut()
        quit(first)
        server.setOutage(.offline)

        let (model, _) = try launch()
        await model.start()

        XCTAssertTrue(server.calls(host: currentHost).isEmpty)
        XCTAssertEqual(credentials.writes, 0)
        try assertSignInRequired(model)
        XCTAssertEqual(model.playback.currentTime, 42)
        XCTAssertEqual(model.library.progress(for: downloaded)?.position, 77)
        XCTAssertNil(model.library.syncError)
        XCTAssertFalse(model.session.isLoading)
    }

    func testSigningInAsTheSameAccountResumesAndSendsPendingWorkWithoutPurging() async throws {
        let (model, _) = try await signedOut()
        let host = currentHost
        let media = mediaFile(downloaded, account: listener.id)
        let created = try FileManager.default.attributesOfItem(atPath: media.path)[.creationDate] as? Date

        await model.session.signIn(email: listener.email, code: "123456")
        await model.refresh()
        try await eventually { !model.library.syncPending && !model.stars.pending }

        XCTAssertNil(model.session.error)
        XCTAssertFalse(model.session.signInRequired)
        XCTAssertNil(model.session.signInNotice)
        XCTAssertEqual(model.session.verifiedAccountID, listener.id)
        XCTAssertEqual(credentials.value, "session-1")
        XCTAssertEqual(server.progress(listener.id)[42], 120)
        XCTAssertEqual(server.stars(listener.id), [41, 43])
        XCTAssertEqual(server.follows(listener.id), [9021, 9022])
        XCTAssertEqual(model.media.accountID, listener.id)
        XCTAssertEqual(model.media.downloadedEpisodes, [downloaded])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: media.path)[.creationDate] as? Date, created)
        XCTAssertEqual(model.playback.queue, [queued])
        XCTAssertEqual(model.playback.currentTime, 42)
        XCTAssertEqual(Set(model.stars.stars.map(\.id)), [41, 43])
        XCTAssertEqual(model.library.progress(for: queued)?.position, 120)
        let authenticated = server.calls(host: host).dropFirst().filter { $0.path != "/api/auth/email-login" }
        XCTAssertFalse(authenticated.isEmpty)
        XCTAssertTrue(authenticated.allSatisfy { $0.cookie == "session-1" })
    }

    func testSigningInAsAnotherAccountTakesTheAccountChangePath() async throws {
        let (model, _) = try await signedOut()

        await model.session.signIn(email: other.email, code: "123456")
        await model.refresh()
        try await eventually { model.stars.ready }

        XCTAssertEqual(model.session.user, other)
        XCTAssertFalse(model.session.signInRequired)
        XCTAssertEqual(model.media.accountID, other.id)
        XCTAssertTrue(model.media.downloadedEpisodes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads(listener.id).path))
        XCTAssertEqual(model.stars.accountID, other.id)
        XCTAssertTrue(model.stars.stars.isEmpty)
        XCTAssertTrue(model.playback.queue.isEmpty)
        XCTAssertTrue(model.library.podcasts.isEmpty)
        XCTAssertNil(server.progress(listener.id)[42])
        XCTAssertEqual(server.stars(listener.id), [41])
        XCTAssertEqual(try pendingProgress(listener.id), ["42"])
        XCTAssertEqual(try JSONDecoder().decode(User.self, from: Data(contentsOf: directory.appendingPathComponent("session.json"))), other)
    }

    func testSignOutFromSignInRequiredTakesTheVoluntaryPathWithoutAServerCall() async throws {
        let (model, _) = try await signedOut()
        let host = currentHost
        let calls = server.calls(host: host)

        await model.session.signOut()

        XCTAssertNil(model.session.user)
        XCTAssertFalse(model.session.signInRequired)
        XCTAssertNil(model.session.signInNotice)
        XCTAssertNil(model.api.accountID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session.json").path))
        XCTAssertNil(model.media.accountID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads(listener.id).path))
        XCTAssertNil(model.stars.accountID)
        XCTAssertTrue(model.playback.queue.isEmpty)
        XCTAssertEqual(try pendingProgress(listener.id), ["42"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.calls(host: host), calls)
    }

    func testServerFailureUpdateRefusalAndTransportFailureChangeNothing() async throws {
        let (first, _) = try await signedIn()
        quit(first)
        let outages: [SessionEndServer.Outage] = [
            .status(503, #"{"message":"Authentication unavailable"}"#),
            .status(426, #"{"code":"update_required","message":"Update Podcst to keep using this app"}"#),
            .offline,
        ]
        var position = 77.0
        for outage in outages {
            server.setOutage(outage)
            let (model, _) = try launch()
            model.playback.restore(queued, at: 42)
            await model.start()

            XCTAssertEqual(model.session.user, listener)
            XCTAssertFalse(model.session.signInRequired)
            XCTAssertNil(model.session.signInNotice)
            XCTAssertNil(model.session.verifiedAccountID)
            XCTAssertTrue(model.api.hasSession)
            XCTAssertEqual(credentials.value, "stored-session")
            XCTAssertEqual(credentials.deletes, 0)
            XCTAssertEqual(model.media.downloadedEpisodes, [downloaded])
            XCTAssertEqual(model.playback.queue, [queued])
            XCTAssertEqual(model.library.podcasts.map(\.title), ["Followed show"])
            XCTAssertEqual(model.stars.stars.map(\.id), [41])

            server.setOutage(nil)
            await model.refresh()
            XCTAssertEqual(model.session.verifiedAccountID, listener.id)
            XCTAssertFalse(model.api.updateRequired)
            XCTAssertEqual(model.library.progress(for: downloaded)?.position, position)

            server.setOutage(outage)
            position += 30
            model.library.saveProgress(PlaybackUpdate(episode: downloaded, position: position, completed: false))
            await model.library.flushProgress()
            XCTAssertFalse(model.session.signInRequired)
            XCTAssertEqual(credentials.value, "stored-session")
            XCTAssertTrue(model.library.syncPending)
            quit(model)
        }
    }

    func testSessionCheckRetriedAfterAnOfflineStartKeepsTheAccountWhenTheSessionHasEnded() async throws {
        let (first, _) = try await signedIn()
        quit(first)
        server.setOutage(.offline)
        let (model, _) = try launch()
        await model.start()
        let host = currentHost
        XCTAssertFalse(model.session.signInRequired)
        XCTAssertNil(model.session.verifiedAccountID)
        XCTAssertEqual(credentials.value, "stored-session")

        server.revokeAll()
        server.setOutage(nil)
        let attempted = server.calls(host: host).count
        await model.refresh()

        XCTAssertEqual(Array(server.calls(host: host).dropFirst(attempted)), [SessionEndServer.Call(host: host, method: "GET", path: "/api/auth/session", cookie: "stored-session")])
        XCTAssertTrue(model.session.signInRequired)
        XCTAssertEqual(model.session.signInNotice?.detail, detail)
        XCTAssertNil(credentials.value)
        XCTAssertEqual(model.media.downloadedEpisodes, [downloaded])
        XCTAssertEqual(model.playback.queue, [queued])
        XCTAssertEqual(model.library.podcasts.map(\.title), ["Followed show"])
        XCTAssertEqual(model.library.progress(for: downloaded)?.position, 77)
        XCTAssertTrue(model.stars.ready)
        XCTAssertEqual(model.stars.stars.map(\.id), [41])
        XCTAssertNil(model.library.syncError)
    }

    func testUnauthenticatedStateRouteDuringPlaybackEntersSignInRequired() async throws {
        let (model, transport) = try await signedIn()
        let host = currentHost
        let scope = model.api.activityToken
        model.playback.play(downloaded, at: 77)
        transport.emit(.ready(duration: 300))
        transport.emit(.playback(isPlaying: true))
        XCTAssertTrue(model.playback.isPlaying)
        let stops = transport.stops
        let pauses = transport.pauses

        server.revokeAll()
        model.library.saveProgress(PlaybackUpdate(episode: downloaded, position: 150, completed: false))
        await model.library.flushProgress()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(model.session.signInRequired)
        XCTAssertEqual(model.session.signInNotice?.title, "Sign in again")
        XCTAssertEqual(model.session.signInNotice?.detail, detail)
        XCTAssertNil(credentials.value)
        XCTAssertEqual(model.api.activityToken, scope)
        XCTAssertTrue(model.playback.isPlaying)
        XCTAssertTrue(model.playback.isPlaybackRequested)
        XCTAssertTrue(transport.hasSource)
        XCTAssertEqual(transport.stops, stops)
        XCTAssertEqual(transport.pauses, pauses)
        XCTAssertEqual(model.media.accountID, listener.id)
        XCTAssertEqual(model.media.downloadedEpisodes, [downloaded])
        XCTAssertEqual(model.library.podcasts.map(\.title), ["Followed show"])
        XCTAssertTrue(model.library.isSubscribed(followed))
        XCTAssertEqual(model.library.progress(for: downloaded)?.position, 150)
        XCTAssertTrue(model.library.syncPending)
        XCTAssertNil(model.library.syncError)
        XCTAssertTrue(model.stars.ready)
        XCTAssertEqual(model.stars.stars.map(\.id), [41])
        XCTAssertNotEqual(server.progress(listener.id)[41], 150)

        let settled = server.calls(host: host).count
        XCTAssertTrue(model.stars.star(saved))
        await model.refresh()
        await model.stars.retry()
        await model.library.flushProgress()
        transport.emit(.position(180))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.calls(host: host).count, settled)
        XCTAssertEqual(Set(model.stars.stars.map(\.id)), [41, 43])
        XCTAssertTrue(model.stars.pending)
        XCTAssertNil(model.stars.error)
        XCTAssertTrue(model.playback.isPlaying)
        let car = CarPlayController(app: model)
        XCTAssertEqual(car.episodes(for: .downloads), [downloaded])
        XCTAssertEqual(Set(car.episodes(for: .starred).compactMap(\.id)), [41, 43])
    }

    func testDeletionRecordAndRetiredBuildTakePrecedenceOverTheNotice() async throws {
        let (first, _) = try await signedOut()
        quit(first)
        try JSONEncoder().encode([AccountDeletion(accountId: listener.id)]).write(to: directory.appendingPathComponent("account-deletions.json"))

        let (model, _) = try launch()
        await model.start()
        XCTAssertTrue(model.session.signInRequired)
        XCTAssertTrue(model.deletion.blocked(listener.id))
        XCTAssertNil(model.session.signInNotice)
        XCTAssertEqual(model.session.signInPrompt?.detail, detail)
        XCTAssertFalse(model.session.accountWorkAllowed)

        await model.deletion.cancel(account: listener.id)
        XCTAssertTrue(model.deletion.records.isEmpty)
        XCTAssertTrue(model.session.signInRequired)
        XCTAssertEqual(model.session.signInNotice?.detail, detail)

        server.setOutage(.status(426, #"{"code":"update_required","message":"Update Podcst to keep using this app"}"#))
        let locale = "fixture-\(UUID())"
        _ = try? await model.api.refreshTop(locale: locale)
        XCTAssertTrue(model.api.updateRequired)
        XCTAssertTrue(model.session.signInRequired)
        XCTAssertNil(model.session.signInNotice)
        XCTAssertEqual(model.session.signInPrompt?.detail, detail)

        server.setOutage(nil)
        _ = try await model.api.refreshTop(locale: locale)
        XCTAssertFalse(model.api.updateRequired)
        XCTAssertEqual(model.session.signInNotice?.detail, detail)
        XCTAssertTrue(server.calls(host: currentHost).allSatisfy { $0.cookie == nil })
    }

    func testUnchangedCookieIsNotWrittenToTheKeychainAgain() async throws {
        server.renews = true
        let (model, _) = try launch()
        await model.start()

        XCTAssertEqual(model.session.verifiedAccountID, listener.id)
        XCTAssertEqual(server.calls(host: currentHost).first?.path, "/api/auth/session")
        XCTAssertEqual(credentials.writes, 0)
        XCTAssertEqual(credentials.deletes, 0)
        XCTAssertEqual(credentials.value, "stored-session")

        await model.session.signIn(email: listener.email, code: "123456")
        XCTAssertEqual(credentials.writes, 1)
        XCTAssertEqual(credentials.value, "session-1")
        await model.refresh()
        XCTAssertEqual(credentials.writes, 1)
    }

    func testUnreadableCredentialIsLeftInPlaceAndRecoversAtTheNextStart() async throws {
        credentials.locked = true
        let (first, _) = try launch()
        await first.start()

        XCTAssertTrue(first.session.signInRequired)
        XCTAssertEqual(first.session.signInNotice?.detail, detail)
        XCTAssertEqual(first.media.accountID, listener.id)
        XCTAssertTrue(server.calls(host: currentHost).isEmpty)
        XCTAssertEqual(credentials.writes, 0)
        XCTAssertEqual(credentials.deletes, 0)
        XCTAssertEqual(credentials.value, "stored-session")
        quit(first)

        credentials.locked = false
        let (model, _) = try launch()
        await model.start()
        XCTAssertFalse(model.session.signInRequired)
        XCTAssertEqual(model.session.verifiedAccountID, listener.id)
        XCTAssertEqual(server.calls(host: currentHost).first?.cookie, "stored-session")
        XCTAssertEqual(credentials.writes, 0)
        XCTAssertEqual(credentials.deletes, 0)
    }

    func testCatalogueRefusalWithoutACredentialKeepsCachedAccountData() async throws {
        let (model, _) = try await signedOut()
        let host = currentHost
        var hidden = Podcast(id: 7001, feed: "https://example.test/private.xml", title: "Private show", isPrivate: true)
        hidden.episodes = [Episode(id: 7002, podcastId: 7001, guid: "private", feed: hidden.feed, title: "Private episode", file: EpisodeFile(url: "https://example.test/private.mp3"), isPrivate: true)]
        model.api.retainPodcast(hidden, followed: true)
        defer { model.api.invalidatePodcast(id: 7001) }

        do { _ = try await model.api.podcast(id: 7001); XCTFail("A hidden podcast was served without a credential") }
        catch { XCTAssertFalse(error is APIError) }
        XCTAssertEqual(model.api.cachedPodcast(id: 7001, feed: hidden.feed)?.episodes.map(\.id), [7002])

        let store = PodcastDetailStore()
        await store.load(hidden, api: model.api)
        XCTAssertFalse(store.unavailable)
        XCTAssertEqual(store.podcast?.title, "Private show")
        XCTAssertEqual(store.episodes.map(\.id), [7002])
        XCTAssertEqual(model.api.cachedPodcast(id: 7001, feed: hidden.feed)?.episodes.map(\.id), [7002])
        let lookups = server.calls(host: host).dropFirst()
        XCTAssertFalse(lookups.isEmpty)
        XCTAssertTrue(lookups.allSatisfy { $0.cookie == nil && $0.path.hasPrefix("/api/feed") })
    }

    private var currentHost: String { "launch-\(launches).session-end.example.test" }

    private func launch() throws -> (AppModel, SessionEndTransport) {
        launches += 1
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionEndURLProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://\(currentHost)")!, session: URLSession(configuration: configuration), keychain: credentials, defaults: defaults)
        let transport = SessionEndTransport()
        let model = AppModel(api: api, directory: directory, defaults: defaults, transport: transport, integratesWithSystem: false, monitorsConnectivity: false, downloadConfiguration: configuration)
        addTeardownBlock { await MainActor.run { model.playback.shutdown() } }
        return (model, transport)
    }

    private func quit(_ model: AppModel) {
        model.playback.shutdown()
    }

    private func signedIn() async throws -> (AppModel, SessionEndTransport) {
        try seedDownload(downloaded, account: listener.id)
        let (model, transport) = try launch()
        model.playback.restore(queued, at: 42)
        await model.start()
        XCTAssertEqual(model.session.verifiedAccountID, listener.id)
        XCTAssertEqual(model.library.podcasts.map(\.title), ["Followed show"])
        XCTAssertEqual(model.stars.stars.map(\.id), [41])
        XCTAssertEqual(model.library.progress(for: downloaded)?.position, 77)
        XCTAssertEqual(model.media.downloadedEpisodes, [downloaded])
        return (model, transport)
    }

    private func signedOut() async throws -> (AppModel, SessionEndTransport) {
        let (first, _) = try await signedIn()
        server.setOutage(.offline)
        first.library.saveProgress(PlaybackUpdate(episode: queued, position: 120, completed: false))
        XCTAssertTrue(first.stars.star(saved))
        await first.library.toggleSubscription(discovered)
        try await Task.sleep(for: .milliseconds(100))
        await first.library.flushProgress()
        await first.stars.refresh()
        XCTAssertTrue(first.library.syncPending)
        XCTAssertTrue(first.stars.pending)
        quit(first)
        server.revokeAll()
        server.setOutage(nil)
        let (model, transport) = try launch()
        await model.start()
        return (model, transport)
    }

    private func assertSignInRequired(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(model.session.user, listener, file: file, line: line)
        XCTAssertTrue(model.session.signInRequired, file: file, line: line)
        XCTAssertNil(model.session.verifiedAccountID, file: file, line: line)
        XCTAssertEqual(model.session.signInNotice?.title, "Sign in again", file: file, line: line)
        XCTAssertEqual(model.session.signInNotice?.detail, detail, file: file, line: line)
        XCTAssertFalse(model.api.hasSession, file: file, line: line)
        XCTAssertEqual(model.api.accountID, listener.id, file: file, line: line)
        XCTAssertTrue(model.session.accountWorkAllowed, file: file, line: line)
        XCTAssertEqual(model.media.accountID, listener.id, file: file, line: line)
        XCTAssertEqual(model.media.downloadedEpisodes, [downloaded], file: file, line: line)
        XCTAssertNotNil(model.media.status(for: downloaded).downloadedBytes, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mediaFile(downloaded, account: listener.id).path), file: file, line: line)
        XCTAssertEqual(model.playback.queue, [queued], file: file, line: line)
        XCTAssertEqual(model.stars.accountID, listener.id, file: file, line: line)
        XCTAssertTrue(model.stars.ready, file: file, line: line)
        XCTAssertEqual(Set(model.stars.stars.map(\.id)), [41, 43], file: file, line: line)
        XCTAssertTrue(model.stars.pending, file: file, line: line)
        XCTAssertEqual(model.library.podcasts.map(\.title), ["Followed show"], file: file, line: line)
        XCTAssertTrue(model.library.isSubscribed(followed), file: file, line: line)
        XCTAssertTrue(model.library.isSubscribed(discovered), file: file, line: line)
        XCTAssertEqual(model.library.progress(for: queued)?.position, 120, file: file, line: line)
        XCTAssertTrue(model.library.syncPending, file: file, line: line)
        XCTAssertEqual(try pendingProgress(listener.id), ["42"], file: file, line: line)
    }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The expected state was not reached", file: file, line: line)
    }

    private func downloads(_ account: String?) -> URL {
        directory.appendingPathComponent("Media/downloads/\(MediaKey.scope(account))", isDirectory: true)
    }

    private func mediaFile(_ episode: Episode, account: String?) -> URL {
        downloads(account).appendingPathComponent(MediaKey(accountID: account, episode: episode).rawValue, isDirectory: true).appendingPathComponent("complete/media")
    }

    private func seedDownload(_ episode: Episode, account: String?) throws {
        let folder = downloads(account).appendingPathComponent(MediaKey(accountID: account, episode: episode).rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(MediaDownloadRecord(episode: episode, intent: .paused)).write(to: folder.appendingPathComponent("transfer.json"))
        let temporary = folder.appendingPathComponent("download")
        try Data(repeating: 0, count: Int(DownloadedMediaFile.minimumBytes)).write(to: temporary)
        let response = HTTPURLResponse(url: try XCTUnwrap(episode.audioURL), statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": String(DownloadedMediaFile.minimumBytes), "Content-Type": "audio/mpeg"])
        _ = try DownloadedMediaFile.install(from: temporary, response: response, in: folder.appendingPathComponent("complete", isDirectory: true))
    }

    private func pendingProgress(_ account: String) throws -> [String] {
        let data = try Data(contentsOf: directory.appendingPathComponent("Progress/durable-state-v1.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let stream = try XCTUnwrap(((root["accounts"] as? [String: [String: Any]])?[account])?["progress"] as? [String: Any])
        let frozen = ((stream["flight"] as? [String: Any])?["changes"] as? [[String: Any]]) ?? []
        let waiting = (stream["queued"] as? [[String: Any]]) ?? []
        return (frozen + waiting).compactMap { $0["episodeId"] as? String }
    }
}

@MainActor
private final class SessionEndCredentials: SessionCredentialStore {
    private(set) var value: String?
    private(set) var writes = 0
    private(set) var deletes = 0
    var locked = false

    init(value: String?) { self.value = value }
    func read() -> String? { locked ? nil : value }
    func write(_ value: String) { writes += 1; self.value = value }
    func delete() { deletes += 1; value = nil }
}

@MainActor
private final class SessionEndTransport: PlaybackTransport {
    var onUpdate: (@MainActor (PlaybackTransportUpdate) -> Void)?
    var hasSource = false
    var position: TimeInterval = 0
    private(set) var stops = 0
    private(set) var pauses = 0
    private var generation = UUID()

    func load(source: PlaybackSource, at position: TimeInterval, generation: UUID) {
        self.position = position
        self.generation = generation
        hasSource = true
    }

    func play(atRate rate: Double) {}
    func pause() { pauses += 1 }
    func setRate(_ rate: Double) {}
    func setEffects(_ effects: AudioEffects) {}
    func seek(to position: TimeInterval, generation: UUID) { self.position = position; self.generation = generation }
    func emit(_ event: PlaybackTransportEvent) { onUpdate?(.init(generation: generation, event: event)) }
    func stop() { stops += 1; hasSource = false }
    func shutdown() { hasSource = false }
}

private final class SessionEndServer: @unchecked Sendable {
    struct Call: Equatable {
        let host: String
        let method: String
        let path: String
        let cookie: String?
    }

    enum Outage {
        case offline
        case status(Int, String)
    }

    struct Reply {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]
    }

    private struct Account {
        var positions: [Int: (seconds: Int, completed: Bool, revision: Int)] = [:]
        var progressRevision = 0
        var follows: [Int] = []
        var followRevision = 0
        var stars: [Int] = []
        var listRevision = 0
    }

    private static let generation = "17adbd84-d0e4-4e2d-ad9f-b084efee3211"
    private static let list = "0c339753-cb50-477c-843e-e641b414a060"
    private static var freshness: [String: Any] { ["content": "cached", "state": "fresh", "checkedAtMs": 1_791_499_200_000, "retryAtMs": NSNull()] }

    private let lock = NSLock()
    private var users: [User] = []
    private var sessions: [String: String] = [:]
    private var accounts: [String: Account] = [:]
    private var issued = 0
    private var outage: Outage?
    private var log: [Call] = []
    private var renewing = false

    var renews: Bool {
        get { locked { renewing } }
        set { locked { renewing = newValue } }
    }

    func reset(users: [User], sessions: [String: String]) {
        locked {
            self.users = users
            self.sessions = sessions
            accounts = [:]
            issued = 0
            outage = nil
            log = []
            renewing = false
        }
    }

    func seed(account: String, follows: [Int], stars: [Int], positions: [Int: Int]) {
        locked {
            var state = Account()
            state.follows = follows
            state.followRevision = follows.isEmpty ? 0 : 1
            state.stars = stars
            state.listRevision = stars.isEmpty ? 0 : 1
            state.progressRevision = positions.isEmpty ? 0 : 1
            state.positions = positions.mapValues { ($0, false, 1) }
            accounts[account] = state
        }
    }

    func revokeAll() { locked { sessions = [:] } }
    func setOutage(_ outage: Outage?) { locked { self.outage = outage } }
    func calls(host: String) -> [Call] { locked { log.filter { $0.host == host } } }
    func progress(_ account: String) -> [Int: Int] { locked { (accounts[account]?.positions ?? [:]).mapValues { $0.seconds } } }
    func stars(_ account: String) -> [Int] { locked { (accounts[account]?.stars ?? []).sorted() } }
    func follows(_ account: String) -> [Int] { locked { (accounts[account]?.follows ?? []).sorted() } }

    func respond(to request: URLRequest, body: Data) -> Reply? {
        lock.lock()
        defer { lock.unlock() }
        let url = request.url!
        let cookie = request.value(forHTTPHeaderField: "Cookie").map { String($0.dropFirst("session=".count)) }
        let method = request.httpMethod ?? "GET"
        log.append(Call(host: url.host ?? "", method: method, path: url.path, cookie: cookie))
        switch outage {
        case .offline: return nil
        case .status(let status, let text): return Reply(status: status, body: Data(text.utf8))
        case nil: break
        }
        let account = cookie.flatMap { sessions[$0] }
        switch (method, url.path) {
        case ("GET", "/api/auth/session"):
            guard let cookie, let user = users.first(where: { $0.id == account }) else { return json(["user": NSNull()]) }
            let profile: [String: Any] = ["id": user.id, "email": user.email, "name": NSNull(), "image": NSNull(), "hasPasskey": false]
            return json(["user": profile], headers: renewing ? ["Set-Cookie": "session=\(cookie); Path=/; HttpOnly"] : [:])
        case ("POST", "/api/auth/email-login"):
            let email = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["email"] as? String
            guard let user = users.first(where: { $0.email == email }) else { return json(["message": "Invalid or expired code"], status: 400) }
            if let cookie { sessions[cookie] = nil }
            issued += 1
            sessions["session-\(issued)"] = user.id
            return json(["verified": true], headers: ["Set-Cookie": "session=session-\(issued); Path=/; HttpOnly"])
        case ("POST", "/api/auth/logout"):
            if let cookie { sessions[cookie] = nil }
            return json(["success": true])
        case ("GET", "/api/top"):
            return json([Any]())
        default:
            guard ["/api/progress", "/api/subscriptions", "/api/lists", "/api/account"].contains(where: url.path.hasPrefix) else {
                return json(["message": "Podcast not found"], status: 404)
            }
            guard let account else { return json(["code": "unauthenticated", "message": "Unauthorized"], status: 401) }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
            var state = accounts[account] ?? Account()
            let reply = respond(method: method, path: url.path, query: query, body: body, account: account, state: &state)
            accounts[account] = state
            return reply
        }
    }

    private func respond(method: String, path: String, query: [String: String], body: Data, account: String, state: inout Account) -> Reply {
        func scoped(_ fields: [String: Any]) -> Reply {
            var object: [String: Any] = ["protocol": 1, "accountId": account, "generation": Self.generation]
            for (name, value) in fields { object[name] = value }
            return json(object)
        }
        switch (method, path) {
        case ("GET", "/api/account"):
            let preferences: [String: Any] = ["speed": 1, "volumeBoost": false, "trimSilence": false]
            return json(["createdAt": NSNull(), "passkeys": [Any](), "preferences": preferences])
        case ("GET", "/api/progress") where query["view"] == "state":
            let ids = (query["episodeIds"] ?? "").split(separator: ",").compactMap { Int($0) }
            var items: [[String: Any]] = []
            for id in ids {
                var item: [String: Any] = ["episodeId": String(id), "progress": NSNull()]
                if let saved = state.positions[id] {
                    let progress: [String: Any] = ["positionSeconds": saved.seconds, "completed": saved.completed, "revision": String(saved.revision), "updatedAtMs": NSNull()]
                    item["progress"] = progress
                }
                items.append(item)
            }
            return scoped(["revision": String(state.progressRevision), "items": items])
        case ("GET", "/api/progress"):
            return Reply(body: Data("null".utf8))
        case ("PUT", "/api/progress"):
            guard let batch = try? JSONDecoder().decode(StateBatch<StateProgressChange>.self, from: body) else { return json(["code": "invalid_request", "message": "Invalid"], status: 400) }
            var results: [[String: Any]] = []
            for change in batch.changes {
                let id = change.episodeId.number
                state.progressRevision += 1
                state.positions[id] = (change.positionSeconds, change.completed ?? state.positions[id]?.completed ?? false, state.progressRevision)
                results.append(["episodeId": change.episodeId.value, "status": "applied"])
            }
            return scoped(["clientId": batch.clientId, "sequence": batch.sequence.value, "revision": String(state.progressRevision), "results": results])
        case ("GET", "/api/subscriptions") where query["view"] == "membership":
            var items: [[String: Any]] = []
            for id in state.follows {
                items.append(["podcastId": String(id), "revision": String(max(1, state.followRevision)), "followedAtMs": NSNull(), "availability": "available"])
            }
            return scoped(["revision": String(state.followRevision), "items": items])
        case ("GET", "/api/subscriptions"):
            var podcasts: [[String: Any]] = []
            for id in state.follows {
                let known = id == 9021
                let episodes: [Any] = known ? [Self.episode(41)] : []
                podcasts.append(["freshness": Self.freshness, "id": String(id), "feed": known ? "https://example.test/feed" : "https://example.test/discovered", "title": known ? "Followed show" : "Discovered show", "author": "Author", "cover": "", "explicit": false, "episodes": episodes])
            }
            return json(podcasts)
        case ("POST", "/api/subscriptions"):
            guard let batch = try? JSONDecoder().decode(StateBatch<StateFollowChange>.self, from: body) else { return json(["code": "invalid_request", "message": "Invalid"], status: 400) }
            var results: [[String: Any]] = []
            for change in batch.changes {
                let id = change.podcastId.number
                state.followRevision += 1
                state.follows.removeAll { $0 == id }
                if change.followed { state.follows.append(id) }
                results.append(["podcastId": change.podcastId.value, "status": "applied"])
            }
            return scoped(["clientId": batch.clientId, "sequence": batch.sequence.value, "revision": String(state.followRevision), "results": results])
        case ("GET", "/api/lists"):
            let list: [String: Any] = ["id": Self.list, "kind": "starred", "name": NSNull(), "revision": String(state.listRevision), "itemCount": state.stars.count]
            return scoped(["lists": [list]])
        case ("GET", "/api/lists/\(Self.list)/items"):
            let hydrated = query["view"] == "episodes"
            var items: [[String: Any]] = []
            for id in state.stars {
                var item: [String: Any] = ["episodeId": String(id), "addedAt": id, "availability": "available"]
                if hydrated {
                    item["episode"] = Self.episode(id)
                    item["freshness"] = Self.freshness
                }
                items.append(item)
            }
            var page: [String: Any] = ["listId": Self.list, "revision": String(state.listRevision), "items": items]
            if hydrated { page["nextCursor"] = NSNull() }
            return scoped(page)
        case ("POST", "/api/lists/\(Self.list)/changes"):
            guard let batch = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let changes = batch["changes"] as? [[String: String]] else { return json(["code": "invalid_request", "message": "Invalid"], status: 400) }
            var results: [[String: Any]] = []
            for change in changes {
                guard let id = change["episodeId"].flatMap({ Int($0) }) else { continue }
                state.stars.removeAll { $0 == id }
                if change["op"] == "add" { state.stars.append(id) }
                results.append(["episodeId": String(id), "status": "applied"])
            }
            state.listRevision += 1
            return scoped(["clientId": batch["clientId"] ?? "", "sequence": batch["sequence"] ?? "", "listId": Self.list, "revision": String(state.listRevision), "results": results])
        default:
            return json(["message": "Not found"], status: 404)
        }
    }

    private static func episode(_ id: Int) -> [String: Any] {
        let name = [41: "downloaded", 42: "queued", 43: "saved"][id] ?? "episode-\(id)"
        return ["id": String(id), "podcastId": "9021", "guid": name, "feed": "https://example.test/feed", "podcastTitle": "Followed show", "title": name.capitalized, "explicit": false, "duration": 300, "file": ["url": "https://example.test/\(name).mp3"]]
    }

    private func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> Reply {
        Reply(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), headers: headers)
    }

    private func locked<Value>(_ work: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }
}

private final class SessionEndURLProtocol: URLProtocol {
    static let server = SessionEndServer()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
        }
        guard let reply = Self.server.respond(to: request, body: body) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers.merging(["Content-Type": "application/json"]) { header, _ in header })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
