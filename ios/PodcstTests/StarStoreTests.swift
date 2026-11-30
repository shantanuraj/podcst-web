import XCTest
@testable import Podcst

@MainActor
final class StarStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testSharedOutboxTransitions() throws {
        struct Vectors: Decodable {
            struct Scenario: Decodable {
                struct Step: Decodable {
                    var op: String
                    var episodeId: Int?
                    var accountId: String?
                    var ids: [Int]
                    var pending: Bool
                }
                var name: String
                var steps: [Step]
            }
            var scenarios: [Scenario]
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("contracts/fixtures/sync/star-outbox.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
        for scenario in vectors.scenarios {
            let folder = directory.appendingPathComponent(UUID().uuidString)
            var stars = StarStore(directory: folder)
            for step in scenario.steps {
                switch step.op {
                case "restart": stars = StarStore(accountID: step.accountId, directory: folder)
                case "account": try stars.switchAccount(to: step.accountId)
                case "add": XCTAssertTrue(stars.star(starEpisode(try XCTUnwrap(step.episodeId))))
                case "remove": XCTAssertTrue(stars.remove(id: try XCTUnwrap(step.episodeId)))
                default: XCTFail("Unknown vector operation")
                }
                XCTAssertEqual(stars.stars.map(\.id), step.ids, scenario.name)
                XCTAssertEqual(stars.pending, step.pending, scenario.name)
            }
        }
    }

    func testCanonicalStarsPersistOrderAndRejectMissingIDs() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let stars = StarStore(directory: directory, now: { clock })
        let first = starEpisode(1)
        let second = starEpisode(2)
        XCTAssertTrue(stars.star(first))
        clock += 60
        XCTAssertTrue(stars.star(second))
        var renamed = first
        renamed.title = "Renamed"
        renamed.feed = "https://changed.example.invalid/rss"
        stars.star(renamed)
        XCTAssertEqual(stars.episodes, [second, renamed])
        XCTAssertEqual(stars.stars.last?.starredAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(StarStore(directory: directory).stars, stars.stars)
        var invalid = first
        invalid.id = nil
        XCTAssertFalse(stars.star(invalid))
        XCTAssertFalse(stars.contains(invalid))
        XCTAssertTrue(stars.toggle(renamed))
        XCTAssertEqual(StarStore(directory: directory).episodes, [second])
    }

    func testGuestMergeIsConsumedOnceAndPendingWorkSurvivesAccountChanges() throws {
        let stars = StarStore(directory: directory)
        stars.star(starEpisode(1))
        try stars.switchAccount(to: "owner")
        XCTAssertEqual(stars.episodes.map(\.id), [1])
        XCTAssertTrue(stars.pending)
        stars.unstar(starEpisode(1))
        stars.star(starEpisode(2))
        try stars.switchAccount(to: nil)
        XCTAssertTrue(stars.stars.isEmpty)
        stars.star(starEpisode(3))
        try stars.switchAccount(to: "other")
        XCTAssertEqual(stars.stars.map(\.id), [3])
        try stars.switchAccount(to: "owner")
        XCTAssertEqual(stars.stars.map(\.id), [2])
        XCTAssertNil(stars.stars.first?.episode)
        XCTAssertTrue(stars.pending)
        let persisted = StarStore(accountID: "owner", directory: directory)
        XCTAssertEqual(persisted.stars.map(\.id), [2])
        XCTAssertFalse(try String(contentsOf: directory.appendingPathComponent("lists-v1.json"), encoding: .utf8).contains("Episode 2"))
    }

    func testFailedPersistenceDoesNotReportSavedOrConsumeGuestWork() throws {
        var failing = false
        let stars = StarStore(directory: directory, save: { data, url in
            if failing { throw URLError(.cannotWriteToFile) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        })
        stars.star(starEpisode(1))
        failing = true
        XCTAssertFalse(stars.star(starEpisode(2)))
        XCTAssertEqual(stars.stars.map(\.id), [1])
        XCTAssertThrowsError(try stars.switchAccount(to: "owner"))
        XCTAssertEqual(StarStore(directory: directory).stars.map(\.id), [1])
        XCTAssertTrue(StarStore(accountID: "owner", directory: directory).stars.isEmpty)
        failing = false
        try stars.switchAccount(to: "owner")
        XCTAssertEqual(stars.stars.map(\.id), [1])
        XCTAssertTrue(StarStore(directory: directory).stars.isEmpty)
    }

    func testLostAcknowledgementReplaysExactlyWithoutRestoringRemoteRemoval() async throws {
        let offline = StarStore(accountID: "owner", directory: directory)
        offline.star(starEpisode(1))
        let api = StarServer()
        api.loseReply = true
        let first = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await first.refresh()
        XCTAssertTrue(first.pending)
        XCTAssertEqual(api.sent.count, 1)
        api.members.items = []
        api.members.revision = "2"
        let restored = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await restored.refresh()
        XCTAssertEqual(api.sent.count, 2)
        XCTAssertEqual(api.sent[0], api.sent[1])
        XCTAssertTrue(restored.stars.isEmpty)
        XCTAssertFalse(restored.pending)
    }

    func testAcknowledgementSurvivesSnapshotFailureAndRestart() async {
        let offline = StarStore(accountID: "owner", directory: directory)
        offline.star(starEpisode(1))
        let api = StarServer()
        api.failSnapshot = true
        let first = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await first.refresh()
        XCTAssertEqual(first.stars.map(\.id), [1])
        XCTAssertTrue(first.pending)
        api.failSnapshot = false
        let restored = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await restored.refresh()
        XCTAssertEqual(api.sent.count, 1)
        XCTAssertFalse(restored.pending)
        XCTAssertEqual(restored.episodes.map(\.id), [1])
    }

    func testServerFencesStopTheStreamAcrossRelaunch() async throws {
        for code in ["sequence_conflict", "recovery_required", "account_mismatch"] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
            let api = StarServer()
            api.failure = APIError(statusCode: 200, message: "State stream is blocked", code: code)
            let first = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
            await first.refresh()
            XCTAssertTrue(first.pending)
            XCTAssertNotNil(first.error)
            XCTAssertEqual(try savedScope()["blocked"] as? String, code)
            api.failure = nil
            let restored = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
            await restored.refresh()
            XCTAssertEqual(api.sent.count, 1)
            XCTAssertTrue(restored.pending)
            XCTAssertNotNil(restored.error)
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testRefusalsThatAreNotFencesRetryTheIdenticalBatchAndPersistNothing() async throws {
        let refusals: [Error] = [
            APIError(statusCode: 400, message: "Invalid list changes", code: "invalid_request"),
            APIError(statusCode: 403, message: "Request not permitted", code: "request_forbidden"),
            APIError(statusCode: 404, message: "Not found", code: "not_found"),
            APIError(statusCode: 413, message: "State request too large", code: "request_too_large"),
            APIError(statusCode: 426, message: "Update Podcst to keep using this app", code: "update_required"),
            APIError(statusCode: 409, message: "Conflict"),
            APIError(statusCode: 422, message: "State change refused", code: "x-future"),
            DurableStateFailure.protocolViolation,
            URLError(.timedOut),
        ]
        for refusal in refusals {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
            let api = StarServer()
            api.failure = refusal
            var clock = Date(timeIntervalSince1970: 1_000)
            let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api, now: { clock })
            await stars.refresh()
            XCTAssertEqual(api.sent.count, 1, "\(refusal)")
            XCTAssertTrue(stars.pending)
            XCTAssertTrue(stars.ready)
            XCTAssertEqual(stars.stars.map(\.id), [1])
            XCTAssertNotNil(stars.error)
            XCTAssertNil(try savedScope()["blocked"])
            XCTAssertNotNil(try savedScope()["flight"])
            api.failure = nil
            await stars.refresh()
            XCTAssertEqual(api.sent.count, 1)
            clock += 2
            await stars.poll()
            XCTAssertEqual(api.sent.count, 2)
            XCTAssertEqual(api.sent[0], api.sent[1])
            XCTAssertFalse(stars.pending)
            XCTAssertNil(stars.error)
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testRetryBacksOffAndHonoursServerAdvice() async {
        StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
        let api = StarServer()
        api.failure = APIError(statusCode: 503, message: "State unavailable", code: "unavailable")
        var clock = Date(timeIntervalSince1970: 1_000)
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api, now: { clock })
        for (wait, sent) in [(0.0, 1), (1.5, 1), (0.5, 2), (3.5, 2), (0.5, 3), (7.5, 3), (0.5, 4)] {
            clock += wait
            await stars.poll()
            XCTAssertEqual(api.sent.count, sent)
        }
        api.failure = APIError(statusCode: 429, message: "Too many requests", code: "rate_limited", retryAfter: 120)
        clock += 16
        await stars.poll()
        XCTAssertEqual(api.sent.count, 5)
        api.failure = nil
        clock += 119
        await stars.poll()
        XCTAssertEqual(api.sent.count, 5)
        clock += 1
        await stars.poll()
        XCTAssertEqual(api.sent.count, 6)
        XCTAssertTrue(api.sent.allSatisfy { $0 == api.sent[0] })
        XCTAssertFalse(stars.pending)
    }

    func testIdleRefreshFollowsTheContractCadence() async {
        let api = StarServer()
        var clock = Date(timeIntervalSince1970: 1_000)
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api, now: { clock })
        await stars.poll()
        XCTAssertEqual(api.reads, 1)
        clock += ClientRules.current.sync.idleRefreshSeconds - 1
        await stars.poll()
        XCTAssertEqual(api.reads, 1)
        clock += 1
        await stars.poll()
        XCTAssertEqual(api.reads, 2)
    }

    private func savedScope() throws -> [String: Any] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("lists-v1.json"))) as? [String: Any])
        return try XCTUnwrap(root[MediaKey.scope("owner")] as? [String: Any])
    }

    func testTerminalFailuresDoNotKeepOptimisticSuccess() async {
        StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
        let api = StarServer()
        api.notFound = true
        api.failSnapshot = true
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await stars.refresh()
        XCTAssertTrue(stars.stars.isEmpty)
        XCTAssertNotNil(stars.error)
        XCTAssertTrue(stars.pending)
        api.failSnapshot = false
        let restored = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await restored.refresh()
        XCTAssertTrue(restored.stars.isEmpty)
        XCTAssertFalse(restored.pending)
        XCTAssertNotNil(restored.error)
    }

    func testUnavailableMembershipsInvalidateMetadataAtTheSameRevision() async {
        StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
        let api = StarServer()
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await stars.refresh()
        XCTAssertEqual(stars.episodes.map(\.id), [1])
        api.members.items[0].availability = .unavailable
        await stars.refresh()
        XCTAssertEqual(stars.stars.map(\.id), [1])
        XCTAssertTrue(stars.episodes.isEmpty)
        XCTAssertTrue(StarStore(accountID: "owner", directory: directory).episodes.isEmpty)
    }

    func testStaleSnapshotsCannotRetireAcknowledgedWork() async {
        StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
        let api = StarServer()
        api.snapshotRevision = "0"
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await stars.refresh()
        XCTAssertTrue(stars.pending)
        XCTAssertEqual(stars.stars.map(\.id), [1])
        api.snapshotRevision = nil
        let restored = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await restored.refresh()
        XCTAssertFalse(restored.pending)
        XCTAssertEqual(api.sent.count, 1)
    }

    func testRapidToggleIsQueuedBehindFrozenWork() async {
        StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
        let api = StarServer()
        let arrived = expectation(description: "Frozen batch sent")
        var release: CheckedContinuation<Void, Never>?
        api.beforeChange = {
            arrived.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        let sending = Task { await stars.refresh() }
        await fulfillment(of: [arrived], timeout: 2)
        XCTAssertTrue(stars.unstar(starEpisode(1)))
        api.beforeChange = nil
        release?.resume()
        await sending.value
        XCTAssertEqual(api.sent.map(\.sequence), ["1", "2"])
        XCTAssertEqual(api.sent[0].changes, [ListChange(op: .add, episodeId: 1)])
        XCTAssertEqual(api.sent[1].changes, [ListChange(op: .remove, episodeId: 1)])
        XCTAssertTrue(stars.stars.isEmpty)
    }

    func testLateSnapshotCannotEnterAnotherAccount() async throws {
        let api = StarServer()
        api.members.items = [ListMembership(episodeId: 1, addedAt: 1, availability: .available)]
        let arrived = expectation(description: "Snapshot requested")
        var release: CheckedContinuation<Void, Never>?
        api.beforeSnapshot = {
            arrived.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        let loading = Task { await stars.refresh() }
        await fulfillment(of: [arrived], timeout: 2)
        try stars.switchAccount(to: "other")
        release?.resume()
        await loading.value
        XCTAssertEqual(stars.accountID, "other")
        XCTAssertTrue(stars.stars.isEmpty)
        XCTAssertTrue(api.sent.isEmpty)
    }

    func testUnconfirmedAccountCannotClaimGuestStarsOrSendAccountWork() async throws {
        StarStore(directory: directory).star(starEpisode(1))
        let api = StarServer()
        api.user = "other"
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await stars.refresh()
        XCTAssertTrue(api.sent.isEmpty)
        XCTAssertFalse(stars.ready)
        XCTAssertEqual(StarStore(directory: directory).stars.map(\.id), [1])
    }

    func testSessionChangeMustFinishBeforeTheNewScopeIsVisibleOrSends() async throws {
        let api = StarServer()
        let stars = StarStore(directory: directory, api: api, authority: api)
        stars.star(starEpisode(1))
        api.changingSession = true
        try stars.switchAccount(to: "owner", activate: false)
        await stars.refresh()
        XCTAssertFalse(stars.ready)
        XCTAssertTrue(stars.stars.isEmpty)
        XCTAssertTrue(api.sent.isEmpty)
        stars.resume(accountID: "other")
        await stars.refresh()
        XCTAssertFalse(stars.ready)
        XCTAssertTrue(api.sent.isEmpty)
        api.changingSession = false
        stars.resume(accountID: "owner")
        await stars.refresh()
        XCTAssertTrue(stars.ready)
        XCTAssertEqual(stars.stars.map(\.id), [1])
    }

    func testSuspendedGuestStarsStayHiddenUntilResumed() async {
        let api = StarServer()
        let stars = StarStore(directory: directory, api: api, authority: api)
        stars.star(starEpisode(1))
        stars.suspend()
        await stars.refresh()
        XCTAssertFalse(stars.ready)
        XCTAssertTrue(stars.stars.isEmpty)
        stars.resume(accountID: nil)
        XCTAssertTrue(stars.ready)
        XCTAssertEqual(stars.stars.map(\.id), [1])
        XCTAssertTrue(api.sent.isEmpty)
    }

    func testSessionEndKeepsStarredVisibleAndSendsTheExactBatchAfterSignIn() async {
        StarStore(accountID: "owner", directory: directory).star(starEpisode(1))
        let api = StarServer()
        api.status = 401
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await stars.refresh()
        XCTAssertFalse(api.signedIn)
        XCTAssertTrue(stars.ready)
        XCTAssertEqual(stars.stars.map(\.id), [1])
        XCTAssertEqual(stars.episodes.map(\.id), [1])
        XCTAssertTrue(stars.pending)
        XCTAssertNil(stars.error)
        XCTAssertTrue(StarStore(directory: directory).stars.isEmpty)
        api.status = nil
        let reads = api.reads
        XCTAssertTrue(stars.star(starEpisode(2)))
        await stars.retry()
        XCTAssertEqual(api.sent.count, 1)
        XCTAssertEqual(api.reads, reads)

        let relaunched = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        XCTAssertEqual(Set(relaunched.stars.map(\.id)), [1, 2])
        await relaunched.refresh()
        XCTAssertTrue(relaunched.ready)
        XCTAssertEqual(Set(relaunched.stars.map(\.id)), [1, 2])
        XCTAssertEqual(api.sent.count, 1)
        XCTAssertEqual(api.reads, reads)

        api.signedIn = true
        await relaunched.refresh()
        XCTAssertEqual(api.sent.count, 3)
        XCTAssertEqual(api.sent[0], api.sent[1])
        XCTAssertEqual(api.sent[2].changes, [ListChange(op: .add, episodeId: 2)])
        XCTAssertFalse(relaunched.pending)
        XCTAssertEqual(Set(relaunched.stars.map(\.id)), [1, 2])
    }

    func testNumericFrozenBridgeRetainsSourceAndAcceptedAckAcrossConversionFailure() async throws {
        let api = StarServer()
        let offline = StarStore(accountID: "owner", directory: directory)
        offline.star(starEpisode(1))
        api.failSnapshot = true
        await StarStore(accountID: "owner", directory: directory, api: api, authority: api).refresh()
        let activated = directory.appendingPathComponent("lists-v1.json")
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: activated)) as? [String: Any])
        let key = MediaKey.scope("owner")
        var account = try XCTUnwrap(root[key] as? [String: Any])
        account.removeValue(forKey: "scope")
        var flight = try XCTUnwrap(account["flight"] as? [String: Any])
        var batch = try XCTUnwrap(flight["batch"] as? [String: Any])
        batch.removeValue(forKey: "scope")
        var ack = try XCTUnwrap(flight["acknowledgement"] as? [String: Any])
        ack.removeValue(forKey: "scope")
        flight["batch"] = batch; flight["acknowledgement"] = ack
        account["flight"] = flight; root[key] = account
        let original = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let source = directory.appendingPathComponent("lists.json")
        try original.write(to: source)
        try FileManager.default.removeItem(at: activated)
        let denied = StarStore(accountID: "owner", directory: directory, api: api, authority: api, save: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertFalse(denied.ready)
        XCTAssertEqual(try Data(contentsOf: source), original)
        api.failSnapshot = false
        api.members.items = []; api.members.revision = "2"
        let migrated = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await migrated.refresh()
        XCTAssertEqual(api.bridged.count, 1)
        XCTAssertNil(api.bridged[0].scope)
        let embedded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(api.bridged[0])) as? NSDictionary)
        XCTAssertEqual(embedded, batch as NSDictionary)
        XCTAssertFalse(migrated.pending)
        XCTAssertTrue(migrated.stars.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), original)
        await StarStore(accountID: "owner", directory: directory, api: api, authority: api).refresh()
        XCTAssertEqual(api.bridged.count, 1)
    }

    func testCanonicalIDsAboveDoubleRangeUseNewScopedBatch() async throws {
        let api = StarServer()
        let state = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        XCTAssertTrue(state.star(starEpisode(9_007_199_254_740_993)))
        await state.refresh()
        XCTAssertEqual(api.sent.first?.changes.first?.episodeId, 9_007_199_254_740_993)
        XCTAssertNotNil(api.sent.first?.scope)
        XCTAssertTrue(api.bridged.isEmpty)
    }

    func testLegacyBridgeRefusesChangedRecoveryGenerationWithoutRelabelling() async throws {
        let api = StarServer()
        api.generation = "27adbd84-d0e4-4e2d-ad9f-b084efee3211"
        let client = "a7a2e014-b64f-4487-9c92-71cd59fc0cf7"
        let batch = ListBatch(clientId: client, sequence: "1", changes: [ListChange(op: .add, episodeId: 42)])
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(batch)) as? [String: Any])
        let archive: [String: Any] = [MediaKey.scope("owner"): ["clientId": client, "sequence": 1, "listId": api.id, "episodes": [:], "queued": [], "failures": [], "flight": ["batch": encoded, "intents": [["change": ["op": "add", "episodeId": 42], "at": 1]]]]]
        let source = directory.appendingPathComponent("lists.json")
        let bytes = try JSONSerialization.data(withJSONObject: archive)
        try DurableStateStore.protectedWrite(bytes, source)
        let state = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await state.refresh()
        XCTAssertTrue(state.pending)
        XCTAssertNotNil(state.error)
        XCTAssertEqual(api.bridged, [batch])
        XCTAssertTrue(api.sent.isEmpty)
        await StarStore(accountID: "owner", directory: directory, api: api, authority: api).refresh()
        XCTAssertEqual(api.bridged.count, 1)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testIdleBlockedStreamAdoptsRotatedGenerationWithoutUploading() async throws {
        let api = StarServer()
        let client = "2154eb51-18b8-4c52-9813-bd4f94b36065"
        let archive: [String: Any] = [MediaKey.scope("owner"): [
            "scope": ["protocol": 1, "accountId": "owner", "generation": "ca1593df-24f8-45fb-8b46-e9563a1ec1b2"],
            "unresolved": [], "clientId": client, "sequence": 2, "listId": api.id,
            "episodes": [:], "queued": [], "failures": [], "blocked": "sequence_conflict",
        ]]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: archive).write(to: directory.appendingPathComponent("lists-v1.json"))
        api.members = ListSnapshot(listId: api.id, revision: "2", items: [
            ListMembership(episodeId: 19302, addedAt: 2, availability: .available),
            ListMembership(episodeId: 19311, addedAt: 1, availability: .available),
        ])
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        XCTAssertNotNil(stars.error)
        await stars.refresh()
        XCTAssertNil(stars.error)
        XCTAssertEqual(stars.stars.map(\.id), [19302, 19311])
        XCTAssertEqual(stars.episodes.map(\.id), [19302, 19311])
        XCTAssertTrue(api.sent.isEmpty)
        XCTAssertTrue(stars.unstar(starEpisode(19311)))
        await stars.refresh()
        XCTAssertEqual(api.sent.map(\.sequence), ["1"])
        XCTAssertNotEqual(api.sent.first?.clientId, client)
        XCTAssertEqual(api.sent.first?.scope, api.scope)
        XCTAssertEqual(StarStore(accountID: "owner", directory: directory).stars.map(\.id), [19302])
    }

    func testPendingWorkIsNotCarriedIntoARotatedGeneration() async throws {
        let api = StarServer()
        let stars = StarStore(accountID: "owner", directory: directory, api: api, authority: api)
        await stars.refresh()
        api.generation = "27adbd84-d0e4-4e2d-ad9f-b084efee3211"
        stars.star(starEpisode(1))
        await stars.retry()
        XCTAssertTrue(api.sent.isEmpty)
        XCTAssertTrue(stars.pending)
        XCTAssertNotNil(stars.error)
        XCTAssertEqual(stars.stars.map(\.id), [1])
        XCTAssertEqual(try savedScope()["blocked"] as? String, "recovery_required")
    }

    func testCorruptOutboxIsNotSilentlyReset() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("lists-v1.json")
        try Data("corrupt".utf8).write(to: url)
        let stars = StarStore(accountID: "owner", directory: directory)
        XCTAssertFalse(stars.star(starEpisode(1)))
        XCTAssertFalse(stars.ready)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "corrupt")
    }
}

private func starEpisode(_ id: Int) -> Episode {
    Episode(id: id, guid: "same-guid", feed: "https://example.invalid/rss", title: "Episode \(id)", file: EpisodeFile(url: "https://example.invalid/audio.mp3"))
}

@MainActor
private final class StarServer: StarAPI, SessionAuthority {
    let id = "0c339753-cb50-477c-843e-e641b414a060"
    var user = "owner"
    var signedIn = true
    var changingSession = false
    var generation = "17adbd84-d0e4-4e2d-ad9f-b084efee3211"
    var members = ListSnapshot(listId: "0c339753-cb50-477c-843e-e641b414a060", revision: "0", items: [])
    var sent: [ListBatch] = []
    var bridged: [ListBatch] = []
    var accepted: [String: ListAcknowledgement] = [:]
    var loseReply = false
    var failSnapshot = false
    var snapshotRevision: String?
    var status: Int?
    var failure: Error?
    var reads = 0
    var notFound = false
    var beforeChange: (() async -> Void)?
    var beforeSnapshot: (() async -> Void)?

    func authenticated(_ accountID: String) async throws -> Bool {
        guard !changingSession else { throw CancellationError() }
        guard user == accountID else { throw DurableStateFailure.suspended }
        return signedIn
    }
    var scope: StateScope { StateScope(accountId: user, generation: generation) }
    func lists() async throws -> StarLists {
        reads += 1
        return StarLists(scope: scope, lists: [AccountEpisodeList(id: id, kind: "starred", revision: members.revision, itemCount: members.items.count)])
    }
    func migrateList(id: String, batch: ListBatch, scope: StateScope) async throws -> ListAcknowledgement {
        bridged.append(batch)
        guard generation == "17adbd84-d0e4-4e2d-ad9f-b084efee3211" else { throw APIError(statusCode: 409, message: "Recovery required", code: "recovery_required") }
        return try await changeList(id: id, batch: batch)
    }
    func listMembership(id: String) async throws -> ListSnapshot {
        await beforeSnapshot?()
        if failSnapshot { throw URLError(.notConnectedToInternet) }
        var snapshot = members
        snapshot.scope = scope
        snapshot.revision = snapshotRevision ?? members.revision
        return snapshot
    }
    func listEpisodes(id: String, cursor: String?) async throws -> ListEpisodePage {
        ListEpisodePage(scope: scope, listId: id, revision: members.revision, items: members.items.map { ListEpisodeItem(membership: $0, episode: $0.availability == .available ? starEpisode($0.episodeId) : nil) }, nextCursor: nil)
    }
    func changeList(id: String, batch: ListBatch) async throws -> ListAcknowledgement {
        sent.append(batch)
        await beforeChange?()
        if let failure { throw failure }
        if let status {
            if status == 401 { signedIn = false }
            throw APIError(statusCode: status, message: "Request rejected")
        }
        let key = "\(batch.clientId):\(batch.sequence)"
        if let result = accepted[key] { return result }
        for change in batch.changes {
            if change.op == .remove { members.items.removeAll { $0.episodeId == change.episodeId } }
            else if !notFound, !members.items.contains(where: { $0.episodeId == change.episodeId }) { members.items.append(ListMembership(episodeId: change.episodeId, addedAt: Double(change.episodeId), availability: .available)) }
        }
        members.revision = String((Int(members.revision) ?? 0) + 1)
        let result = ListAcknowledgement(scope: scope, clientId: batch.clientId, sequence: batch.sequence, listId: id, revision: members.revision, results: batch.changes.map { ListChangeResult(episodeId: $0.episodeId, status: notFound ? .notFound : .applied) })
        accepted[key] = result
        if loseReply { loseReply = false; throw URLError(.networkConnectionLost) }
        return result
    }
}
