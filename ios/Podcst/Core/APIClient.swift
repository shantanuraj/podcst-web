import AuthenticationServices
import Foundation
import Observation
import Security
import UIKit

@MainActor
@Observable
public final class APIClient: PodcastDetailService {
    public nonisolated static let productionBaseURL = URL(string: "https://www.podcst.app")!

    private let baseURL: URL
    private let session: URLSession
    private var sessionCookie: String?
    private var currentUserID: String?
    private var sessionRevision = UUID()
    private var refusedRequest: String?
    var updateRequired: Bool { refusedRequest != nil }
    var hasSession: Bool { sessionCookie?.isEmpty == false }
    var deletionBlocked: ((String) -> Bool)?
    var accountID: String? { currentUserID }
    var activityToken: UUID { sessionRevision }

    func restoreAccount(_ id: String?) {
        guard id != currentUserID else { return }
        beginAuthentication()
        feedCache.clear()
        currentUserID = id
    }
    private let keychain: any SessionCredentialStore
    private let feedCache = FeedCache(storageURL: FeedCache.defaultStorageURL())
    let podcastPages = PodcastPageCache()
    private let topCache: PodcastSnapshotCache
    private let subscriptionCache: PodcastSnapshotCache
    private let relatedCache: PodcastSnapshotCache
    private var topRequests: [String: Task<[Podcast], Error>] = [:]
    private var relatedRequests: [String: Task<[Podcast], Error>] = [:]
    private var subscriptionRequest: Task<[Podcast], Error>?

    public init(baseURL: URL = APIClient.productionBaseURL, session: URLSession = .shared, keychain: any SessionCredentialStore = KeychainStore(), defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.baseURL = baseURL
        self.session = session
        self.keychain = keychain
        self.sessionCookie = keychain.read()
        self.topCache = PodcastSnapshotCache(namespace: "top", lifetime: 3600, defaults: defaults, now: now)
        self.subscriptionCache = PodcastSnapshotCache(namespace: "subscriptions", lifetime: 86400, defaults: defaults, now: now)
        self.relatedCache = PodcastSnapshotCache(namespace: "related.\(Data(baseURL.absoluteString.utf8).base64URL)", lifetime: 3600, defaults: defaults, capacity: 40, now: now)
    }

    public func top(locale: String = "us", limit: Int = 30) async throws -> [Podcast] {
        let key = "\(locale.lowercased())-\(limit)"
        if let snapshot = topCache.load(key) {
            guard snapshot.isStale else { return snapshot.value }
            do { return try await refreshTop(locale: locale, limit: limit, key: key) }
            catch { return snapshot.value }
        }
        return try await refreshTop(locale: locale, limit: limit, key: key)
    }

    public func cachedTop(locale: String = "us", limit: Int = 30) -> [Podcast]? {
        topCache.load("\(locale.lowercased())-\(limit)")?.value
    }

    public func refreshTop(locale: String = "us", limit: Int = 30) async throws -> [Podcast] {
        try await refreshTop(locale: locale, limit: limit, key: "\(locale.lowercased())-\(limit)")
    }

    private func refreshTop(locale: String, limit: Int, key: String) async throws -> [Podcast] {
        if let request = topRequests[key] { return try await request.value }
        let request = Task { @MainActor [weak self] in
            guard let self else { throw APIError(statusCode: 0, message: "API client unavailable") }
            defer { self.topRequests[key] = nil }
            let rows: [RawPodcast] = try await self.get(path: "/api/top", query: [URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "locale", value: locale)], authorization: .anonymous)
            let podcasts = rows.map { self.mapPodcast($0) }
            self.topCache.store(podcasts, key: key)
            return podcasts
        }
        topRequests[key] = request
        return try await request.value
    }

    public func search(term: String, locale: String = "us") async throws -> [Podcast] {
        let rows: [RawSearchResult] = try await post(path: "/api/search", body: ["term": term, "locale": locale])
        return rows.map { Podcast(id: $0.id, itunesId: $0.itunesId, itunesLocale: locale, feed: $0.feed, title: $0.title, author: $0.author, cover: $0.cover, thumbnail: $0.thumbnail, isPrivate: $0.isPrivate ?? false) }
    }

    func cachedRelated(podcastID: Int, locale: String = "us") -> [Podcast]? {
        guard podcastID > 0 else { return nil }
        return relatedCache.load("\(podcastID):\(locale.lowercased())")?.value
    }

    public func related(podcastID: Int, locale: String = "us") async throws -> [Podcast] {
        try Task.checkCancellation()
        guard podcastID > 0 else { throw APIError(statusCode: 400, message: "Invalid podcast identity") }
        let locale = locale.lowercased()
        let key = "\(podcastID):\(locale)"
        if let snapshot = relatedCache.load(key), !snapshot.isStale { return snapshot.value }
        let request: Task<[Podcast], Error>
        if let pending = relatedRequests[key] {
            request = pending
        } else {
            request = Task { @MainActor [weak self] in
                guard let self else { throw CancellationError() }
                defer { self.relatedRequests[key] = nil }
                do {
                    let rows: [RawPodcast] = try await self.get(path: "/api/feed/related", query: [URLQueryItem(name: "id", value: String(podcastID)), URLQueryItem(name: "locale", value: locale)], authorization: .anonymous)
                    try Task.checkCancellation()
                    let podcasts = rows.map { self.mapPodcast($0) }
                    self.relatedCache.store(podcasts, key: key)
                    return podcasts
                } catch {
                    if let failure = error as? APIError, [401, 403, 404].contains(failure.statusCode) {
                        self.relatedCache.remove(key)
                    }
                    let transient = (error as? URLError).map { $0.code != .cancelled } == true
                        || (error as? APIError).map { $0.statusCode == 429 || $0.statusCode >= 500 } == true
                    if transient, let saved = self.relatedCache.load(key) { return saved.value }
                    throw error
                }
            }
            relatedRequests[key] = request
        }
        let podcasts = try await request.value
        try Task.checkCancellation()
        return podcasts
    }

    public func cachedPodcast(id: Int? = nil, feed: String) -> Podcast? {
        feedCache.cached(id: id, feed: feed)
    }

    public func podcast(feed: String, forceRefresh: Bool = false) async throws -> Podcast {
        try await feedCache.load(.feed(feed), refreshing: forceRefresh) {
            let raw: RawPodcast = self.hasSession
                ? try await self.post(path: "/api/feed", body: ["url": feed], authorization: .required)
                : try await self.get(path: "/api/feed", query: [URLQueryItem(name: "url", value: feed)])
            return try self.mapFullPodcast(raw, feedFallback: feed)
        }
    }

    public func podcast(id: Int) async throws -> Podcast {
        try await feedCache.load(.id(id)) {
            let raw: RawPodcast = try await self.get(path: "/api/feed", query: [URLQueryItem(name: "id", value: String(id))])
            return try self.mapFullPodcast(raw)
        }
    }

    public func detail(of podcast: Podcast, forceRefresh: Bool = false, recheck: Bool = false, refreshIfStale: Bool = false) async throws -> Podcast {
        if let id = podcast.id {
            let revision = sessionRevision
            if forceRefresh { _ = try await refresh(podcastID: id) }
            guard revision == sessionRevision else { throw CancellationError() }
            let refresh = forceRefresh || recheck || podcast.freshness?.state != .fresh || podcast.episodes.count <= 2 || podcast.episodes.count < podcast.episodeCount
            var result = try await feedCache.load(.id(id), refreshing: refresh) {
                async let info = self.podcastInfo(id: id)
                async let catalogue = self.allEpisodes(podcastID: id)
                let (infoResult, catalogueResult) = try await (info, catalogue)
                guard infoResult.id == id else { throw FeedContractError.invalidResponse }
                return Podcast(
                    id: infoResult.id,
                    feed: infoResult.feed,
                    title: infoResult.title,
                    author: infoResult.author,
                    cover: infoResult.cover,
                    thumbnail: infoResult.cover,
                    description: infoResult.description,
                    link: infoResult.link,
                    published: infoResult.published,
                    explicit: infoResult.explicit,
                    keywords: infoResult.keywords,
                    episodeCount: max(infoResult.episodeCount, catalogueResult.total),
                    episodes: catalogueResult.episodes,
                    isPrivate: infoResult.isPrivate ?? false,
                    freshness: catalogueResult.freshness
                )
            }
            try Task.checkCancellation()
            guard revision == sessionRevision else { throw CancellationError() }
            result = result.preservingContent(of: podcast)
            // Reads serve cached episodes; only refresh admission asks the worker
            // to check the publisher. Admit once on opening, then poll with reads.
            if refreshIfStale, !forceRefresh, result.freshness?.state == .stale {
                do {
                    let admitted = try await self.refresh(podcastID: id).freshness
                    if admitted.content == .cached, admitted.checkedAtMs != result.freshness?.checkedAtMs {
                        // Another worker may have finished since the initial read.
                        result = try await detail(of: result, recheck: true)
                    } else {
                        result.freshness = admitted
                    }
                } catch let error as APIError where error.statusCode == 429 || error.statusCode >= 500 {
                    // A busy refresh service must not discard a successful read.
                } catch let error as URLError where error.code != .cancelled {
                    // Keep the catalogue if connectivity drops after reading it.
                }
            }
            try Task.checkCancellation()
            guard revision == sessionRevision else { throw CancellationError() }
            return result
        }
        if let itunesId = podcast.itunesId {
            let identity: RawPodcastIdentity = try await post(path: "/api/feed/resolve", body: ResolvePodcastBody(itunes_id: String(itunesId), locale: podcast.itunesLocale ?? "us"))
            var resolved = podcast
            resolved.id = identity.id
            return try await detail(of: resolved, forceRefresh: forceRefresh, recheck: recheck, refreshIfStale: refreshIfStale)
        }
        let resolved = try await self.podcast(feed: podcast.feed, forceRefresh: forceRefresh)
        guard resolved.id != nil else { return resolved }
        return try await detail(of: resolved, forceRefresh: forceRefresh, recheck: recheck, refreshIfStale: refreshIfStale)
    }

    func persistPodcastPage(id: Int) {
        guard let info = podcastPages.info(id), let page = podcastPages.page(id, query: PodcastEpisodeQuery()) else { return }
        feedCache.storePage(page, podcast: info)
    }

    func retainPodcast(_ podcast: Podcast, followed: Bool) {
        if followed { feedCache.markSubscribed([podcast]) }
        else if let id = podcast.id { feedCache.removeSubscription(id: id) }
    }

    func invalidatePodcast(id: Int) {
        podcastPages.remove(id)
        feedCache.invalidate(id)
    }

    func resolvePodcast(_ podcast: Podcast) async throws -> Podcast {
        if podcast.id != nil { return podcast }
        if let itunesId = podcast.itunesId {
            let identity: RawPodcastIdentity = try await post(path: "/api/feed/resolve", body: ResolvePodcastBody(itunes_id: String(itunesId), locale: podcast.itunesLocale ?? "us"))
            var resolved = podcast
            resolved.id = identity.id
            return resolved
        }
        return try await self.podcast(feed: podcast.feed)
    }

    func latestEpisode(of podcast: Podcast) async throws -> Episode? {
        let token = activityToken
        let resolved = try await resolvePodcast(podcast)
        guard let id = resolved.id, activityToken == token else { throw CancellationError() }
        return try await awaitFeedContent(read: {
            let page = try await self.episodes(podcastID: id, limit: 1)
            if page.freshness?.content == .missing {
                throw APIError(statusCode: 202, message: "Preparing episodes", freshness: page.freshness)
            }
            return page.episodes.first
        }, active: { self.activityToken == token }, pending: { _ in })
    }

    public func podcastInfo(id: Int) async throws -> Podcast {
        let raw: RawPodcastInfo = try await get(path: "/api/feed/info", query: [URLQueryItem(name: "id", value: String(id))])
        return mapPodcastInfo(raw)
    }

    func publicEpisode(podcastID: Int, episodeID: Int) async throws -> Episode {
        let raw: RawPublicEpisode = try await get(path: "/api/episodes/\(episodeID)", query: [URLQueryItem(name: "podcastId", value: String(podcastID))], authorization: .anonymous)
        let podcast = mapPodcastInfo(raw.podcast)
        let episode = mapEpisode(raw.episode, podcastId: podcast.id, feedFallback: podcast.feed, coverFallback: podcast.cover, titleFallback: podcast.title)
        guard podcast.id == podcastID, episode.id == episodeID, episode.podcastId == podcastID, podcast.isPrivate != true, episode.isPrivate != true else { throw DurableStateFailure.protocolViolation }
        return episode
    }

    func chapters(for episode: Episode) async throws -> EpisodeChapters {
        try Task.checkCancellation()
        guard let id = episode.id else { return EpisodeChapters(chapters: [], source: .none) }
        guard episode.isPrivate != true || hasSession && currentUserID != nil else { throw APIError.authenticationRequired }
        let raw: RawEpisodeChapters = try await get(path: "/api/episodes/\(id)/chapters", cachePolicy: .reloadIgnoringLocalCacheData)
        try Task.checkCancellation()
        let chapters = raw.source == .none ? [] : raw.chapters.map { Chapter(title: $0.title, start: $0.start) }
        guard raw.source == .none || chapters.count >= 2,
              chapters.allSatisfy({ $0.start.isFinite && $0.start >= 0 }),
              zip(chapters, chapters.dropFirst()).allSatisfy({ $0.start < $1.start }) else {
            throw DurableStateFailure.protocolViolation
        }
        return EpisodeChapters(chapters: chapters, source: raw.source)
    }

    public func episodes(podcastID: Int, cursor: Int? = nil, search: String? = nil, sortBy: String = "published", sortDirection: String = "desc", limit: Int = 20) async throws -> EpisodePage {
        var query = [URLQueryItem(name: "podcastId", value: String(podcastID)), URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "sortBy", value: sortBy), URLQueryItem(name: "sortDir", value: sortDirection)]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: String(cursor))) }
        if let search, !search.isEmpty { query.append(URLQueryItem(name: "search", value: search)) }
        let raw: RawEpisodePage = try await get(path: "/api/feed/episodes", query: query)
        return EpisodePage(episodes: raw.episodes.map { mapEpisode($0, podcastId: podcastID) }, total: raw.total, hasMore: raw.hasMore, nextCursor: raw.nextCursor, freshness: raw.freshness)
    }

    private func allEpisodes(podcastID: Int) async throws -> (episodes: [Episode], total: Int, freshness: FeedFreshness?) {
        var cursor: Int?
        var collected: [Episode] = []
        var total = 0
        var freshness: FeedFreshness?
        repeat {
            let page = try await episodes(podcastID: podcastID, cursor: cursor, limit: 200)
            collected.append(contentsOf: page.episodes)
            total = max(total, page.total)
            freshness = page.freshness
            guard page.hasMore, let nextCursor = page.nextCursor, nextCursor != cursor else { break }
            cursor = nextCursor
        } while true
        return (collected, total, freshness)
    }

    public func refresh(podcastID: Int) async throws -> FeedRefreshResponse {
        let raw: FeedRefreshResponse = try await post(path: "/api/feed/refresh", body: ["podcastId": String(podcastID)])
        guard raw.podcastId.number == podcastID else { throw FeedContractError.invalidResponse }
        return raw
    }

    public func sessionUser() async throws -> User? {
        let reply = try await send(method: "GET", path: "/api/auth/session", query: [], body: Optional<EmptyBody>.none)
        let session: RawSession = try decode(reply.data)
        guard let user = session.user else {
            discard(reply.credential)
            return nil
        }
        return User(id: user.id, email: user.email, name: user.name, image: user.image, hasPasskey: user.hasPasskey)
    }

    public func sendCode(email: String) async throws {
        let _: RawSent = try await post(path: "/api/auth/verify", body: ["email": email])
    }

    public func signIn(email: String, code: String) async throws -> User {
        beginAuthentication()
        let _: RawVerified = try await post(path: "/api/auth/email-login", body: ["email": email, "code": code])
        return try await signedInUser()
    }

    private func signedInUser() async throws -> User {
        guard let user = try await sessionUser() else { throw APIError.authenticationRequired }
        subscriptionRequest?.cancel()
        subscriptionRequest = nil
        if user.id != currentUserID { feedCache.clear() }
        return user
    }

    public func signInWithPasskey(email: String? = nil) async throws -> User {
        beginAuthentication()
        let revision = sessionRevision
        let start: RawPasskeyLogin = try await post(path: "/api/auth/login", body: ["discoverable": true])
        let assertion = try await authorizePasskey(options: start.options)
        guard sessionRevision == revision else { throw CancellationError() }
        let result: RawPasskeyResult = try await post(
            path: "/api/auth/login",
            body: PasskeyVerification(response: assertion, flowId: start.flowId)
        )
        guard result.verified else {
            throw APIError(statusCode: 400, message: "Passkey verification failed")
        }
        return try await signedInUser()
    }

    public func registerPasskey() async throws {
        guard hasSession, let account = currentUserID else { throw APIError.authenticationRequired }
        let revision = sessionRevision
        let start: RawPasskeyRegistration = try await post(path: "/api/auth/register", body: EmptyBody(), authorization: .required)
        let options = start.options
        guard let challenge = Data(base64URL: options.challenge), let userID = Data(base64URL: options.user.id), !options.rp.id.isEmpty else {
            throw APIError(statusCode: 400, message: "Invalid passkey registration options")
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: options.rp.id)
        let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: options.user.name, userID: userID)
        request.userVerificationPreference = .required
        request.excludedCredentials = (options.excludeCredentials ?? []).compactMap {
            Data(base64URL: $0.id).map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }
        }
        let credential = try await authorizePasskey(request: request)
        guard sessionRevision == revision, currentUserID == account else { throw CancellationError() }
        let result: RawPasskeyResult = try await post(path: "/api/auth/register", body: PasskeyVerification(response: credential, flowId: start.flowId), authorization: .required)
        guard result.verified else { throw APIError(statusCode: 400, message: "Passkey registration failed") }
    }

    private var authorizationCoordinator: PasskeyAuthorizationCoordinator?
    var passkeyAuthorizer: ((ASAuthorizationRequest) async throws -> PasskeyCredential)?

    private func authorizePasskey(options: RawPasskeyOptions) async throws -> PasskeyCredential {
        guard let challenge = Data(base64URL: options.challenge) else {
            throw APIError(statusCode: 400, message: "Invalid passkey challenge")
        }
        guard let relyingPartyIdentifier = options.rpId, !relyingPartyIdentifier.isEmpty else {
            throw APIError(statusCode: 400, message: "Passkey relying party is not configured")
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingPartyIdentifier)
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        if let credentials = options.allowCredentials {
            request.allowedCredentials = credentials.compactMap { descriptor in
                guard let credentialID = Data(base64URL: descriptor.id) else { return nil }
                return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: credentialID)
            }
        }
        request.userVerificationPreference = .required
        return try await authorizePasskey(request: request)
    }

    private func authorizePasskey(request: ASAuthorizationRequest) async throws -> PasskeyCredential {
        if let passkeyAuthorizer { return try await passkeyAuthorizer(request) }
        guard authorizationCoordinator == nil else { throw APIError(statusCode: 409, message: "Passkey request already active") }
        let coordinator = PasskeyAuthorizationCoordinator()
        authorizationCoordinator = coordinator
        defer { authorizationCoordinator = nil }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                coordinator.continuation = continuation
                let controller = ASAuthorizationController(authorizationRequests: [request])
                controller.delegate = coordinator
                controller.presentationContextProvider = coordinator
                coordinator.controller = controller
                controller.performRequests()
            }
        } onCancel: {
            Task { @MainActor in coordinator.cancel() }
        }
    }

    func beginAuthentication() {
        authorizationCoordinator?.cancel()
        sessionRevision = UUID()
        podcastPages.clear()
        subscriptionRequest?.cancel()
        subscriptionRequest = nil
    }

    public func signOut() async {
        guard hasSession, let sessionCookie else { clearSession(); return }
        var request = URLRequest(url: baseURL.appendingPathComponent("/api/auth/logout"))
        request.httpMethod = "POST"
        request.identifyClient()
        request.setValue("session=\(sessionCookie)", forHTTPHeaderField: "Cookie")
        clearSession()
        _ = try? await session.data(for: request)
    }

    func clearSession() {
        authorizationCoordinator?.cancel()
        sessionRevision = UUID()
        podcastPages.clear()
        sessionCookie = nil
        currentUserID = nil
        try? keychain.delete()
        subscriptionRequest?.cancel()
        subscriptionRequest = nil
        feedCache.clear()
        subscriptionCache.removeAll()
    }

    public func subscriptions() async throws -> [Podcast] {
        guard let currentUserID else {
            return try await fetchSubscriptions()
        }
        let key = currentUserID
        if let snapshot = subscriptionCache.load(key) {
            feedCache.markSubscribed(snapshot.value)
            guard snapshot.isStale else { return snapshot.value }
            do { return try await refreshSubscriptions(key: key) }
            catch { return snapshot.value }
        }
        return try await refreshSubscriptions(key: key)
    }

    public func cachedSubscriptions() -> [Podcast]? {
        guard let currentUserID else { return nil }
        return subscriptionCache.load(currentUserID)?.value
    }

    public func refreshSubscriptions() async throws -> [Podcast] {
        guard let currentUserID else { return try await fetchSubscriptions() }
        return try await refreshSubscriptions(key: currentUserID)
    }

    private func fetchSubscriptions() async throws -> [Podcast] {
        let rows: [RawPodcast] = try await get(path: "/api/subscriptions", authorization: .required)
        let podcasts = try rows.map { try mapFullPodcast($0) }
        feedCache.markSubscribed(podcasts)
        return podcasts
    }

    private func refreshSubscriptions(key: String) async throws -> [Podcast] {
        if let request = subscriptionRequest { return try await request.value }
        let revision = sessionRevision
        let request = Task { @MainActor [weak self] in
            guard let self else { throw APIError(statusCode: 0, message: "API client unavailable") }
            defer { if self.sessionRevision == revision { self.subscriptionRequest = nil } }
            let podcasts = try await self.fetchSubscriptions()
            self.subscriptionCache.store(podcasts, key: key)
            return podcasts
        }
        subscriptionRequest = request
        return try await request.value
    }

    public func currentProgress() async throws -> PlaybackProgress? {
        let raw: RawProgress? = try await get(path: "/api/progress", authorization: .required)
        guard let raw else { return nil }
        return PlaybackProgress(episode: mapEpisode(raw.episode), position: raw.position)
    }

    func episodeProgress(episodeIDs: [Int]) async throws -> [EpisodeProgress] {
        let ids = Array(Set(episodeIDs)).sorted()
        var rows: [EpisodeProgress] = []
        let revision = sessionRevision
        for offset in stride(from: 0, to: ids.count, by: 200) {
            try Task.checkCancellation()
            guard revision == sessionRevision else { throw CancellationError() }
            let batch = ids[offset..<min(offset + 200, ids.count)]
            let page: [RawEpisodeProgress] = try await get(path: "/api/progress", query: [URLQueryItem(name: "episodeIds", value: batch.map(String.init).joined(separator: ","))], authorization: .required)
            rows.append(contentsOf: page.map { EpisodeProgress(episodeId: $0.episodeId, position: $0.position, completed: $0.completed) })
        }
        return rows
    }

    func progressState(ids: [Int]? = nil) async throws -> StateSnapshot<StateProgressItem> {
        var query = [URLQueryItem(name: "view", value: "state")]
        query.append(ids.map { URLQueryItem(name: "episodeIds", value: $0.map(String.init).joined(separator: ",")) } ?? URLQueryItem(name: "recent", value: "1"))
        return try await get(path: "/api/progress", query: query, authorization: .required)
    }

    func followState() async throws -> StateSnapshot<StateFollowItem> {
        try await get(path: "/api/subscriptions", query: [URLQueryItem(name: "view", value: "membership")], authorization: .required)
    }

    func changeProgress(_ batch: StateBatch<StateProgressChange>) async throws -> StateAcknowledgement<StateProgressResult> {
        try await put(path: "/api/progress", body: batch, authorization: .required)
    }

    func changeFollows(_ batch: StateBatch<StateFollowChange>) async throws -> StateAcknowledgement<StateFollowResult> {
        try await post(path: "/api/subscriptions", body: batch, authorization: .required)
    }

    func resolveFollows(_ feeds: [String], scope: StateScope) async throws -> FollowResolution {
        return try await post(path: "/api/subscriptions/resolve", body: FeedImportRequest(accountId: scope.accountId, generation: scope.generation, feedUrls: feeds), authorization: .required)
    }

    func lists() async throws -> StarLists {
        let raw: RawEpisodeLists = try await get(path: "/api/lists", authorization: .required)
        return StarLists(scope: StateScope(protocol: raw.protocol, accountId: raw.accountId, generation: raw.generation), lists: raw.lists)
    }

    func listMembership(id: String) async throws -> ListSnapshot {
        let raw: RawListSnapshot = try await get(path: "/api/lists/\(id)/items", query: [URLQueryItem(name: "view", value: "membership")], authorization: .required)
        return ListSnapshot(scope: raw.scope, listId: raw.listId, revision: raw.revision, items: raw.items.map(\.membership))
    }

    func listEpisodes(id: String, cursor: String? = nil) async throws -> ListEpisodePage {
        var query = [URLQueryItem(name: "view", value: "episodes")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let raw: RawListEpisodePage = try await get(path: "/api/lists/\(id)/items", query: query, authorization: .required)
        return ListEpisodePage(scope: StateScope(protocol: raw.protocol, accountId: raw.accountId, generation: raw.generation), listId: raw.listId, revision: raw.revision, items: raw.items.map {
            ListEpisodeItem(membership: $0.membership, episode: $0.episode.map { mapEpisode($0) }, freshness: $0.freshness)
        }, nextCursor: raw.nextCursor)
    }

    func changeList(id: String, batch: ListBatch) async throws -> ListAcknowledgement {
        let raw: RawListAcknowledgement
        if let scope = batch.scope {
            struct Change: Encodable { var op: ListChange.Operation; var episodeId: String }
            struct Body: Encodable { var `protocol` = 1; var accountId: String; var generation: String; var clientId: String; var sequence: String; var changes: [Change] }
            raw = try await post(path: "/api/lists/\(id)/changes", body: Body(accountId: scope.accountId, generation: scope.generation, clientId: batch.clientId, sequence: batch.sequence, changes: batch.changes.map { Change(op: $0.op, episodeId: String($0.episodeId)) }), authorization: .required)
        } else { throw DurableStateFailure.protocolViolation }
        return raw.acknowledgement
    }

    func migrateList(id: String, batch: ListBatch, scope: StateScope) async throws -> ListAcknowledgement {
        struct Body: Encodable { var `protocol` = 1; var accountId: String; var generation: String; var batch: ListBatch }
        guard batch.scope == nil else { throw DurableStateFailure.protocolViolation }
        let raw: RawListAcknowledgement = try await post(path: "/api/lists/\(id)/migration", body: Body(accountId: scope.accountId, generation: scope.generation, batch: batch), authorization: .required)
        return raw.acknowledgement
    }

    func account() async throws -> Account {
        let raw: RawAccount = try await get(path: "/api/account", authorization: .required)
        return Account(
            created: raw.createdAt.flatMap(Self.isoDate),
            passkeys: raw.passkeys.compactMap { passkey in
                Self.isoDate(passkey.createdAt).map {
                    Passkey(id: passkey.id, provider: passkey.provider, created: $0, lastUsed: passkey.lastUsedAt.flatMap(Self.isoDate))
                }
            },
            preferences: raw.preferences?.options
        )
    }

    func savePreferences(_ options: AudioOptions) async throws -> AudioOptions {
        let raw: RawPreferences = try await put(path: "/api/account/preferences", body: RawPreferences(options), authorization: .required)
        return raw.options
    }

    func removePasskey(id: String) async throws {
        let _: RawSuccess = try await delete(path: "/api/account/passkeys/\(id)", authorization: .required)
    }

    func prepareDeletion(account: String) async throws -> DeletionPreparation {
        try await post(path: "/api/account/deletion", body: ["accountId": account], authorization: .required)
    }

    func submitDeletion(operation: String, code: String) async throws -> DeletionOutcome {
        struct Body: Encodable { let operationId: String; let code: String; let confirmed = true }
        return try await request(method: "DELETE", path: "/api/account/deletion", query: [], body: Body(operationId: operation, code: code), authorization: .required)
    }

    func deletionStatus(receipt: String) async throws -> DeletionOutcome {
        try await request(method: "POST", path: "/api/account/deletion/status", query: [], body: ["receipt": receipt], authorization: .anonymous)
    }

    func eraseCredentials(account: String) throws {
        subscriptionCache.remove(account)
        guard currentUserID == account else { return }
        try keychain.delete()
        try feedCache.erase()
        clearSession()
    }

    private nonisolated static func isoDate(_ value: String) -> Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value)
    }

    private enum Authorization { case anonymous, optional, required }

    private func get<T: Decodable>(path: String, query: [URLQueryItem] = [], authorization: Authorization = .optional, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) async throws -> T {
        try await request(method: "GET", path: path, query: query, body: Optional<EmptyBody>.none, authorization: authorization, cachePolicy: cachePolicy)
    }

    private func post<T: Decodable, B: Encodable>(path: String, body: B, authorization: Authorization = .optional) async throws -> T {
        try await request(method: "POST", path: path, query: [], body: body, authorization: authorization)
    }

    private func put<T: Decodable, B: Encodable>(path: String, body: B, authorization: Authorization) async throws -> T {
        try await request(method: "PUT", path: path, query: [], body: body, authorization: authorization)
    }

    private func delete<T: Decodable>(path: String, authorization: Authorization) async throws -> T {
        try await request(method: "DELETE", path: path, query: [], body: Optional<EmptyBody>.none, authorization: authorization)
    }

    private func request<T: Decodable, B: Encodable>(method: String, path: String, query: [URLQueryItem], body: B?, authorization: Authorization = .optional, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) async throws -> T {
        try decode(await send(method: method, path: path, query: query, body: body, authorization: authorization, cachePolicy: cachePolicy).data)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        if data.isEmpty { return try JSONDecoder().decode(T.self, from: Data("{}".utf8)) }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw DurableStateFailure.protocolViolation }
    }

    private func send<B: Encodable>(method: String, path: String, query: [URLQueryItem], body: B?, authorization: Authorization = .optional, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) async throws -> (data: Data, credential: String?) {
        if authorization != .anonymous, let currentUserID, deletionBlocked?(currentUserID) == true,
           !path.hasPrefix("/api/account/deletion"), !path.hasPrefix("/api/auth/") { throw DurableStateFailure.suspended }
        let credential = authorization != .anonymous && hasSession ? sessionCookie : nil
        if authorization == .required, credential == nil { throw APIError.authenticationRequired }
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = query.isEmpty ? nil : query
        guard let url = components?.url else { throw APIError(statusCode: 0, message: "Invalid API URL") }
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        request.httpMethod = method
        request.identifyClient()
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let revision = sessionRevision
        if let credential { request.setValue("session=\(credential)", forHTTPHeaderField: "Cookie") }

        let (data, response) = try await session.data(for: request)
        guard authorization == .anonymous || revision == sessionRevision else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw APIError(statusCode: 0, message: "Invalid API response") }
        if authorization != .anonymous { persistCookie(from: http) }
        let failure = (!(200..<300).contains(http.statusCode) || http.statusCode == 202) ? (try? JSONDecoder().decode(RawError.self, from: data)) : nil
        let route = "\(method) \(path)"
        if failure?.code == "update_required" { refusedRequest = route }
        else if (200..<300).contains(http.statusCode), refusedRequest == route { refusedRequest = nil }
        if !(200..<300).contains(http.statusCode) || http.statusCode == 202 && failure?.code == "content_pending" {
            let error = APIError(statusCode: http.statusCode, message: failure?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode), code: failure?.code, retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init), freshness: failure?.freshness)
            if error.unauthenticated { discard(credential) }
            if authorization == .optional, credential == nil, currentUserID != nil, !path.hasPrefix("/api/auth/"),
               [401, 403, 404].contains(http.statusCode) { throw DurableStateFailure.suspended }
            throw error
        }
        return (data, credential)
    }

    private func discard(_ credential: String?) {
        guard let credential, credential == sessionCookie else { return }
        sessionCookie = nil
        try? keychain.delete()
    }

    private func persistCookie(from response: HTTPURLResponse) {
        guard let value = response.allHeaderFields.first(where: { key, _ in
            String(describing: key).caseInsensitiveCompare("Set-Cookie") == .orderedSame
        }).map({ String(describing: $0.value) }) else { return }
        guard let pair = value.split(separator: ";", maxSplits: 1).first, pair.starts(with: "session=") else { return }
        let cookie = String(pair.dropFirst("session=".count))
        guard cookie != sessionCookie else { return }
        sessionCookie = cookie
        keychain.write(cookie)
    }

    private func date(_ milliseconds: Double?) -> Date? {
        guard let milliseconds else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private func mapPodcastInfo(_ raw: RawPodcastInfo) -> Podcast {
        Podcast(id: raw.id, feed: raw.feed, title: raw.title, author: raw.author, cover: raw.cover, thumbnail: raw.cover, description: raw.description, link: raw.link, published: date(raw.published), explicit: raw.explicit.value, keywords: raw.keywords, episodeCount: raw.episodeCount, isPrivate: raw.isPrivate ?? false)
    }

    private func mapFullPodcast(_ raw: RawPodcast, feedFallback: String? = nil) throws -> Podcast {
        guard raw.freshness != nil else { throw FeedContractError.invalidResponse }
        return mapPodcast(raw, feedFallback: feedFallback)
    }

    private func mapPodcast(_ raw: RawPodcast, feedFallback: String? = nil) -> Podcast {
        let feed = raw.feed ?? raw.feedUrl ?? feedFallback ?? ""
        feedCache.identify(id: raw.id, feed: feed)
        return Podcast(id: raw.id, feed: feed, title: raw.title, author: raw.author, cover: raw.cover, thumbnail: raw.thumbnail ?? raw.cover, description: raw.description ?? "", link: raw.link, published: date(raw.published), explicit: raw.explicit.value, keywords: raw.keywords ?? [], episodeCount: raw.episodeCount ?? raw.count ?? raw.episodes?.count ?? 0, episodes: raw.episodes?.map { mapEpisode($0, podcastId: raw.id, feedFallback: feed, coverFallback: raw.cover, titleFallback: raw.title) } ?? [], isPrivate: raw.isPrivate ?? false, freshness: raw.freshness)
    }

    private func mapEpisode(_ raw: RawEpisode, podcastId: Int? = nil, feedFallback: String? = nil, coverFallback: String? = nil, titleFallback: String? = nil) -> Episode {
        Episode(id: raw.id, podcastId: raw.podcastId ?? podcastId, guid: raw.guid, feed: raw.feed ?? feedFallback ?? "", podcastTitle: raw.podcastTitle ?? titleFallback, title: raw.title, summary: raw.summary, published: date(raw.published), cover: raw.cover ?? coverFallback ?? "", explicit: raw.explicit, duration: raw.duration, link: raw.link, episodeArt: raw.episodeArt, showNotes: raw.showNotes ?? raw.summary ?? "", author: raw.author, file: EpisodeFile(url: raw.file?.url ?? "", length: raw.file?.length ?? 0, type: raw.file?.type ?? "audio/mpeg"), isPrivate: raw.isPrivate ?? false)
    }
}

@MainActor
@Observable
final class FeedCache {
    enum Key: Hashable {
        case id(Int)
        case feed(String)
    }

    private struct Entry {
        var podcast: Podcast
        var expires: Date
        var lastAccess: Date
        var persistent: Bool
        var complete: Bool
    }

    private struct Pending {
        var sequence: Int
        var refreshing: Bool
        var task: Task<Podcast, Error>
    }

    private struct StoredEntry: Codable {
        var id: Int?
        var feed: String
        var podcast: Podcast
        var lastAccess: Date
        var complete: Bool
    }

    private var entries: [Key: Entry] = [:]
    private var feedIDs: [String: Int] = [:]
    private var persistentIDs: Set<Int> = []
    @ObservationIgnored private var pending: [Key: Pending] = [:]
    @ObservationIgnored private var sequence = 0
    private let lifetime: TimeInterval
    private let capacity: Int
    private let now: () -> Date
    private let storageURL: URL?

    init(lifetime: TimeInterval = 300, capacity: Int = 40, now: @escaping () -> Date = Date.init, storageURL: URL? = nil) {
        self.lifetime = lifetime
        self.capacity = max(1, capacity)
        self.now = now
        self.storageURL = storageURL
        restore()
    }

    static func defaultStorageURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Podcst", isDirectory: true).appendingPathComponent("feed-cache.json")
    }

    func cached(id: Int?, feed: String) -> Podcast? {
        if let id, let podcast = entries[key(.id(id))]?.podcast {
            return podcast
        }
        return entries[key(.feed(feed))]?.podcast
    }

    func erase() throws {
        clear()
        if let storageURL, FileManager.default.fileExists(atPath: storageURL.path) { try FileManager.default.removeItem(at: storageURL) }
    }

    func clear() {
        pending.values.forEach { $0.task.cancel() }
        pending.removeAll(keepingCapacity: false)
        entries.removeAll(keepingCapacity: false)
        feedIDs.removeAll(keepingCapacity: false)
        persistentIDs.removeAll(keepingCapacity: false)
        if let storageURL { try? FileManager.default.removeItem(at: storageURL) }
    }

    func markSubscribed(_ podcasts: [Podcast]) {
        for podcast in podcasts {
            markSubscribed(podcast)
        }
        persist()
    }

    func markSubscribed(id: Int) {
        persistentIDs.insert(id)
        if var entry = entries[.id(id)] {
            entry.persistent = true
            entries[.id(id)] = entry
        }
        persist()
    }

    func removeSubscription(id: Int) {
        persistentIDs.remove(id)
        if var entry = entries[.id(id)] {
            entry.persistent = false
            entries[.id(id)] = entry
        }
        persist()
    }

    func identify(id: Int?, feed: String) {
        guard let id, !feed.isEmpty else { return }
        feedIDs[feed] = id
        let original = Key.feed(feed)
        let resolved = Key.id(id)
        if let entry = entries.removeValue(forKey: original), entry.expires > (entries[resolved]?.expires ?? .distantPast) {
            entries[resolved] = entry
        }
    }

    func storePage(_ page: EpisodePage, podcast: Podcast) {
        guard let id = podcast.id, page.freshness?.content != .missing else { return }
        identify(id: id, feed: podcast.feed)
        var snapshot = podcast
        snapshot.episodes = retainingEpisodes(page.episodes, previous: entries[.id(id)]?.podcast.episodes ?? [])
        snapshot.episodeCount = max(podcast.episodeCount, page.total)
        snapshot.freshness = page.freshness
        let date = now()
        entries[.id(id)] = Entry(podcast: snapshot, expires: date.addingTimeInterval(lifetime), lastAccess: date, persistent: persistentIDs.contains(id), complete: !page.hasMore && snapshot.episodeCount <= page.episodes.count && snapshot.episodes.count == page.episodes.count)
        evictIfNeeded()
        persist()
    }

    func invalidate(_ id: Int) {
        let feeds = feedIDs.filter { $0.value == id }.map(\.key)
        let keys = [Key.id(id)] + feeds.map(Key.feed)
        for key in keys {
            pending[key]?.task.cancel()
            pending[key] = nil
            entries[key] = nil
        }
        for feed in feeds { feedIDs[feed] = nil }
        persistentIDs.remove(id)
        persist()
    }

    func load(_ requestedKey: Key, refreshing: Bool = false, fetch: @escaping @MainActor () async throws -> Podcast) async throws -> Podcast {
        let resolved = key(requestedKey)
        if !refreshing, var entry = entries[resolved] {
            let usable = entry.expires > now() && entry.complete
            if usable {
                entry.lastAccess = now()
                entries[resolved] = entry
                return entry.podcast
            }
        }
        if let request = pending[resolved], !refreshing || request.refreshing {
            return try await request.task.value
        }
        sequence += 1
        let requestSequence = sequence
        let task = Task { try await fetch() }
        pending[resolved] = Pending(sequence: requestSequence, refreshing: refreshing, task: task)
        do {
            var podcast = try await task.value
            guard pending[resolved]?.sequence == requestSequence else { throw CancellationError() }
            podcast = podcast.preservingContent(of: entries[resolved]?.podcast)
            identify(id: podcast.id, feed: podcast.feed)
            let destination = key(requestedKey)
            if pending[resolved]?.sequence == requestSequence {
                let date = now()
                let persistent = entries[resolved]?.persistent ?? podcast.id.map { persistentIDs.contains($0) } ?? false
                entries[destination] = Entry(
                    podcast: podcast,
                    expires: date.addingTimeInterval(lifetime),
                    lastAccess: date,
                    persistent: persistent,
                    complete: podcast.freshness?.content != .missing
                )
                pending[resolved] = nil
                evictIfNeeded()
                persist()
            }
            return podcast
        } catch {
            guard pending[resolved]?.sequence == requestSequence else { throw CancellationError() }
            pending[resolved] = nil
            if error is CancellationError { throw error }
            if let failure = error as? APIError, [401, 403, 404].contains(failure.statusCode) {
                entries[resolved] = nil
                persist()
                throw error
            }
            if !refreshing, let entry = entries[resolved], entry.complete { return entry.podcast }
            throw error
        }
    }

    private func markSubscribed(_ podcast: Podcast) {
        guard let id = podcast.id else { return }
        persistentIDs.insert(id)
        identify(id: id, feed: podcast.feed)
        let key = Key.id(id)
        if var entry = entries[key] {
            entry.persistent = true
            if !entry.complete {
                var snapshot = podcast
                snapshot.episodes = retainingEpisodes(podcast.episodes, previous: entry.podcast.episodes)
                snapshot.episodeCount = max(podcast.episodeCount, entry.podcast.episodeCount)
                if snapshot.description.isEmpty { snapshot.description = entry.podcast.description }
                entry.podcast = snapshot
            }
            entries[key] = entry
        } else {
            let date = now()
            entries[key] = Entry(podcast: podcast, expires: .distantPast, lastAccess: date, persistent: true, complete: false)
        }
    }

    private func retainingEpisodes(_ incoming: [Episode], previous: [Episode]) -> [Episode] {
        var known = Set(incoming.map(\.identity))
        return (incoming + previous.filter { known.insert($0.identity).inserted })
            .sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
    }

    private func key(_ requested: Key) -> Key {
        if case .feed(let feed) = requested, let id = feedIDs[feed] {
            return .id(id)
        }
        return requested
    }

    private func evictIfNeeded() {
        while entries.count > capacity {
            guard let oldest = entries.filter({ !$0.value.persistent }).min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key else { return }
            entries[oldest] = nil
        }
    }

    private func restore() {
        guard let storageURL, let data = try? Data(contentsOf: storageURL), let stored = try? JSONDecoder().decode([StoredEntry].self, from: data) else { return }
        for item in stored {
            let key: Key
            if let id = item.id {
                key = .id(id)
                persistentIDs.insert(id)
                feedIDs[item.feed] = id
            } else {
                key = .feed(item.feed)
            }
            entries[key] = Entry(podcast: item.podcast, expires: .distantPast, lastAccess: item.lastAccess, persistent: true, complete: item.complete)
        }
        evictIfNeeded()
    }

    private func persist() {
        guard let storageURL else { return }
        let stored = entries.compactMap { key, entry -> StoredEntry? in
            guard entry.persistent else { return nil }
            let id: Int?
            let feed: String
            switch key {
            case .id(let value):
                id = value
                feed = entry.podcast.feed
            case .feed(let value):
                id = nil
                feed = value
            }
            return StoredEntry(id: id, feed: feed, podcast: entry.podcast, lastAccess: entry.lastAccess, complete: entry.complete)
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: storageURL, options: [.atomic])
        } catch {
            return
        }
    }
}

@MainActor
final class PodcastSnapshotCache {
    struct Snapshot {
        let value: [Podcast]
        let isStale: Bool
    }

    private struct Stored: Codable {
        var value: [Podcast]
        var storedAt: Date
    }

    private let namespace: String
    private let lifetime: TimeInterval
    private let defaults: UserDefaults
    private let capacity: Int?
    private let now: () -> Date

    init(namespace: String, lifetime: TimeInterval, defaults: UserDefaults = .standard, capacity: Int? = nil, now: @escaping () -> Date = Date.init) {
        self.namespace = namespace
        self.lifetime = lifetime
        self.defaults = defaults
        self.capacity = capacity.map { max(1, $0) }
        self.now = now
    }

    func load(_ key: String) -> Snapshot? {
        guard let data = defaults.data(forKey: storageKey(key)), let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        return Snapshot(value: stored.value, isStale: now().timeIntervalSince(stored.storedAt) >= lifetime)
    }

    func store(_ value: [Podcast], key: String) {
        guard let data = try? JSONEncoder().encode(Stored(value: value, storedAt: now())) else { return }
        let savedKey = storageKey(key)
        defaults.set(data, forKey: savedKey)
        if let capacity {
            let stored = defaults.dictionaryRepresentation().compactMap { key, value -> (String, Date)? in
                guard key != savedKey, key.hasPrefix(namespace + "."), let data = value as? Data,
                      let snapshot = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
                return (key, snapshot.storedAt)
            }
            stored.sorted { $0.1 > $1.1 }.dropFirst(capacity - 1).forEach { defaults.removeObject(forKey: $0.0) }
        }
    }

    func remove(_ key: String) {
        defaults.removeObject(forKey: storageKey(key))
    }

    func removeAll() {
        defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(namespace + ".") }.forEach(defaults.removeObject(forKey:))
    }

    private func storageKey(_ key: String) -> String { namespace + "." + key }
}

@MainActor
public protocol SessionCredentialStore {
    func read() -> String?
    func write(_ value: String)
    func delete() throws
}

public struct KeychainStore: SessionCredentialStore, Sendable {
    private let service: String
    private let account: String

    public init(service: String = "app.podcst.ios", account: String = "session") {
        self.service = service
        self.account = account
    }

    public func read() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ value: String) {
        let data = Data(value.utf8)
        SecItemDelete(baseQuery as CFDictionary)
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }

    public func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw APIError(statusCode: 0, message: "Unable to remove saved credentials. Retry cleanup.") }
    }

    private var baseQuery: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }
}

private extension URLRequest {
    mutating func identifyClient() {
        httpShouldHandleCookies = false
        setValue("native", forHTTPHeaderField: "X-Podcst-Client")
        setValue(ClientRules.userAgent, forHTTPHeaderField: "User-Agent")
    }
}

private struct EmptyBody: Encodable {}
private struct RawEpisodeLists: Decodable { var `protocol`: Int; var accountId: String; var generation: String; var lists: [AccountEpisodeList] }
private struct RawListEpisodePage: Decodable {
    var `protocol`: Int
    var accountId: String
    var generation: String
    var listId: String
    var revision: String
    var items: [RawListEpisodeItem]
    var nextCursor: String?
}
private struct RawListEpisodeItem: Decodable {
    var membership: ListMembership
    var episode: RawEpisode?
    var freshness: FeedFreshness?

    private enum CodingKeys: String, CodingKey { case episode, freshness }

    init(from decoder: Decoder) throws {
        membership = try RawListMembership(from: decoder).membership
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        episode = try fields.decodeIfPresent(RawEpisode.self, forKey: .episode)
        freshness = try fields.decode(FeedFreshness?.self, forKey: .freshness)
    }
}
private struct PasskeyVerification: Encodable {
    var response: PasskeyCredential
    var flowId: String
}
private struct RawError: Decodable { var message: String?; var code: String?; var freshness: FeedFreshness? }
private struct RawSuccess: Decodable { var success: Bool }
private struct RawSent: Decodable { var sent: Bool }
private struct RawVerified: Decodable { var verified: Bool }
private struct RawPasskeyResult: Decodable { var verified: Bool }
private struct RawPasskeyLogin: Decodable {
    var flowId: String
    var options: RawPasskeyOptions
}
private struct RawPasskeyRegistration: Decodable {
    var flowId: String
    var options: Options
    struct Options: Decodable {
        var challenge: String
        var rp: RP
        var user: User
        var excludeCredentials: [RawPasskeyDescriptor]?
        struct RP: Decodable { var id: String }
        struct User: Decodable { var id: String; var name: String }
    }
}
private struct RawPasskeyOptions: Decodable {
    var challenge: String
    var rpId: String?
    var allowCredentials: [RawPasskeyDescriptor]?
}
private struct RawPasskeyDescriptor: Decodable { var id: String }
private struct RawSession: Decodable {
    var user: RawUser?

    private enum CodingKeys: String, CodingKey { case user }

    init(from decoder: Decoder) throws {
        user = try decoder.container(keyedBy: CodingKeys.self).decode(RawUser?.self, forKey: .user)
    }
}
private struct RawUser: Decodable { var id: String; var email: String; var name: String?; var image: String?; var hasPasskey: Bool }
private struct ResolvePodcastBody: Encodable { var itunes_id: String; var locale: String }
private struct RawPodcastIdentity: Decodable { @CatalogueID var id: Int }
private struct RawSearchResult: Decodable {
    var isPrivate: Bool?
    @OptionalCatalogueID var id: Int?
    @OptionalCatalogueID var itunesId: Int?
    var author: String
    var feed: String
    var cover: String
    var thumbnail: String
    var title: String

    enum CodingKeys: String, CodingKey { case id, itunesId = "itunes_id", author, feed, cover, thumbnail, title, isPrivate }
}
private struct RawEpisodePage: Decodable { var freshness: FeedFreshness; var episodes: [RawEpisode]; var total: Int; var hasMore: Bool; var nextCursor: Int? }
private struct RawProgress: Decodable { var episode: RawEpisode; var position: Double }
private struct RawPreferences: Codable {
    var speed: Double
    var volumeBoost: Bool
    var trimSilence: Bool

    init(_ options: AudioOptions) {
        speed = options.speed
        volumeBoost = options.effects.volumeBoost
        trimSilence = options.effects.trimSilence
    }

    var options: AudioOptions { AudioOptions(speed: speed, effects: AudioEffects(volumeBoost: volumeBoost, trimSilence: trimSilence)) }
}
private struct RawPasskey: Decodable { var id: String; var provider: String?; var createdAt: String; var lastUsedAt: String? }
private struct RawAccount: Decodable { var createdAt: String?; var passkeys: [RawPasskey]; var preferences: RawPreferences? }
struct EpisodeChapters: Equatable, Sendable {
    enum Source: String, WireValue, Sendable { case embedded, shownotes, none; static let unrecognized = Source.none }
    let chapters: [Chapter]
    let source: Source
}

private struct RawEpisodeChapters: Decodable {
    struct Entry: Decodable { let title: String; let start: TimeInterval }
    let chapters: [Entry]
    let source: EpisodeChapters.Source
}

private struct RawPublicEpisode: Decodable { var podcast: RawPodcastInfo; var episode: RawEpisode }
private struct RawPodcastInfo: Decodable { var isPrivate: Bool?; @CatalogueID var id: Int; var feed: String; var title: String; var author: String; var cover: String; var description: String; var link: String?; var published: Double?; var explicit: BoolOrString; var keywords: [String]; var episodeCount: Int }

private struct RawPodcast: Decodable {
    var freshness: FeedFreshness?
    var isPrivate: Bool?
    @OptionalCatalogueID var id: Int?
    @OptionalCatalogueID var itunesId: Int?
    var feed: String?
    var feedUrl: String?
    var title: String
    var author: String
    var cover: String
    var thumbnail: String?
    var description: String?
    var link: String?
    var published: Double?
    var explicit: BoolOrString
    var keywords: [String]?
    var episodeCount: Int?
    var count: Int?
    var episodes: [RawEpisode]?

    enum CodingKeys: String, CodingKey { case id, itunesId = "itunes_id", feed, feedUrl = "feed_url", title, author, cover, thumbnail, description, link, published, explicit, keywords, episodeCount, count, episodes, isPrivate, freshness }
}

private struct RawEpisode: Decodable {
    var isPrivate: Bool?
    @OptionalCatalogueID var id: Int?
    @OptionalCatalogueID var podcastId: Int?
    var guid: String
    var feed: String?
    var podcastTitle: String?
    var title: String
    var summary: String?
    var published: Double?
    var cover: String?
    var explicit: Bool
    var duration: Double?
    var link: String?
    var episodeArt: String?
    var showNotes: String?
    var author: String?
    var file: RawFile?

    enum CodingKeys: String, CodingKey { case id, podcastId, guid, feed, podcastTitle, title, summary, published, cover, explicit, duration, link, episodeArt, showNotes, author, file, isPrivate }
}

private struct RawFile: Decodable { var url: String?; var length: Int64?; var type: String? }

private struct BoolOrString: Decodable {
    var value: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let bool = try? c.decode(Bool.self) { value = bool; return }
        let string = try c.decode(String.self)
        value = string == "explicit"
    }
}

struct PasskeyCredential: Encodable, Sendable {
    var id: String
    var rawId: String
    var response: PasskeyCredentialResponse
    var type = "public-key"
    var clientExtensionResults: [String: String] = [:]
}

struct PasskeyCredentialResponse: Encodable, Sendable {
    var clientDataJSON: String
    var authenticatorData: String?
    var signature: String?
    var userHandle: String?
    var attestationObject: String?
}

@MainActor
private final class PasskeyAuthorizationCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    var continuation: CheckedContinuation<PasskeyCredential, Error>?
    var controller: ASAuthorizationController?

    func finish(_ result: Result<PasskeyCredential, Error>) {
        let pending = continuation
        continuation = nil
        controller = nil
        pending?.resume(with: result)
    }

    func cancel() {
        controller?.cancel()
        finish(.failure(CancellationError()))
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? UIWindow()
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        if let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
            finish(.success(PasskeyCredential(
                id: credential.credentialID.base64URL, rawId: credential.credentialID.base64URL,
                response: PasskeyCredentialResponse(clientDataJSON: credential.rawClientDataJSON.base64URL,
                    authenticatorData: credential.rawAuthenticatorData.base64URL, signature: credential.signature.base64URL,
                    userHandle: credential.userID.isEmpty ? nil : credential.userID.base64URL)
            )))
        } else if let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
                  let attestation = credential.rawAttestationObject {
            finish(.success(PasskeyCredential(
                id: credential.credentialID.base64URL, rawId: credential.credentialID.base64URL,
                response: PasskeyCredentialResponse(clientDataJSON: credential.rawClientDataJSON.base64URL, attestationObject: attestation.base64URL)
            )))
        } else {
            finish(.failure(APIError(statusCode: 400, message: "Unsupported passkey credential")))
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        if let authorizationError = error as? ASAuthorizationError, authorizationError.code == .canceled {
            finish(.failure(APIError(statusCode: 499, message: "Passkey request was canceled")))
        } else {
            finish(.failure(error))
        }
    }
}

private extension Data {
    init?(base64URL value: String) {
        var encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        self.init(base64Encoded: encoded)
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private struct RawListMembership: Decodable {
    @CatalogueID var episodeId: Int
    var addedAt: Double
    var availability: ListAvailability
    var membership: ListMembership { ListMembership(episodeId: episodeId, addedAt: addedAt, availability: availability) }
}
private struct RawListSnapshot: Decodable {
    var `protocol`: Int; var accountId: String; var generation: String
    var listId: String; var revision: String; var items: [RawListMembership]
    var scope: StateScope { StateScope(protocol: `protocol`, accountId: accountId, generation: generation) }
}
private struct RawListAcknowledgement: Decodable {
    struct Result: Decodable { @CatalogueID var episodeId: Int; var status: StateResult }
    var `protocol`: Int; var accountId: String; var generation: String
    var clientId: String; var sequence: String; var listId: String; var revision: String; var results: [Result]
    var acknowledgement: ListAcknowledgement {
        ListAcknowledgement(scope: StateScope(protocol: `protocol`, accountId: accountId, generation: generation), clientId: clientId, sequence: sequence, listId: listId, revision: revision, results: results.map { ListChangeResult(episodeId: $0.episodeId, status: $0.status) })
    }
}

private struct RawEpisodeProgress: Decodable { @CatalogueID var episodeId: Int; var position: Double; var completed: Bool }
