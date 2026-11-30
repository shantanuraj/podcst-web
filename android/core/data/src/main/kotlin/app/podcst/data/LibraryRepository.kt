package app.podcst.data

import app.podcst.database.SubscriptionEntity
import app.podcst.database.domain
import app.podcst.model.*
import app.podcst.network.ApiException
import app.podcst.network.PodcstApi
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

class LibraryRepository(
    private val api: PodcstApi,
    private val scopes: Scopes,
    private val catalog: CatalogRepository,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private class Round(val owner: Scope, val revision: Long?, val at: Long)

    private val durable = scopes.durable
    private val recovery = StateRecovery(api, scopes)
    private val sender = Mutex()
    private val backoff = Backoff(clock)
    @Volatile private var round: Round? = null
    val status = durable.status
    val podcasts: Flow<List<Podcast>> = scopes.current.flatMapLatest { scope ->
        combine(if (scope.accountId == null) scope.database.podcasts().observeSubscribed() else scope.database.podcasts().observeAll(), durable.revision, catalog.freshness) { rows, _, freshness ->
            val account = scope.accountId
            val visible = if (account == null) rows else {
                val state = runCatching { durable.account(account) }.getOrNull()
                val unavailable = state?.follows.orEmpty().filter { it.availability == StateAvailability.unavailable }.map { it.podcastId.value.toLong() }.toSet()
                rows.filter { it.id in state?.followed().orEmpty() && it.id !in unavailable }
            }
            visible.map { it.domain().copy(freshness = freshness[it.id]) }
        }
    }
    val subscribed: Flow<Set<String>> = scopes.current.flatMapLatest { owner ->
        combine(podcasts, durable.revision) { podcasts, _ ->
            owner.accountId?.let { account -> runCatching { durable.account(account).followed().mapTo(mutableSetOf()) { "podcast:$it" } }.getOrDefault(emptySet()) }
                ?: podcasts.mapTo(mutableSetOf()) { it.identity }
        }
    }
    val unavailable: Flow<List<Long>> = scopes.current.flatMapLatest { owner -> durable.revision.map {
        owner.accountId?.let { account -> runCatching { durable.account(account).let { state -> state.follows.filter { it.availability == StateAvailability.unavailable && it.podcastId.value.toLong() in state.followed() }.map { it.podcastId.value.toLong() } } }.getOrDefault(emptyList()) }.orEmpty()
    } }
    suspend fun removeUnavailable(id: Long) {
        val account = scopes.current.value.accountId ?: return
        durable.queueFollow(account, StateFollowChange(StateID(id.toString()), false))
        runCatching { poll() }.onFailure { if (it is CancellationException) throw it }
    }
    val newReleases: Flow<List<Episode>> = scopes.current.flatMapLatest { scope ->
        combine(scope.database.episodes().observeNewReleases(PlaybackRules.RELEASES_PER_PODCAST), podcasts) { rows, podcasts ->
            val ids = podcasts.mapNotNull { it.id }.toSet()
            rows.filter { scope.accountId == null || it.podcastId in ids }.map { it.domain() }
        }
    }

    suspend fun refresh(force: Boolean = false) = sync(explicit = true, force)

    suspend fun poll() = sync(explicit = false)

    private fun hydrated(owner: Scope) = round?.takeIf { it.owner === owner }?.revision

    private suspend fun guests(owner: Scope, force: Boolean) {
        durable.importGuestSource(owner.database.podcasts().subscribed().map { it.domain() })
        owner.database.subscriptions().replace(durable.guestFollows().map { SubscriptionEntity(it.feed, clock()) })
        var failed: Exception? = null
        for (podcast in durable.guestFollows()) {
            if (scopes.current.value !== owner) return
            catalog.store(listOf(podcast), owner = owner)
            owner.database.subscriptions().insert(SubscriptionEntity(podcast.feed, clock()))
            try { refreshGuest(podcast, force) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if ((failure as? ApiException)?.retryAfterSeconds != null) {
                    backoff.failed(failure)
                    throw failure
                }
                failed = failure
            }
        }
        round = Round(owner, null, clock())
        failed?.let { backoff.failed(it); throw it }
        backoff.reset()
    }

    private suspend fun sync(explicit: Boolean, force: Boolean = false) {
        val owner = scopes.current.value
        val account = owner.accountId
        val epoch = scopes.epoch
        if (account != null && !active(owner, epoch)) return
        sender.withLock {
            if (backoff.waiting) return@withLock
            val due = explicit || round?.takeIf { it.owner === owner }?.let { clock() - it.at >= SyncRules.libraryRefresh.inWholeMilliseconds } ?: true
            if (account == null) {
                if (due) guests(owner, force)
                return@withLock
            }
            if (!due && durable.account(account).let { it.followBlocked != null || it.followFlight == null && it.followQueued.isEmpty() }) return@withLock
            var syncGeneration = durable.account(account).generation
            try {
                recovery.follows(owner, epoch)
                syncGeneration = durable.account(account).generation
                if (!active(owner, epoch)) return@withLock
                if (durable.account(account).followBlocked != null) {
                    if (due) round = Round(owner, hydrated(owner), clock())
                    return@withLock
                }
                for (guest in durable.guestFollows()) {
                    val resolved = if (guest.id != null) guest else api.podcast(guest.feed)
                    if (!active(owner, epoch)) return@withLock
                    if (resolved.id != null) durable.unionGuest(account, listOf(resolved.copy(feed = guest.feed)))
                }
                do {
                    val flight = durable.freezeFollows(account).followFlight ?: break
                    if (flight.ack == null) {
                        val ack = api.changeFollows(flight.batch)
                        if (!active(owner, epoch)) return@withLock
                        durable.acknowledgeFollows(account, ack)
                    }
                    recovery.follows(owner, epoch)
                    if (!active(owner, epoch)) return@withLock
                } while (durable.account(account).followQueued.isNotEmpty())
                if (due || hydrated(owner) != durable.account(account).followRevision) {
                    val previews = api.subscriptions()
                    if (!active(owner, epoch)) return@withLock
                    val current = durable.account(account)
                    val unavailable = current.follows.filter { it.availability == StateAvailability.unavailable }.map { it.podcastId.value.toLong() }.toSet()
                    val visible = previews.filter { it.id in current.followed() && it.id !in unavailable }
                    catalog.store(visible, owner = owner)
                    owner.database.subscriptions().replace(visible.mapIndexed { index, podcast -> SubscriptionEntity(podcast.feed, clock() - index) })
                    round = Round(owner, current.followRevision, clock())
                }
                durable.clearError(account)
                backoff.reset()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (!active(owner, epoch) || durable.account(account).generation != syncGeneration) return@withLock
                durable.error(account, "Follow sync paused: ${failure.message}. Pending work retained.")
                val code = failure.fence
                if (failure.unauthenticated) scopes.suspendSync()
                else if (code != null) {
                    durable.change(account) { it.copy(followBlocked = code) }
                    durable.error(account, "Subscription syncing is paused. Saved changes are retained.")
                } else backoff.failed(failure)
                throw failure
            }
        }
    }
    private fun active(owner: Scope, epoch: Long) = scopes.current.value === owner && scopes.epoch == epoch && scopes.verified

    suspend fun toggle(podcast: Podcast, subscribed: Boolean) {
        val owner = scopes.current.value
        try {
            if (owner.accountId == null) {
                if (podcast.isPrivate) throw ApiException(401, "Sign in to follow a private podcast")
                durable.importGuestSource(owner.database.podcasts().subscribed().map { it.domain() })
                durable.guestFollow(podcast, !subscribed)
            } else {
                val resolved = if (podcast.id != null) podcast else catalog.load(podcast)
                if (scopes.current.value !== owner) return
                val id = resolved.id ?: error("Resolve this podcast before following")
                durable.queueFollow(owner.accountId, StateFollowChange(StateID(id.toString()), !subscribed))
            }
            catalog.store(listOf(podcast), owner = owner)
            if (subscribed) owner.database.subscriptions().delete(podcast.feed)
            else owner.database.subscriptions().insert(SubscriptionEntity(podcast.feed, clock()))
        } catch (failure: Exception) { durable.error(owner.accountId, "Follow could not be saved: ${failure.message}"); throw failure }
        runCatching { if (owner.accountId != null) poll() else if (!subscribed) refreshGuest(podcast, force = false) }.onFailure { if (it is CancellationException) throw it }
    }

    fun importScope(): () -> Boolean {
        val owner = scopes.current.value
        val epoch = scopes.epoch
        return { scopes.current.value === owner && scopes.epoch == epoch }
    }

    suspend fun import(feeds: List<String>, scopeCurrent: () -> Boolean = { true }): ImportResult {
        if (feeds.isEmpty()) return ImportResult(0, 0)
        val owner = scopes.current.value
        if (!scopeCurrent()) throw CancellationException("Import scope retired")
        val account = owner.accountId
        var succeeded = 0
        if (account != null) {
            val epoch = scopes.epoch
            val selected = feeds.distinct()
            require(selected.all { it.isNotEmpty() && it.length <= 4096 })
            durable.change(account) {
                val merged = (it.importFeeds + selected).distinct()
                check(merged.size <= FeedLimits.PENDING_PER_SCOPE || merged.size == it.importFeeds.size) { "Too many unresolved imports. Retry pending feeds first." }
                it.copy(importFeeds = merged)
            }
            check(active(owner, epoch)) { "Verify your account before importing. Pending inputs retained." }
            val snapshot = recovery.follows(owner, epoch)
            check(active(owner, epoch))
            check(durable.account(account).followBlocked == null) { "Subscription syncing is paused; imported feeds are retained." }
            val ready = selected.filter { (durable.account(account).importRetryAt[it] ?: 0L) <= clock() }
            val batches = FeedImportRequest.batches(account, snapshot.generation, ready)
            for ((offset, batch) in batches.withIndex()) {
                check(active(owner, epoch))
                val result = try { api.resolveSubscriptions(account, snapshot.generation, batch) }
                catch (failure: Exception) {
                    if (failure is CancellationException) throw failure
                    check(active(owner, epoch))
                    if (failure is ApiException && (failure.status == 429 || failure.status >= 500)) {
                        val retry = clock() + (failure.retryAfterSeconds ?: FeedLimits.RETRY_SECONDS.toLong()).coerceIn(1, SyncRules.retryAdviceLimit.inWholeSeconds) * 1000L
                        durable.change(account) { it.copy(importRetryAt = it.importRetryAt + batches.drop(offset).flatten().associateWith { retry }) }
                    }
                    throw failure
                }
                check(active(owner, epoch))
                validateStateScope(result.protocol, result.accountId, result.generation, account, snapshot.generation)
                check(result.items.map { it.index } == batch.indices.toList())
                for (item in result.items) {
                    val feed = batch[item.index]
                    val resolved = item.podcastId?.takeIf { item.status == FeedResolutionItem.Status.resolved }
                    if (resolved != null) {
                        durable.change(account) { state ->
                            check(state.generation == result.generation) { "Sync state changed; imported feeds are retained." }
                            state.copy(importFeeds = state.importFeeds - feed, importRetryAt = state.importRetryAt - feed, followQueued = state.followQueued.filterNot { it.podcastId == resolved } + StateFollowChange(resolved, true))
                        }
                        succeeded++
                    } else if (item.status == FeedResolutionItem.Status.retry) {
                        val retry = clock() + (item.retryAfterSeconds ?: FeedLimits.RETRY_SECONDS).toLong().coerceIn(1, SyncRules.retryAdviceLimit.inWholeSeconds) * 1000L
                        durable.change(account) { it.copy(importRetryAt = it.importRetryAt + (feed to retry)) }
                    }
                }
            }
            if (succeeded != feeds.distinct().size) durable.error(account, "Some feeds need retry or are unavailable. Pending imports retained.")
            return ImportResult(succeeded, feeds.distinct().size - succeeded)
        }
        val epoch = scopes.epoch
        val selected = feeds.distinct()
        durable.importGuestSource(owner.database.podcasts().subscribed().map { it.domain() })
        durable.queueGuestImports(selected)
        var cacheFailure: Exception? = null
        for (feed in selected) {
            if (scopes.current.value !== owner || scopes.epoch != epoch) break
            try {
                val podcast = api.podcast(feed)
                if (scopes.current.value !== owner || scopes.epoch != epoch) break
                if (podcast.isPrivate) continue
                durable.completeGuestImport(feed, podcast)
                succeeded++
                try {
                    catalog.store(listOf(podcast), owner = owner)
                    owner.database.subscriptions().insert(SubscriptionEntity(podcast.feed, clock()))
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (failure: Exception) { cacheFailure = failure }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { durable.error(null, "A feed could not be imported: ${failure.message}. It is retained for retry.") }
        }
        when {
            succeeded != selected.size -> durable.error(null, "Some imported feeds could not be followed. Remaining feeds are kept for retry.")
            cacheFailure != null -> durable.error(null, "Imported follows are saved; their local cache needs retry.")
            else -> durable.clearError(null)
        }
        return ImportResult(succeeded, selected.size - succeeded)
    }
    suspend fun retryImports(): ImportResult {
        val current = importScope()
        val feeds = scopes.current.value.accountId?.let { durable.account(it).importFeeds } ?: durable.guestImportFeeds()
        return import(feeds, current)
    }
    suspend fun opml(): String = Opml.document(scopes.database.podcasts().subscribed().map { it.domain() })

    private suspend fun refreshGuest(podcast: Podcast, force: Boolean) {
        val owner = scopes.current.value
        val updated = when {
            force -> catalog.load(podcast, force = true)
            podcast.id != null -> api.episodes(checkNotNull(podcast.id), limit = PlaybackRules.RELEASES_PER_PODCAST).let { podcast.copy(episodes = it.episodes, episodeCount = it.total, freshness = it.freshness) }
            else -> api.podcast(podcast.feed)
        }
        catalog.store(listOf(updated), owner = owner)
    }
}
