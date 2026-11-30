package app.podcst.data

import app.podcst.database.PodcstDatabase
import app.podcst.database.SubscriptionEntity
import app.podcst.database.entity
import app.podcst.model.*
import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.Reply
import java.io.IOException
import java.net.SocketTimeoutException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.first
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

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LibraryRepositoryTest {
    private val context = RuntimeEnvironment.getApplication()
    private val scopes = Scopes(context, null)
    private val generation = "17adbd84-d0e4-4e2d-ad9f-b084efee3211"
    private val guest = Podcast(id = 9007199254740993, feed = "https://guest.test/rss", title = "Guest")
    private val json = Json { encodeDefaults = true }
    @After fun close() { val owner = scopes.current.value; scopes.close(); PodcstDatabase.delete(context, owner.key) }
    private val freshness = """{"content":"cached","state":"fresh","checkedAtMs":1791499200000,"retryAtMs":null}"""
    private fun library(server: FakeServer) = LibraryRepository(server.api, scopes, CatalogRepository(server.api, scopes))

    @Test fun automaticGuestUnionAndOfflineUnfollowSurviveAccountRoundTripWithoutUploadingCachedShows() = runTest {
        scopes.durable.guestFollow(guest, true)
        scopes.switch("owner"); scopes.resumeSync("owner")
        val cached = Podcast(id = 2, feed = "https://cache.test/rss", title = "Not intent")
        scopes.database.podcasts().upsert(listOf(cached.entity(null, false)))
        scopes.database.subscriptions().insert(SubscriptionEntity(cached.feed, 1))
        var followed = false
        var revision = 0L
        var offline = false
        val server = FakeServer { call ->
            if (offline) throw IOException("offline")
            if (call.body.isNotEmpty()) {
                val batch = json.decodeFromString<StateBatch<StateFollowChange>>(call.body)
                assertTrue(batch.changes.all { it.podcastId.value == guest.id.toString() })
                followed = batch.changes.last().followed; revision++
                Reply(json.encodeToString(StateAcknowledgement(1, "owner", generation, batch.clientId, batch.sequence, StateRevision(revision.toString()), batch.changes.map { StateFollowResult(it.podcastId, StateResult.applied) })))
            } else if (call.query == "view=membership") Reply(json.encodeToString(StateSnapshot(1, "owner", generation, StateRevision(revision.toString()), if (followed) listOf(StateFollowItem(StateID(guest.id.toString()), StateID(revision.toString()), null, StateAvailability.available)) else emptyList())))
            else Reply("[]")
        }
        val library = library(server)
        library.refresh()
        assertTrue(followed)
        assertTrue(scopes.durable.guestFollows().isEmpty())
        library.refresh()
        assertEquals(1, server.calls.count { it.body.isNotEmpty() })
        offline = true
        library.toggle(guest, subscribed = true)
        assertFalse(scopes.durable.account("owner").followed().contains(guest.id))
        assertTrue(scopes.durable.status.value.pending)
        scopes.switch("other"); scopes.resumeSync("other")
        assertFalse(scopes.durable.status.value.pending)
        scopes.switch("owner"); scopes.resumeSync("owner")
        assertTrue(scopes.durable.status.value.pending)
        scopes.switch(null); scopes.resumeSync(null)
        library(FakeServer { Reply("[]") }).refresh()
        assertTrue(scopes.database.podcasts().subscribed().isEmpty())
    }

    @Test fun failedMembershipReadIsNotEmptyTruthAndUnavailableRowsNeverExposeCachedMetadata() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        scopes.database.podcasts().upsert(listOf(guest.entity(null, false)))
        scopes.database.subscriptions().insert(SubscriptionEntity(guest.feed, 1))
        scopes.durable.installFollows("owner", StateSnapshot(1, "owner", generation, StateRevision("1"), listOf(StateFollowItem(StateID(guest.id.toString()), StateID("1"), null, StateAvailability.available))))
        val failed = library(FakeServer { throw IOException("offline") })
        assertTrue(runCatching { failed.refresh() }.isFailure)
        assertTrue(scopes.durable.account("owner").followed().isNotEmpty())
        assertNotNull(failed.status.value.error)
        scopes.durable.installFollows("owner", StateSnapshot(1, "owner", generation, StateRevision("1"), listOf(StateFollowItem(StateID(guest.id.toString()), StateID("1"), null, StateAvailability.unavailable))))
        assertTrue(failed.podcasts.first().isEmpty())
        assertEquals(listOf(guest.id), failed.unavailable.first())
    }

    @Test fun successfulSubscriptionRetryClearsTimeoutAfterBackoff() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        for (failedQuery in listOf("view=membership", null)) {
            var now = 0L
            var failing = true
            val server = FakeServer { call ->
                if (failing && call.query == failedQuery) throw SocketTimeoutException("The request timed out")
                if (call.query == "view=membership") Reply(json.encodeToString(StateSnapshot<StateFollowItem>(1, "owner", generation, StateRevision("0"), emptyList())))
                else Reply("[]")
            }
            val library = LibraryRepository(server.api, scopes, CatalogRepository(server.api, scopes), clock = { now })
            assertTrue(runCatching { library.refresh() }.exceptionOrNull() is SocketTimeoutException)
            assertTrue(library.status.value.error!!.contains("The request timed out"))
            val requests = server.calls.size

            failing = false
            library.refresh()
            assertEquals(requests, server.calls.size)
            assertNotNull(library.status.value.error)

            now += 30_000
            library.refresh()
            assertTrue(server.calls.size > requests)
            assertNull(library.status.value.error)
            assertFalse(library.status.value.blocked)
        }
    }

    @Test fun blockedIdleFollowsRecoverFromMembershipWithoutSendingCachedState() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        val stale = "17adbd84-d0e4-4e2d-ad9f-b084efee3212"
        scopes.durable.installFollows("owner", StateSnapshot<StateFollowItem>(1, "owner", stale, StateRevision("25"), emptyList()))
        scopes.durable.change("owner") { it.copy(followBlocked = RECOVERY_REQUIRED) }
        val server = FakeServer { call ->
            if (call.path == "/api/progress") Reply(json.encodeToString(StateSnapshot<StateProgressItem>(1, "owner", generation, StateRevision("0"), emptyList())))
            else if (call.query == "view=membership") Reply(json.encodeToString(StateSnapshot(1, "owner", generation, StateRevision("1"), listOf(StateFollowItem(StateID(guest.id.toString()), StateID("1"), null, StateAvailability.available)))))
            else Reply("[]")
        }
        library(server).refresh()
        assertEquals(generation, scopes.durable.account("owner").generation)
        assertEquals(setOf(guest.id), scopes.durable.account("owner").followed())
        assertFalse(scopes.durable.status.value.blocked)
        assertNull(scopes.durable.status.value.error)
        assertTrue(server.calls.all { it.body.isEmpty() })
    }

    @Test fun followRefusalsAreRetriedUnlessTheServerFencesTheStream() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        var now = 0L
        var refusal: Reply? = null
        var revision = 0L
        val server = FakeServer { call ->
            if (call.method == "POST") refusal ?: json.decodeFromString<StateBatch<StateFollowChange>>(call.body).let { batch ->
                revision++
                Reply(json.encodeToString(StateAcknowledgement(1, "owner", generation, batch.clientId, batch.sequence, StateRevision(revision.toString()), batch.changes.map { StateFollowResult(it.podcastId, StateResult.applied) })))
            } else if (call.query == "view=membership") Reply(json.encodeToString(StateSnapshot(1, "owner", generation, StateRevision(revision.toString()), if (revision == 0L) emptyList() else listOf(StateFollowItem(StateID(guest.id.toString()), StateID(revision.toString()), null, StateAvailability.available)))))
            else Reply("[]")
        }
        val library = LibraryRepository(server.api, scopes, CatalogRepository(server.api, scopes), clock = { now })
        fun writes() = server.calls.filter { it.method == "POST" }.map { it.body }
        scopes.durable.queueFollow("owner", StateFollowChange(StateID(guest.id.toString()), true))
        val refusals = listOf(
            Reply("""{"code":"update_required","message":"Update Podcst to keep using this app"}""", 426, retryAfter = 3600),
            Reply("""{"code":"x-future","message":"Later"}""", 422),
            Reply("""{"code":"invalid_request","message":"Invalid state changes"}""", 400),
            Reply("""{"code":"request_forbidden","message":"Request not permitted"}""", 403),
            Reply("""{"code":"not_found","message":"Missing"}""", 404),
            Reply("""{"code":"request_too_large","message":"State request too large"}""", 413),
        )
        for (reply in refusals) {
            refusal = reply
            assertTrue(runCatching { library.poll() }.isFailure)
            assertNull(scopes.durable.account("owner").followBlocked)
            assertFalse(scopes.durable.status.value.blocked)
            assertEquals(writes().first(), writes().last())
            val sent = writes().size
            now += 1_000
            library.poll()
            assertEquals(sent, writes().size)
            now += 3_600_000
        }
        assertEquals("POST /api/subscriptions", server.api.updateRequired.value)
        assertEquals(refusals.size, writes().size)

        refusal = Reply("""{"code":"sequence_conflict","message":"State stream is blocked"}""", 409)
        assertTrue(runCatching { library.poll() }.isFailure)
        assertEquals("sequence_conflict", scopes.durable.account("owner").followBlocked)
        val frozen = scopes.durable.account("owner").followFlight
        assertNotNull(frozen)
        now += 3_600_000
        library.poll()
        assertEquals(refusals.size + 1, writes().size)
        assertEquals(frozen, scopes.durable.account("owner").followFlight)

        scopes.durable.change("owner") { it.copy(followBlocked = null) }
        refusal = null
        library.poll()
        assertEquals(List(refusals.size + 2) { writes().first() }, writes())
        assertNull(server.api.updateRequired.value)
        assertFalse(scopes.durable.account("owner").pending)
        assertEquals(setOf(guest.id), scopes.durable.account("owner").followed())
    }

    @Test fun aResolutionStatusThisBuildDoesNotKnowNeverBecomesAFollow() = runTest {
        val account = "3f9a6c2e8b1d4f7a0c5e9b2d6a8f1c3e7b4d0a92"
        scopes.switch(account); scopes.resumeSync(account)
        val now = 1_000L
        val feeds = listOf("https://resolved.test/rss", "https://later.test/rss", "https://retry.test/rss")
        val server = FakeServer { call ->
            if (call.path.endsWith("resolve")) Reply(java.io.File(System.getProperty("podcst.contracts"), "fixtures/future/follow-resolution.json").readText())
            else Reply(json.encodeToString(StateSnapshot<StateFollowItem>(1, account, generation, StateRevision("0"), emptyList())))
        }
        val library = LibraryRepository(server.api, scopes, CatalogRepository(server.api, scopes), clock = { now })
        assertEquals(ImportResult(1, 2), library.import(feeds))
        val state = scopes.durable.account(account)
        assertEquals(listOf(StateFollowChange(StateID("910001"), true)), state.followQueued)
        assertEquals(feeds.drop(1), state.importFeeds)
        assertEquals(mapOf(feeds.last() to now + FeedLimits.RETRY_SECONDS * 1000L), state.importRetryAt)
    }

    @Test fun delayedImportResolutionCannotEnqueueOldIdentityAfterRecovery() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val feed = "https://pending.test/rss"
        val server = FakeServer { call ->
            if (call.path.endsWith("resolve")) {
                arrived.complete(Unit)
                runBlocking { release.await() }
                Reply(json.encodeToString(FollowResolution(1, "owner", generation, listOf(FeedResolutionItem(0, StateID("152"), FeedResolutionItem.Status.resolved, null)))))
            } else Reply(json.encodeToString(StateSnapshot<StateFollowItem>(1, "owner", generation, StateRevision("25"), emptyList())))
        }
        val importing = async { runCatching { library(server).import(listOf(feed)) } }
        arrived.await()
        val replacement = "17adbd84-d0e4-4e2d-ad9f-b084efee3212"
        val expected = scopes.durable.account("owner")
        scopes.durable.recover("owner", expected, RecoverySnapshots(
            listOf(StateSnapshot<StateProgressItem>(1, "owner", replacement, StateRevision("1"), emptyList())),
            StateSnapshot<StateFollowItem>(1, "owner", replacement, StateRevision("1"), emptyList()), emptyList(),
        ))
        release.complete(Unit)
        assertTrue(importing.await().isFailure)
        val state = scopes.durable.account("owner")
        assertEquals(replacement, state.generation)
        assertEquals(listOf(feed), state.importFeeds)
        assertTrue(state.followQueued.isEmpty())
        assertNull(state.followFlight)
        assertNull(state.followBlocked)
    }

    @Test fun guestImportContinuesAfterFailureAndRetriesOnlyRemainingFeedsAfterRestart() = runTest {
        val bad = "https://bad.test/rss"
        val good = "https://good.test/rss"
        val private = "https://private.test/rss"
        val server = FakeServer { call ->
            when (call.query?.substringAfter("url=")) {
                bad -> Reply("""{"message":"Feed unavailable"}""", 502)
                good -> Reply("""{"id":"9007199254740993","feed":"$good","title":"Good","episodes":[],"freshness":$freshness}""")
                private -> Reply("""{"id":"2","feed":"$private","title":"Private","isPrivate":true,"freshness":$freshness}""")
                else -> error("Unexpected import request")
            }
        }
        assertEquals(ImportResult(1, 2), library(server).import(listOf(bad, good, private, good)))
        assertEquals(listOf(bad, good, private), server.calls.map { it.query?.substringAfter("url=") })
        assertEquals(listOf(bad, private), scopes.durable.guestImportFeeds())
        assertEquals(listOf(good), scopes.durable.guestFollows().map { it.feed })
        assertEquals(listOf(good), scopes.database.podcasts().subscribed().map { it.feed })
        scopes.close()
        val restarted = Scopes(context, null)
        try {
            val retry = FakeServer { call ->
                val feed = call.query!!.substringAfter("url=")
                Reply("""{"id":"${if (feed == bad) 3 else 2}","feed":"$feed","title":"Recovered","episodes":[],"freshness":$freshness}""")
            }
            val library = LibraryRepository(retry.api, restarted, CatalogRepository(retry.api, restarted))
            assertEquals(ImportResult(2, 0), library.retryImports())
            assertEquals(listOf(bad, private), retry.calls.map { it.query?.substringAfter("url=") })
            assertTrue(restarted.durable.guestImportFeeds().isEmpty())
            assertEquals(setOf(bad, good, private), restarted.database.podcasts().subscribed().map { it.feed }.toSet())
        } finally { restarted.close() }
    }

    @Test fun guestImportScopeChangeKeepsUnprocessedSourcesInsteadOfFollowingIntoAnotherAccount() = runTest {
        val arrived = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
        val feeds = listOf("https://first.test/rss", "https://second.test/rss")
        val server = FakeServer {
            arrived.complete(Unit)
            runBlocking { release.await() }
            Reply("""{"id":"1","feed":"${feeds.first()}","title":"Late","episodes":[],"freshness":$freshness}""")
        }
        val importing = async { library(server).import(feeds) }
        arrived.await()
        scopes.switch("owner"); scopes.resumeSync("owner")
        release.complete(Unit)
        assertEquals(ImportResult(0, 2), importing.await())
        assertEquals(feeds, scopes.durable.guestImportFeeds())
        assertTrue(scopes.durable.guestFollows().isEmpty())
        assertTrue(scopes.durable.account("owner").followQueued.isEmpty())
        assertEquals(1, server.calls.size)
    }

    @Test fun retiredDocumentIntakeCannotStageFeedsInANewerAccount() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        val server = FakeServer { error("Retired input must not make requests") }
        val library = library(server)
        val current = library.importScope()
        scopes.switch("other"); scopes.resumeSync("other")
        assertTrue(runCatching { library.import(listOf("https://example.invalid/retired"), current) }.exceptionOrNull() is kotlinx.coroutines.CancellationException)
        assertTrue(scopes.durable.account("owner").importFeeds.isEmpty())
        assertTrue(scopes.durable.account("other").importFeeds.isEmpty())
        assertTrue(server.calls.isEmpty())
    }

    @Test fun offlineBootstrapAndUnverifiedAccountRetainSelectedImportsWithoutCreatingFollows() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        val first = "https://example.invalid/offline"
        val server = FakeServer { throw IOException("offline") }
        val library = library(server)
        assertTrue(runCatching { library.import(listOf(first)) }.isFailure)
        assertEquals(listOf(first), scopes.durable.account("owner").importFeeds)
        assertTrue(scopes.durable.account("owner").followQueued.isEmpty())
        val requests = server.calls.size
        scopes.suspendSync()
        val second = "https://example.invalid/unverified"
        assertTrue(runCatching { library.import(listOf(second)) }.isFailure)
        assertEquals(requests, server.calls.size)
        assertEquals(listOf(first, second), scopes.durable.account("owner").importFeeds)
        assertTrue(scopes.durable.account("owner").followQueued.isEmpty())
    }

    @Test fun retryableImportWaitsAcrossRestartAndRetainsOtherPendingWork() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        var now = System.currentTimeMillis()
        val feed = "https://retry.test/rss"
        val server = FakeServer { call ->
            if (call.path.endsWith("resolve")) Reply(json.encodeToString(FollowResolution(1, "owner", generation, listOf(FeedResolutionItem(0, null, FeedResolutionItem.Status.retry, 60)))))
            else Reply(json.encodeToString(StateSnapshot<StateFollowItem>(1, "owner", generation, StateRevision("0"), emptyList())))
        }
        val library = LibraryRepository(server.api, scopes, CatalogRepository(server.api, scopes), clock = { now })
        assertEquals(ImportResult(0, 1), library.import(listOf(feed)))
        scopes.close()
        val restarted = Scopes(context, "owner")
        try {
            restarted.resumeSync("owner")
            val retry = LibraryRepository(server.api, restarted, CatalogRepository(server.api, restarted), clock = { now })
            assertEquals(ImportResult(0, 1), retry.retryImports())
            assertEquals(1, server.calls.count { it.path.endsWith("resolve") })
            assertEquals(listOf(feed), restarted.durable.account("owner").importFeeds)
            now += 60000
            retry.retryImports()
            assertEquals(2, server.calls.count { it.path.endsWith("resolve") })
        } finally { restarted.close() }
    }

    @Test fun opmlResolutionQueuesOnlySuccessfulIdsAndRetainsFailuresForRetry() = runTest {
        scopes.switch("owner"); scopes.resumeSync("owner")
        val server = FakeServer { call ->
            if (call.path.endsWith("resolve")) Reply(json.encodeToString(FollowResolution(1, "owner", generation, listOf(FeedResolutionItem(0, StateID("9007199254740993"), FeedResolutionItem.Status.resolved, null), FeedResolutionItem(1, null, FeedResolutionItem.Status.unavailable, null)))))
            else Reply(json.encodeToString(StateSnapshot<StateFollowItem>(1, "owner", generation, StateRevision("0"), emptyList())))
        }
        val result = library(server).import(listOf("https://ok.test/rss", "https://bad.test/rss"))
        assertEquals(ImportResult(1, 1), result)
        assertEquals(listOf("https://bad.test/rss"), scopes.durable.account("owner").importFeeds)
        assertEquals("9007199254740993", scopes.durable.account("owner").followQueued.single().podcastId.value)
        assertTrue(server.calls.none { it.path == "/api/subscriptions" && it.body.isNotEmpty() })
    }
}
