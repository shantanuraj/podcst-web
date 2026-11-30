import Foundation
import CryptoKit
import Observation

@MainActor
@Observable
public final class LibraryStore {
    public private(set) var podcasts: [Podcast] = []
    public private(set) var isLoading = false
    public private(set) var hasLoaded = false
    public private(set) var error: String?

    private let api: APIClient
    private let session: SessionStore
    private let defaults: UserDefaults
    private let progressDirectory: URL
    private let guestKey = "guest.library.podcasts"
    private static let releasesPerPodcast = 2
    private enum ProgressOperation: Hashable { case refresh, restore, sync }
    private struct ProgressRequest {
        let id = UUID()
        let activity: UUID
        let accountID: String
    }
    private var progressErrors: [ProgressOperation: String] = [:]
    @ObservationIgnored private var progressRequests: [ProgressOperation: UUID] = [:]
    @ObservationIgnored private var unsavedProgress: [Int: PlaybackUpdate] = [:]
    let durable: DurableStateStore
    var syncPending: Bool { durable.pending }
    var syncBlocked: Bool { durable.blocked }
    var canUseSyncedState: Bool { durable.canUseSyncedState && unsavedProgress.isEmpty && !session.signInRequired }
    var syncError: String? { durable.error ?? error ?? progressErrors[.refresh] ?? progressErrors[.restore] ?? progressErrors[.sync] }
    var legacyProgress: [PlaybackProgressWriter.Update] { durable.legacyProgress }
    var unresolvedCount: Int { durable.unresolvedCount }

    public init(api: APIClient, session: SessionStore, defaults: UserDefaults = .standard, progressDirectory: URL? = nil) {
        self.api = api
        self.session = session
        self.defaults = defaults
        self.progressDirectory = progressDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Podcst/Progress", isDirectory: true)
        durable = DurableStateStore(directory: self.progressDirectory, api: api, authority: session, accountID: session.user?.id)
        do { try durable.importGuestSource(defaults.data(forKey: guestKey)) }
        catch { self.error = "Guest follows could not be migrated. Original data has been preserved." }
        let cached = session.user == nil ? nil : api.cachedSubscriptions()
        podcasts = session.user == nil ? loadGuest() : cached ?? []
        hasLoaded = cached != nil || !api.hasSession
    }

    public var newReleases: [Episode] {
        podcasts.flatMap {
            $0.episodes.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
                .prefix(Self.releasesPerPodcast)
        }
        .sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
    }

    func listeningEpisodes(including current: Episode?) -> [Episode] {
        var identities = Set<String>()
        return ((current.map { [$0] } ?? []) + newReleases).filter { identities.insert($0.identity).inserted }
    }

    func continuingEpisode(_ current: Episode?, position: TimeInterval) -> Episode? {
        guard let current else { return nil }
        let progress = progress(for: current)
        guard progress?.completed != true, (progress?.position ?? position) > 0 else { return nil }
        return current
    }

    func progress(for episode: Episode) -> EpisodeProgress? {
        guard !session.isLoading, let id = episode.id, let value = durable.position(id) else { return nil }
        return EpisodeProgress(episodeId: id, position: Double(value.positionSeconds), completed: value.completed)
    }

    private func activateState() async throws {
        guard session.accountWorkAllowed else { throw DurableStateFailure.suspended }
        try await durable.activate(accountID: session.user?.id)
        if let accountID = session.user?.id {
            let key = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
            try durable.importLegacyProgress(progressDirectory.appendingPathComponent(key + ".json"))
        }
    }

    private func beginProgressRequest(_ operation: ProgressOperation) -> ProgressRequest? {
        guard !Task.isCancelled, !session.isLoading, !session.signInRequired, let accountID = session.user?.id,
              api.accountID == accountID else { return nil }
        let request = ProgressRequest(activity: api.activityToken, accountID: accountID)
        progressRequests[operation] = request.id
        return request
    }

    private func isCurrent(_ request: ProgressRequest, operation: ProgressOperation) -> Bool {
        !Task.isCancelled && !session.isLoading && !session.signInRequired && session.user?.id == request.accountID &&
            api.activityToken == request.activity && progressRequests[operation] == request.id
    }

    private func finishProgressRequest(_ request: ProgressRequest, operation: ProgressOperation, failure: Error? = nil, durableActivity: UUID? = nil) {
        guard isCurrent(request, operation: operation), !(failure is CancellationError),
              (failure as? URLError)?.code != .cancelled,
              durableActivity == nil || durableActivity == durable.activityToken else { return }
        progressErrors[operation] = failure?.localizedDescription
    }

    func loadProgress(for episodes: [Episode]) async {
        let ids = episodes.compactMap(\.id)
        guard !ids.isEmpty, let request = beginProgressRequest(.refresh) else { return }
        var activity: UUID?
        do {
            try await activateState()
            guard isCurrent(request, operation: .refresh) else { return }
            activity = durable.activityToken
            try await durable.refreshProgress(ids: ids)
            finishProgressRequest(request, operation: .refresh)
        } catch {
            finishProgressRequest(request, operation: .refresh, failure: error, durableActivity: activity)
        }
    }

    public func isSubscribed(_ podcast: Podcast) -> Bool {
        podcast.id.map { durable.followedIDs.contains($0) } ?? (session.user == nil && durable.unresolvedGuest.contains { $0.identity == podcast.identity })
    }

    public func load(forceRefresh: Bool = false) async {
        guard !session.isLoading else { return }
        let accountID = session.user?.id
        let activity = api.activityToken
        isLoading = true
        defer {
            if api.activityToken == activity, session.user?.id == accountID {
                isLoading = false
                hasLoaded = true
            }
        }
        do {
            if accountID != nil {
                try await activateState()
                guard !session.signInRequired else { error = nil; progressErrors = [:]; return }
                await durable.flush()
                let subscriptions = try await api.refreshSubscriptions()
                guard api.activityToken == activity, session.user?.id == accountID, !Task.isCancelled else { return }
                guard durable.verified else { podcasts = []; return }
                podcasts = subscriptions.filter { podcast in
                    podcast.id.map { durable.followedIDs.contains($0) && !durable.unavailableIDs.contains($0) } ?? false
                }.map { incoming in incoming.preservingContent(of: podcasts.first { $0.identity == incoming.identity }) }
            } else {
                try await durable.activate(accountID: nil)
                podcasts = loadGuest()
                var refreshError: Error?
                for podcast in podcasts {
                    do {
                        try await loadGuestPodcast(podcast, forceRefresh: forceRefresh)
                    } catch {
                        guard session.user == nil, !session.isLoading, !Task.isCancelled else { return }
                        refreshError = error
                    }
                    guard session.user == nil, !session.isLoading, !Task.isCancelled else { return }
                }
                if let refreshError { throw refreshError }
            }
            error = nil
        } catch let failure {
            guard api.activityToken == activity, session.user?.id == accountID, !Task.isCancelled, !session.signInRequired else { return }
            error = failure.localizedDescription
        }
    }

    func useSyncedState(playback: PlaybackController) async {
        guard canUseSyncedState, !playback.isPlaying, !playback.isPlaybackRequested, playback.clip == nil else { return }
        let activity = api.activityToken
        let playbackToken = playback.progressActivityToken
        let episode = playback.currentEpisode
        do {
            try await durable.useSyncedState(episodeIDs: episode?.id.map { [$0] } ?? [], isCurrent: {
                self.unsavedProgress.isEmpty && self.api.activityToken == activity && !self.session.isLoading &&
                playback.progressActivityToken == playbackToken && !playback.isPlaying && !playback.isPlaybackRequested
            }, didRecover: {
                if let episode {
                    let position = episode.id.flatMap { self.durable.position($0)?.positionSeconds } ?? 0
                    playback.restore(episode, at: Double(position))
                }
            })
            guard api.activityToken == activity, !session.isLoading else { return }
            error = nil
            await load()
        } catch {
            guard api.activityToken == activity, !session.isLoading, !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.localizedDescription
        }
    }

    public func toggleSubscription(_ podcast: Podcast) async {
        guard !session.isLoading else { return }
        guard podcast.isPrivate != true || session.user != nil else { error = "Sign in to follow a private podcast"; return }
        let accountID = session.user?.id
        do {
            if durable.accountID != accountID { try await activateState() }
            else if accountID != nil && !durable.verified {
                do { try await activateState() } catch { self.error = "Changes saved locally; waiting for account verification." }
            }
            let followed = !isSubscribed(podcast)
            try durable.setFollow(podcast, followed: followed)
            api.retainPodcast(podcast, followed: followed)
            if followed { podcasts.append(podcast) } else { podcasts.removeAll { $0.identity == podcast.identity } }
            error = nil
            if accountID == nil, followed { try await loadGuestPodcast(podcast) }
            guard session.user?.id == accountID, !session.isLoading else { return }
            await durable.flush()
        } catch {
            guard session.user?.id == accountID, !session.isLoading, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func restoreProgress() async -> PlaybackProgress? {
        guard let request = beginProgressRequest(.restore) else { return nil }
        do {
            try await activateState()
            guard isCurrent(request, operation: .restore) else { return nil }
            await durable.flush(includeFollows: false)
            guard isCurrent(request, operation: .restore), !durable.progressPending,
                  !durable.progressBlocked, durable.verified else { return nil }
            let latest = try await api.currentProgress()
            guard isCurrent(request, operation: .restore), !durable.progressPending else { return nil }
            finishProgressRequest(request, operation: .restore)
            return latest
        } catch {
            finishProgressRequest(request, operation: .restore, failure: error)
            return nil
        }
    }

    public func saveProgress(_ update: PlaybackUpdate) {
        guard durable.accountID == session.user?.id else { error = "Playback remains local until this account is verified."; return }
        guard let id = update.episode.id else { error = "This episode has no canonical identity. Playback remains local."; return }
        do {
            try durable.setProgress(id: id, position: update.position, event: update.event ?? (update.completed ? .ended : .checkpoint))
            unsavedProgress[id] = nil
            error = nil
            Task { await durable.flush(includeFollows: false) }
        } catch { unsavedProgress[id] = update; self.error = error.localizedDescription }
    }

    func mark(_ episode: Episode, played: Bool) {
        guard durable.accountID == session.user?.id else { error = "Verify this account before saving progress."; return }
        guard let id = episode.id else { error = "Episode identity is unresolved."; return }
        do {
            try durable.setProgress(id: id, position: 0, event: played ? .played : .unplayed)
            Task { await durable.flush(includeFollows: false) }
        } catch { self.error = error.localizedDescription }
    }

    func reapplyLegacy(_ update: PlaybackProgressWriter.Update) {
        do { try durable.reapplyLegacy(update); Task { await durable.flush(includeFollows: false) } }
        catch { self.error = error.localizedDescription }
    }

    func flushProgress() async {
        guard let request = beginProgressRequest(.sync) else { return }
        do {
            try await activateState()
            guard isCurrent(request, operation: .sync) else { return }
            await durable.flush(includeFollows: false)
            finishProgressRequest(request, operation: .sync)
        } catch {
            finishProgressRequest(request, operation: .sync, failure: error)
        }
    }

    func checkpointAndSuspend() throws {
        for (id, update) in unsavedProgress {
            try durable.setProgress(id: id, position: update.position, event: update.event ?? (update.completed ? .ended : .checkpoint))
        }
        try durable.checkpointAndSuspend()
        unsavedProgress = [:]
    }
    func terminalErase(accountID: String) throws {
        let key = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
        let source = progressDirectory.appendingPathComponent(key + ".json")
        if FileManager.default.fileExists(atPath: source.path) { try FileManager.default.removeItem(at: source) }
        try durable.terminalErase(accountID: accountID)
    }

    func reapplyGuest(_ change: LocalProgress) {
        do { try durable.reapplyGuest(change); Task { await durable.flush(includeFollows: false) } }
        catch { self.error = error.localizedDescription }
    }

    public func resetProgressSync(accountID: String? = nil) async {
        guard unsavedProgress.isEmpty else { error = "Unable to suspend: playback changes still need device storage."; return }
        durable.selectAccount(accountID)
        error = nil
        progressErrors = [:]
        progressRequests = [:]
        podcasts = []
    }

    public func importFeeds(_ feeds: [String], expectedActivity: UUID? = nil) async {
        guard !feeds.isEmpty else { return }
        let selectedAccount = session.user?.id
        let activity = expectedActivity ?? api.activityToken
        var importToken = durable.activityToken
        guard api.activityToken == activity, !session.isLoading, durable.accountID == selectedAccount else {
            error = DurableStateFailure.suspended.localizedDescription
            return
        }
        do {
            guard feeds.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 4096 }) else { throw FeedContractError.invalidResponse }
            if selectedAccount != nil { try durable.stageImport(feeds) } else { try durable.stageGuestImport(feeds) }
            try await activateState()
            guard api.activityToken == activity, session.user?.id == selectedAccount, durable.accountID == selectedAccount else { throw CancellationError() }
            guard !session.signInRequired else { return }
            importToken = durable.activityToken
            if let accountID = selectedAccount {
                await durable.flush()
                guard api.activityToken == activity, durable.activityToken == importToken, let scope = durable.scope else { throw DurableStateFailure.suspended }
                _ = try FeedImportRequest.batches(feeds, scope: scope)
                let batches = try FeedImportRequest.batches(durable.pendingImportFeeds.filter { durable.importReady($0) }, scope: scope)
                for (offset, batch) in batches.enumerated() {
                    guard !Task.isCancelled, api.activityToken == activity, durable.activityToken == importToken, session.user?.id == accountID, durable.scope == scope else { throw CancellationError() }
                    let result: FollowResolution
                    do { result = try await api.resolveFollows(batch, scope: scope) }
                    catch {
                        guard !Task.isCancelled, api.activityToken == activity, durable.activityToken == importToken, session.user?.id == accountID, durable.scope == scope else { throw CancellationError() }
                        if let failure = error as? APIError, failure.statusCode == 429 || failure.statusCode >= 500 {
                            let delay = min(86400, max(1, failure.retryAfter ?? Double(FeedLimits.current.imports.retrySeconds)))
                            try durable.deferImport(batches.dropFirst(offset).flatMap { $0 }, seconds: Int(delay))
                        }
                        throw error
                    }
                    guard api.activityToken == activity, durable.activityToken == importToken, session.user?.id == accountID, durable.scope == scope,
                          result.protocol == 1, result.accountId == scope.accountId, result.generation == scope.generation,
                          result.items.map(\.index) == Array(batch.indices) else { throw DurableStateFailure.protocolViolation }
                    for item in result.items {
                        if let id = item.followed { try durable.resolvedImport(feed: batch[item.index], id: id) }
                        else if let delay = item.retrySeconds { try durable.deferImport([batch[item.index]], seconds: delay) }
                    }
                    if result.items.contains(where: { $0.followed == nil }) { error = "Some feeds need retry or are unavailable. Pending imports retained." }
                }
                await durable.flush()
            } else {
                let token = importToken
                for feed in durable.pendingImportFeeds {
                    guard !Task.isCancelled, durable.activityToken == token, session.user == nil, durable.accountID == nil, !session.isLoading else { throw CancellationError() }
                    do {
                        let podcast = try await api.podcast(feed: feed)
                        guard !Task.isCancelled, durable.activityToken == token, session.user == nil, durable.accountID == nil, !session.isLoading else { throw CancellationError() }
                        try durable.resolvedGuestImport(feed, podcast: podcast)
                    } catch {
                        if error is CancellationError { throw error }
                        self.error = "Some feeds need retry or are unavailable. Pending imports retained."
                    }
                }
                podcasts = durable.guestFollows
            }
        } catch {
            guard !Task.isCancelled, api.activityToken == activity, durable.activityToken == importToken,
                  session.user?.id == selectedAccount else { return }
            self.error = error.localizedDescription
        }
    }

    private func loadGuest() -> [Podcast] { durable.guestFollows + durable.unresolvedGuest }

    private func loadGuestPodcast(_ podcast: Podcast, forceRefresh: Bool = false) async throws {
        let token = api.activityToken
        var updated: Podcast
        if forceRefresh {
            updated = try await api.detail(of: podcast, forceRefresh: true)
        } else if let id = podcast.id {
            let page = try await api.episodes(podcastID: id, limit: Self.releasesPerPodcast)
            updated = podcast
            updated.episodes = page.episodes
            updated.episodeCount = page.total
            updated.freshness = page.freshness
            updated = updated.preservingContent(of: podcast)
        } else {
            updated = try await api.podcast(feed: podcast.feed)
        }
        guard api.activityToken == token, session.user == nil, !session.isLoading, !Task.isCancelled,
              let index = podcasts.firstIndex(of: podcast) else { return }
        try durable.cacheGuest(updated, replacing: podcast)
        podcasts[index] = updated
    }

}
