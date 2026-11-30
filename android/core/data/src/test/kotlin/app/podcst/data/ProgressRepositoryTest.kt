package app.podcst.data

import app.podcst.database.*
import app.podcst.model.*
import app.podcst.network.testing.*
import app.podcst.network.testing.PlaybackFixtures.episode
import app.podcst.network.testing.PlaybackFixtures.progress
import java.io.IOException
import java.net.SocketTimeoutException
import kotlinx.coroutines.flow.first
import kotlinx.serialization.json.*
import app.podcst.model.StateBatch
import app.podcst.model.StateProgressChange
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import kotlin.time.Duration.Companion.seconds

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ProgressRepositoryTest {
    private val application = RuntimeEnvironment.getApplication()
    private val scopes = Scopes(application, "owner").also { it.resumeSync("owner") }
    private val scheduler = object : WorkScheduler { override fun syncProgress() = Unit; override fun refreshFeeds() = Unit }
    private val phone = episode(1)
    private val web = episode(2)
    @After fun close() { val current = scopes.current.value; scopes.close(); PodcstDatabase.delete(application, current.key) }
    private fun repository(server: FakeServer) = ProgressRepository(server.api, scopes, scheduler) { 1000 }
    private fun server() = FakeServer(StateFixtures { progress(web, 12.0) }::route)

    @Test fun explicitEventsNotThresholdsDetermineCompletionIncludingPlayedAtZero() = runTest {
        val repository = repository(server())
        val short = phone.copy(duration = 100.seconds)
        for (position in listOf(94, 95, 100)) {
            repository.record(short, position.seconds, false)
            assertFalse(scopes.database.progress().get(short.identity.value)!!.completed)
        }
        repository.event(short, 0.seconds, StateProgressEvent.played)
        assertTrue(scopes.database.progress().get(short.identity.value)!!.completed)
        repository.record(short, 0.seconds, false)
        assertTrue(scopes.database.progress().get(short.identity.value)!!.completed)
        repository.event(short, 12.seconds, StateProgressEvent.replay)
        assertFalse(scopes.database.progress().get(short.identity.value)!!.completed)
        repository.event(short, 100.seconds, StateProgressEvent.unplayed)
        assertEquals(0L, scopes.database.progress().get(short.identity.value)!!.positionMs)
    }

    @Test fun anotherDevicePlayedFlagSurvivesCheckpointAndExplicitReplayClearsIt() = runTest {
        val remote = StateFixtures { Reply("null") }
        remote.saveFromAnotherDevice(1, 80, false)
        val server = FakeServer(remote::route)
        val repository = repository(server)
        scopes.database.episodes().upsert(listOf(phone.entity()))
        repository.refresh(listOf(phone))
        assertFalse(repository.progress.first().getValue(phone.identity.value).completed)
        remote.saveFromAnotherDevice(1, 80, true)
        repository.record(phone, 94.seconds, false)
        assertEquals(SyncOutcome.Done, repository.sync())
        val checkpoint = Json.decodeFromString<StateBatch<StateProgressChange>>(server.calls.single { it.body.isNotEmpty() }.body)
        assertNull(checkpoint.changes.single().completed)
        assertTrue(server.calls.single { it.body.isNotEmpty() }.body.contains("\"completed\":null"))
        assertTrue(repository.progress.first().getValue(phone.identity.value).completed)
        assertTrue(scopes.database.progress().get(phone.identity.value)!!.completed)
        repository.event(phone, 12.seconds, StateProgressEvent.replay)
        assertEquals(SyncOutcome.Done, repository.sync())
        val replay = Json.decodeFromString<StateBatch<StateProgressChange>>(server.calls.last { it.body.isNotEmpty() }.body)
        assertEquals(false, replay.changes.single().completed)
        assertFalse(repository.progress.first().getValue(phone.identity.value).completed)
        assertEquals(12000L, scopes.database.progress().get(phone.identity.value)?.positionMs)
    }

    @Test fun refreshingUnfinishedEpisodesReconcilesRemoteCompletionZeroAndMissingProgress() = runTest {
        val remote = StateFixtures { Reply("null") }
        remote.saveFromAnotherDevice(1, 120, true)
        remote.saveFromAnotherDevice(2, 0, false)
        val server = FakeServer(remote::route)
        val repository = repository(server)
        val episodes = listOf(phone, web, episode(3))
        scopes.database.episodes().upsert(episodes.map { it.entity() })
        episodes.forEach {
            scopes.database.progress().upsert(ProgressEntity(it.identity.value, 120000, 200000, false, 1))
        }
        val unfinished = repository.unfinished.first()
        assertEquals(episodes.map { it.identity }.toSet(), unfinished.map { it.identity }.toSet())

        repository.refresh(unfinished)

        val saved = repository.progress.first()
        assertTrue(saved.getValue(phone.identity.value).completed)
        assertEquals(0.seconds, saved.getValue(web.identity.value).position)
        assertFalse(saved.getValue(web.identity.value).completed)
        assertNull(saved[episodes[2].identity.value])
        assertTrue(repository.unfinished.first().isEmpty())
        assertTrue(server.calls.all { it.body.isEmpty() })
    }

    @Test fun refreshingContinuingEpisodesPreservesPendingReplayOverCompletedAndMissingSnapshots() = runTest {
        val remote = StateFixtures { Reply("null") }
        remote.saveFromAnotherDevice(1, 120, true)
        val server = FakeServer(remote::route)
        val repository = repository(server)
        repository.event(phone, 12.seconds, StateProgressEvent.replay)
        repository.event(web, 14.seconds, StateProgressEvent.replay)
        val queued = scopes.durable.account("owner").progressQueued

        repository.refresh(repository.unfinished.first())

        val saved = repository.progress.first()
        assertEquals(12.seconds, saved.getValue(phone.identity.value).position)
        assertEquals(14.seconds, saved.getValue(web.identity.value).position)
        assertTrue(saved.getValue(phone.identity.value).started)
        assertTrue(saved.getValue(web.identity.value).started)
        assertEquals(setOf(phone.identity, web.identity), repository.unfinished.first().map { it.identity }.toSet())
        assertEquals(queued, scopes.durable.account("owner").progressQueued)
        assertTrue(server.calls.all { it.body.isEmpty() })
    }

    @Test fun offlineCheckpointRetainsRoomCompletionAndDurableProjectionAcrossAccountRoundTrip() = runTest {
        val repository = repository(server())
        scopes.database.episodes().upsert(listOf(phone.entity()))
        scopes.database.progress().upsert(ProgressEntity(phone.identity.value, 0, 100000, true, 1))
        repository.record(phone, 95.seconds, false)
        assertNull(scopes.durable.account("owner").progressQueued.single().completed)
        assertTrue(scopes.database.progress().get(phone.identity.value)!!.completed)
        assertTrue(repository.progress.first().getValue(phone.identity.value).completed)
        scopes.switch("other"); scopes.resumeSync("other")
        scopes.switch("owner"); scopes.resumeSync("owner")
        assertTrue(repository.progress.first().getValue(phone.identity.value).completed)
        assertNull(scopes.durable.account("owner").progressQueued.single().completed)
    }

    @Test fun verificationSuspensionRetainsCheckpointsUntilTheSameAccountResumes() = runTest {
        val server = server()
        val repository = repository(server)
        scopes.suspendSync()
        repository.record(phone, 42.seconds, false)
        val checkpoint = StateProgressChange(StateID("1"), 42, null)
        assertEquals(42000L, scopes.database.progress().get(phone.identity.value)?.positionMs)
        assertEquals(listOf(checkpoint), scopes.durable.account("owner").progressQueued)
        assertEquals(SyncOutcome.Done, repository.sync())
        assertTrue(server.calls.isEmpty())
        assertEquals(listOf(checkpoint), scopes.durable.account("owner").progressQueued)
        scopes.resumeSync("owner")
        assertEquals(SyncOutcome.Done, repository.sync())
        val uploaded = Json.decodeFromString<StateBatch<StateProgressChange>>(server.calls.single { it.body.isNotEmpty() }.body)
        assertEquals("owner", uploaded.accountId)
        assertEquals(listOf(checkpoint), uploaded.changes)
        assertFalse(scopes.durable.account("owner").pending)
        assertEquals(42000L, scopes.database.progress().get(phone.identity.value)?.positionMs)
    }

    @Test fun currentPlaybackReconcilesBackwardWithoutCreatingIntent() = runTest {
        val server = server()
        val repository = repository(server)
        scopes.database.progress().upsert(ProgressEntity(web.identity.value, 100000, 200000, true, 1))
        val latest = repository.restoreLatest()
        assertEquals(web.identity, latest?.episode?.identity)
        assertEquals(12.0, latest?.position)
        assertEquals(12000L, scopes.database.progress().get(web.identity.value)?.positionMs)
        assertFalse(scopes.database.progress().get(web.identity.value)!!.completed)
        assertTrue(server.calls.all { it.body.isEmpty() })
    }

    @Test fun ambiguousLegacyWritesRequireExplicitReapplyAndKeepTheirSource() = runTest {
        val server = server()
        val repository = repository(server)
        scopes.database.episodes().upsert(listOf(phone.entity()))
        scopes.database.outbox().enqueue(OutboxEntity(1, 9.0, true, 1))
        repository.sync()
        assertTrue(server.calls.all { it.body.isEmpty() })
        assertEquals(1, scopes.database.outbox().pending().size)
        assertNotNull(repository.status.value.error)
        repository.reapplyLegacy(phone)
        repository.sync()
        val body = server.calls.single { it.body.isNotEmpty() }.body
        assertTrue(body.contains("\"episodeId\":\"1\""))
        assertTrue(body.contains("\"completed\":true"))
        assertTrue(scopes.database.outbox().pending().isEmpty())
    }

    @Test fun logoutAndAccountRoundTripRetainFrozenProgressOutsideDisposableCaches() = runTest {
        val remote = StateFixtures { progress(web, 12.0) }
        var offline = true
        val server = FakeServer { if (it.body.isNotEmpty() && offline) throw IOException("offline") else remote.route(it) }
        var repository = repository(server)
        repository.record(phone, 9.seconds, false)
        assertEquals(SyncOutcome.Retry, repository.sync())
        val frozen = scopes.durable.account("owner").progressFlight
        scopes.switch("other"); scopes.resumeSync("other")
        assertFalse(scopes.durable.status.value.pending)
        scopes.switch("owner"); scopes.resumeSync("owner")
        repository = repository(server)
        offline = false
        assertEquals(SyncOutcome.Done, repository.sync())
        assertEquals(2, server.calls.count { it.body.isNotEmpty() })
        assertEquals(server.calls.filter { it.body.isNotEmpty() }.first().body, server.calls.filter { it.body.isNotEmpty() }.last().body)
        assertEquals(frozen?.batch?.clientId, scopes.durable.account("owner").progressClient)
    }

    @Test fun successfulProgressRetryClearsTimeoutAndRetiresPendingWork() = runTest {
        var now = 0L
        var failing = true
        val remote = StateFixtures { Reply("null") }
        val server = FakeServer { call ->
            if (failing && call.body.isNotEmpty()) throw SocketTimeoutException("The request timed out")
            remote.route(call)
        }
        val repository = ProgressRepository(server.api, scopes, scheduler) { now }
        repository.record(phone, 9.seconds, false)
        assertEquals(SyncOutcome.Retry, repository.sync())
        assertTrue(repository.status.value.error!!.contains("The request timed out"))
        assertTrue(repository.status.value.pending)
        val requests = server.calls.size
        val frozen = server.calls.single { it.body.isNotEmpty() }.body

        failing = false
        assertEquals(SyncOutcome.Retry, repository.sync())
        assertEquals(requests, server.calls.size)
        assertNotNull(repository.status.value.error)

        now += 30_000
        assertEquals(SyncOutcome.Done, repository.sync())
        assertEquals(listOf(frozen, frozen), server.calls.filter { it.body.isNotEmpty() }.map { it.body })
        assertNull(repository.status.value.error)
        assertFalse(repository.status.value.pending)
        assertEquals(9.seconds, repository.progress.first().getValue(phone.identity.value).position)
    }

    @Test fun expiredAuthenticationPausesAndProtocolConflictsBlockWithoutResetting() = runTest {
        val remote = StateFixtures { progress(web, 12.0) }
        var refusal = Reply("""{"code":"unauthenticated","message":"expired"}""", 401)
        val server = FakeServer { if (it.body.isNotEmpty()) refusal else remote.route(it) }
        val repository = repository(server)
        repository.record(phone, 9.seconds, false)
        repository.sync()
        assertFalse(scopes.verified)
        val flight = scopes.durable.account("owner").progressFlight
        scopes.resumeSync("owner")
        refusal = Reply("""{"code":"sequence_conflict","message":"State stream is blocked"}""", 409)
        repository.sync()
        assertEquals("sequence_conflict", scopes.durable.account("owner").progressBlocked)
        assertEquals(flight, scopes.durable.account("owner").progressFlight)
        val count = server.calls.size
        repository.sync()
        assertEquals(count + 1, server.calls.size)
        assertTrue(server.calls.last().body.isEmpty())
    }

    @Test fun blockedIdleProgressRecoversFromCurrentSnapshotWithoutSendingOldWork() = runTest {
        val remote = StateFixtures { Reply("null") }
        val server = FakeServer { call ->
            if (call.path == "/api/subscriptions") Reply("""{"protocol":1,"accountId":"owner","generation":"${remote.generation}","revision":"1","items":[]}""")
            else remote.route(call)
        }
        val stale = "17adbd84-d0e4-4e2d-ad9f-b084efee3212"
        scopes.durable.installProgress("owner", StateSnapshot<StateProgressItem>(1, "owner", stale, StateRevision("25"), emptyList()))
        scopes.durable.change("owner") { it.copy(progressBlocked = RECOVERY_REQUIRED) }
        assertEquals(SyncOutcome.Done, repository(server).sync())
        assertEquals(remote.generation, scopes.durable.account("owner").generation)
        assertFalse(scopes.durable.status.value.blocked)
        assertNull(scopes.durable.status.value.error)
        assertTrue(server.calls.all { it.body.isEmpty() })
    }

    @Test fun changedGenerationNeverUploadsSavedProgressUnderNewScope() = runTest {
        val remote = StateFixtures { Reply("null") }
        val server = FakeServer { call ->
            if (call.path == "/api/subscriptions") Reply("""{"protocol":1,"accountId":"owner","generation":"${remote.generation}","revision":"1","items":[]}""")
            else remote.route(call)
        }
        val stale = "17adbd84-d0e4-4e2d-ad9f-b084efee3212"
        scopes.durable.installProgress("owner", StateSnapshot<StateProgressItem>(1, "owner", stale, StateRevision("25"), emptyList()))
        val repository = repository(server)
        repository.record(phone, 90.seconds, false)
        val queued = scopes.durable.account("owner").progressQueued
        assertEquals(SyncOutcome.Done, repository.sync())
        assertEquals(stale, scopes.durable.account("owner").generation)
        assertEquals(queued, scopes.durable.account("owner").progressQueued)
        assertEquals(RECOVERY_REQUIRED, scopes.durable.account("owner").progressBlocked)
        assertTrue(scopes.durable.status.value.blocked)
        assertEquals("Listening progress syncing is paused. Saved changes are retained.", scopes.durable.status.value.error)
        assertTrue(server.calls.all { it.body.isEmpty() })
    }

    @Test fun updateRequiredKeepsTheFrozenBatchAndSyncResumesOnceTheServerAcceptsIt() = runTest {
        var now = 0L
        var refusing = true
        val remote = StateFixtures { Reply("null") }
        val server = FakeServer { call ->
            if (refusing && call.method == "PUT") Reply("""{"code":"update_required","message":"Update Podcst to keep using this app"}""", 426, retryAfter = 3600)
            else remote.route(call)
        }
        val repository = ProgressRepository(server.api, scopes, scheduler) { now }
        fun writes() = server.calls.filter { it.method == "PUT" }.map { it.body }
        repository.record(phone, 9.seconds, false)
        assertEquals(SyncOutcome.Retry, repository.sync())
        val frozen = scopes.durable.account("owner").progressFlight
        assertNotNull(frozen)
        assertNull(scopes.durable.account("owner").progressBlocked)
        assertFalse(scopes.durable.status.value.blocked)
        assertTrue(scopes.durable.status.value.pending)
        assertEquals("PUT /api/progress", server.api.updateRequired.value)

        refusing = false
        now += 3_599_000
        repository.poll()
        assertEquals(1, writes().size)
        assertEquals(frozen, scopes.durable.account("owner").progressFlight)
        now += 1_000
        repository.poll()
        assertEquals(List(2) { writes().first() }, writes())
        assertNull(server.api.updateRequired.value)
        assertFalse(scopes.durable.status.value.pending)
        assertNull(scopes.durable.status.value.error)
        assertEquals(9.seconds, repository.progress.first().getValue(phone.identity.value).position)
    }

    @Test fun whatTheServerDidNotClearlyRefuseIsRetriedWithTheIdenticalBatchAndNeverFenced() = runTest {
        var now = 0L
        var refusal: Reply? = null
        val remote = StateFixtures { Reply("null") }
        val server = FakeServer { call -> refusal?.takeIf { call.method == "PUT" } ?: remote.route(call) }
        val repository = ProgressRepository(server.api, scopes, scheduler) { now }
        fun writes() = server.calls.filter { it.method == "PUT" }.map { it.body }
        repository.record(phone, 9.seconds, false)
        val refusals = listOf(
            Reply("""{"code":"x-future","message":"Later"}""", 422),
            Reply("""{"message":"Request origin refused"}""", 403),
            Reply("""{"code":"invalid_request","message":"Invalid state changes"}""", 400),
            Reply("""{"code":"request_forbidden","message":"Request not permitted"}""", 403),
            Reply("""{"code":"not_found","message":"Missing"}""", 404),
            Reply("""{"code":"request_too_large","message":"State request too large"}""", 413),
            Reply("""{"protocol":1,"accountId":"owner","generation":"${remote.generation}","clientId":"a7a2e014-b64f-4487-9c92-71cd59fc0cf7","sequence":"1","revision":"1","results":[]}"""),
            Reply("not json"),
        )
        for (reply in refusals) {
            refusal = reply
            assertEquals(SyncOutcome.Retry, repository.sync())
            assertNull(scopes.durable.account("owner").progressBlocked)
            assertFalse(scopes.durable.status.value.blocked)
            assertNull(scopes.durable.account("owner").progressFlight?.ack)
            assertEquals(SyncOutcome.Retry, repository.sync())
            now += 60_000
        }
        refusal = null
        assertEquals(SyncOutcome.Done, repository.sync())
        assertEquals(List(refusals.size + 1) { writes().first() }, writes())
        assertFalse(scopes.durable.status.value.pending)
    }

    @Test fun everyFenceCodeStopsTheStreamWithoutResettingIt() = runTest {
        var refusal = Reply()
        val remote = StateFixtures { Reply("null") }
        val server = FakeServer { call -> if (call.method == "PUT") refusal else remote.route(call) }
        val repository = repository(server)
        repository.record(phone, 9.seconds, false)
        var frozen: ProgressFlight? = null
        for (code in listOf("sequence_conflict", RECOVERY_REQUIRED, "account_mismatch")) {
            scopes.durable.change("owner") { it.copy(progressBlocked = null) }
            refusal = Reply("""{"code":"$code","message":"Stop"}""", 409)
            assertEquals(SyncOutcome.Done, repository.sync())
            assertEquals(code, scopes.durable.account("owner").progressBlocked)
            assertTrue(scopes.durable.status.value.blocked)
            frozen = frozen ?: scopes.durable.account("owner").progressFlight
            assertEquals(frozen, scopes.durable.account("owner").progressFlight)
            val writes = server.calls.count { it.method == "PUT" }
            repository.poll()
            repository.sync()
            assertEquals(writes, server.calls.count { it.method == "PUT" })
        }
    }

    @Test fun accountChangeFencesInflightReads() = runTest {
        val arrived = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
        val server = FakeServer(StateFixtures {
            arrived.complete(Unit); runBlocking { release.await() }; progress(web, 12.0)
        }::route)
        val repository = repository(server)
        val reading = async { repository.restoreLatest() }
        arrived.await()
        scopes.switch("other"); scopes.resumeSync("other")
        release.complete(Unit)
        assertNull(reading.await())
        assertNull(scopes.database.progress().get(web.identity.value))
    }
}
