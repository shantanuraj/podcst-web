package app.podcst.data

import app.podcst.database.PodcstDatabase
import app.podcst.model.*
import app.podcst.network.testing.Call
import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.PlaybackFixtures
import app.podcst.network.testing.Reply
import app.podcst.network.testing.StateFixtures
import java.io.File
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.time.Duration
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ForegroundSyncTest {
    private class App(val scopes: Scopes, val foreground: ForegroundSync, val progress: ProgressRepository, val library: LibraryRepository)

    private val application = RuntimeEnvironment.getApplication()
    private val directory = File(application.noBackupFilesDir, UUID.randomUUID().toString()).apply { mkdirs() }
    private val scheduler = object : WorkScheduler { override fun syncProgress() = Unit; override fun refreshFeeds() = Unit }
    private val json = Json { encodeDefaults = true }
    private val state = StateFixtures(ACCOUNT) { Reply("null") }
    private val asked = CopyOnWriteArrayList<Pair<Duration, Call>>()
    private var now = Duration.ZERO
    private var refusal: (Call) -> Reply? = { null }
    private var followed = setOf<Long>()
    private var revision = 0L
    private var opened: Scopes? = null

    @After fun close() {
        opened?.let { scopes -> val owner = scopes.current.value; scopes.close(); PodcstDatabase.delete(application, owner.key) }
        directory.deleteRecursively()
    }

    private fun TestScope.open(account: String?): App {
        val clock = { now.inWholeMilliseconds }
        val session = sessionOf(account)
        val scopes = Scopes(application, session, DurableState(File(directory, "state.json"))).also { opened = it }
        val api = FakeServer { call -> asked += now to call; refusal(call) ?: answer(call) }.api
        val library = LibraryRepository(api, scopes, CatalogRepository(api, scopes, clock), clock)
        val progress = ProgressRepository(api, scopes, scheduler, clock)
        val stars = StarRepository(File(directory, "stars.json"), api.starRemote(), backgroundScope, session, clock, UnconfinedTestDispatcher(testScheduler)).also { it.resumeSync(account) }
        return App(scopes, ForegroundSync(stars, progress, library), progress, library)
    }

    private fun answer(call: Call): Reply = when {
        call.path == "/api/auth/session" -> Reply(FakeServer.USER.replace("u1", ACCOUNT))
        call.path == "/api/lists" -> Reply("""{"protocol":1,"accountId":"$ACCOUNT","generation":"${state.generation}","lists":[{"id":"$LIST","kind":"starred","name":null,"revision":"0","itemCount":0}]}""")
        call.path == "/api/lists/$LIST/items" -> Reply("""{"protocol":1,"accountId":"$ACCOUNT","generation":"${state.generation}","listId":"$LIST","revision":"0","items":[]}""")
        call.path == "/api/progress" -> state.route(call)
        call.path == "/api/subscriptions" && call.method == "POST" -> follow(json.decodeFromString(call.body))
        call.path == "/api/subscriptions" && call.query == MEMBERSHIP -> Reply(json.encodeToString(StateSnapshot(1, ACCOUNT, state.generation, StateRevision(revision.toString()), followed.map { StateFollowItem(StateID(it.toString()), StateID(revision.toString()), null, StateAvailability.available) })))
        call.path == "/api/subscriptions" -> Reply(followed.joinToString(",", "[", "]") { """{"id":"$it","feed":"https://feed.test/$it","title":"Podcast $it","episodes":[],"freshness":$FRESH}""" })
        call.path == PAGE -> Reply("""{"freshness":$FRESH,"episodes":[],"total":0,"hasMore":false}""")
        else -> error("Unexpected ${call.method} ${call.path}")
    }

    private fun follow(batch: StateBatch<StateFollowChange>): Reply {
        for (change in batch.changes) {
            revision++
            followed = if (change.followed) followed + change.podcastId.value.toLong() else followed - change.podcastId.value.toLong()
        }
        return Reply(json.encodeToString(StateAcknowledgement(1, ACCOUNT, state.generation, batch.clientId, batch.sequence, StateRevision(revision.toString()), batch.changes.map { StateFollowResult(it.podcastId, StateResult.applied) })))
    }

    private suspend fun App.idle(until: Duration) {
        while (now < until) {
            now += SyncRules.foregroundTick
            foreground.tick()
        }
    }

    private fun times(matches: (Call) -> Boolean) = asked.filter { matches(it.second) }.map { it.first }
    private val starred = { call: Call -> call.path == "/api/auth/session" || call.path.startsWith("/api/lists") }
    private val membership = { call: Call -> call.path == "/api/subscriptions" && call.method == "GET" && call.query == MEMBERSHIP }
    private val previews = { call: Call -> call.path == "/api/subscriptions" && call.method == "GET" && call.query == null }
    private val progress = { call: Call -> call.path == "/api/progress" }
    private val pages = { call: Call -> call.path == PAGE }

    @Test fun anIdleAccountSpendsTheStarredCycleAndOneLibraryReadPerInterval() = runTest {
        val app = open(ACCOUNT)
        app.foreground.refresh()
        assertEquals(
            listOf("/api/auth/session", "/api/lists", "/api/lists/$LIST/items", "/api/lists/$LIST/items", "/api/progress", "/api/subscriptions", "/api/subscriptions"),
            asked.map { it.second.path },
        )
        asked.clear()

        val window = 30.minutes
        app.idle(window)
        val iosIdleBudget = (window / SyncRules.idleRefresh).toInt() * STARRED_CYCLE
        val libraryReads = (window / SyncRules.libraryRefresh).toInt()
        assertEquals("iOS spends one Starred cycle per idle interval and nothing else", iosIdleBudget, times(starred).size)
        assertEquals(List(iosIdleBudget) { SyncRules.idleRefresh * (it / STARRED_CYCLE + 1) }, times(starred))
        assertEquals(0, times(progress).size)
        assertEquals(List(libraryReads) { SyncRules.libraryRefresh * (it + 1) }, times(membership))
        assertEquals(times(membership), times(previews))
        assertEquals(iosIdleBudget + libraryReads * 2, asked.size)
        assertEquals(120, iosIdleBudget)
        assertEquals(124, asked.size)
    }

    @Test fun queuedProgressAndFollowsAreSentOnTheNextTick() = runTest {
        val app = open(ACCOUNT)
        app.foreground.refresh()
        asked.clear()
        app.progress.record(PlaybackFixtures.episode(1), 42.seconds, false)
        app.scopes.durable.queueFollow(ACCOUNT, StateFollowChange(StateID("7"), true))
        assertTrue(asked.isEmpty())

        app.idle(SyncRules.foregroundTick)
        assertEquals(1, asked.count { it.second.path == "/api/progress" && it.second.method == "PUT" })
        assertEquals(1, asked.count { it.second.path == "/api/subscriptions" && it.second.method == "POST" })
        assertEquals("a changed membership revision reads the previews once", 1, times(previews).size)
        assertFalse(app.scopes.durable.account(ACCOUNT).pending)
        assertEquals(setOf(7L), app.scopes.durable.account(ACCOUNT).followed())
        assertEquals(listOf(7L), app.library.podcasts.first().map { it.id })

        val settled = asked.size
        app.idle(SyncRules.foregroundTick * 2)
        assertEquals(settled, asked.size)
    }

    @Test fun retryAfterOnAReadSuppressesThatPathUntilItElapses() = runTest {
        val app = open(ACCOUNT)
        app.foreground.refresh()
        asked.clear()
        val advice = 300.seconds
        refusal = { call -> Reply("""{"code":"rate_limited","message":"Slow down"}""", 429, retryAfter = advice.inWholeSeconds).takeIf { call.path == "/api/lists" || membership(call) } }

        app.idle(SyncRules.libraryRefresh)
        assertEquals(listOf(60.seconds, 60.seconds + advice, 60.seconds + advice * 2), times { it.path == "/api/lists" })
        assertEquals(listOf(SyncRules.libraryRefresh), times(membership))
        assertTrue(times(previews).isEmpty())

        refusal = { null }
        app.library.refresh()
        app.idle(SyncRules.libraryRefresh + advice - SyncRules.foregroundTick)
        assertEquals(listOf(SyncRules.libraryRefresh), times(membership))
        assertEquals(60.seconds + advice * 3, times { it.path == "/api/lists" }[3])

        app.idle(SyncRules.libraryRefresh + advice)
        assertEquals(listOf(SyncRules.libraryRefresh, SyncRules.libraryRefresh + advice), times(membership))
        assertEquals(listOf(SyncRules.libraryRefresh + advice), times(previews))
    }

    @Test fun anIdleGuestReadsOneEpisodePagePerFollowedPodcastPerLibraryInterval() = runTest {
        val app = open(null)
        val follows = listOf(11L, 12L, 13L).map { Podcast(id = it, feed = "https://feed.test/$it", title = "Podcast $it") }
        follows.forEach { app.scopes.durable.guestFollow(it, true) }
        app.foreground.refresh()
        assertEquals(List(follows.size) { PAGE }, asked.map { it.second.path })
        asked.clear()

        app.idle(SyncRules.libraryRefresh - SyncRules.foregroundTick)
        assertTrue("iOS asks nothing of the server for an idle guest", asked.isEmpty())
        app.idle(SyncRules.libraryRefresh * 2)
        assertEquals(follows.flatMap { listOf(SyncRules.libraryRefresh, SyncRules.libraryRefresh * 2) }.sorted(), times(pages))
        assertEquals(follows.size * 2, asked.size)

        val advice = 600.seconds
        refusal = { Reply("""{"code":"rate_limited","message":"Slow down"}""", 429, retryAfter = advice.inWholeSeconds) }
        app.idle(SyncRules.libraryRefresh * 3)
        assertEquals("a refused round stops at the first refusal", follows.size * 2 + 1, asked.size)
        refusal = { null }
        app.library.refresh()
        app.idle(SyncRules.libraryRefresh * 3 + advice - SyncRules.foregroundTick)
        assertEquals(follows.size * 2 + 1, asked.size)
        app.idle(SyncRules.libraryRefresh * 3 + advice)
        assertEquals(List(follows.size) { SyncRules.libraryRefresh * 3 + advice }, times(pages).takeLast(follows.size))
        assertEquals(follows.size * 3 + 1, asked.size)
    }

    private companion object {
        const val ACCOUNT = "owner"
        const val LIST = "0c339753-cb50-477c-843e-e641b414a060"
        const val MEMBERSHIP = "view=membership"
        const val PAGE = "/api/feed/episodes"
        const val STARRED_CYCLE = 4
        const val FRESH = """{"content":"cached","state":"fresh","checkedAtMs":1791499200000,"retryAtMs":null}"""
    }
}
