package app.podcst.model

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class FeedFreshness(
    val content: Content,
    val state: State,
    val checkedAtMs: Long? = null,
    val retryAtMs: Long? = null,
) {
    @Serializable(Content.Wire::class) enum class Content { cached, missing; internal object Wire : ClosedSet<Content>("FeedFreshness.Content", entries, missing) }
    @Serializable(State.Wire::class) enum class State { fresh, stale, pending, backoff, unavailable; internal object Wire : ClosedSet<State>("FeedFreshness.State", entries, unavailable) }

    fun recheckDelay(startedAt: Long, now: Long = System.currentTimeMillis()): Long? {
        if (state != State.pending && state != State.backoff) return null
        val delay = maxOf(FeedLimits.RECHECK_SECONDS * 1000L, (retryAtMs ?: now + FeedLimits.RECHECK_SECONDS * 1000L) - now)
        return delay.takeIf { it < FeedLimits.POLL_WINDOW_SECONDS * 1000L - (now - startedAt) }
    }

    val message: String get() = when (state) {
        State.pending -> if (content == Content.missing) "Preparing episodes…" else "Refreshing. Cached episodes remain available."
        State.backoff -> "Updates delayed. Existing content is retained."
        State.unavailable -> "Content temporarily unavailable. Existing follows are retained."
        State.stale -> "Cached episodes. Updates have not been checked recently."
        State.fresh -> "Up to date"
    }

    init { require(listOfNotNull(checkedAtMs, retryAtMs).all { it in 0..9007199254740991L }) }
}

@Serializable
data class FeedImportRequest(val protocol: Int, val accountId: String, val generation: String, val feedUrls: List<String>) {
    companion object {
        fun batches(accountId: String, generation: String, feeds: List<String>): List<List<String>> {
            val batches = mutableListOf<List<String>>()
            var batch = mutableListOf<String>()
            fun fits(urls: List<String>) = Json.encodeToString(serializer(), FeedImportRequest(1, accountId, generation, urls)).toByteArray(Charsets.UTF_8).size <= FeedLimits.BODY_BYTES
            for (feed in feeds) {
                require(feed.isNotEmpty() && feed.length <= 4096)
                if (batch.size == FeedLimits.IMPORT_ITEMS || !fits(batch + feed)) {
                    if (batch.isNotEmpty()) batches.add(batch)
                    batch = mutableListOf()
                }
                batch.add(feed)
                require(fits(batch))
            }
            if (batch.isNotEmpty()) batches.add(batch)
            return batches
        }
    }
}

@Serializable
data class FeedRefreshResponse(val podcastId: StateID, val freshness: FeedFreshness)

@Serializable
data class FeedResolutionItem(
    val index: Int,
    val podcastId: StateID? = null,
    val status: Status,
    val retryAfterSeconds: Int? = null,
) {
    @Serializable(Status.Wire::class) enum class Status { resolved, retry, unavailable; internal object Wire : ClosedSet<Status>("FeedResolutionItem.Status", entries, unavailable) }
}
