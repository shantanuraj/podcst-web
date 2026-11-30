package app.podcst.playback

import androidx.media3.common.ForwardingPlayer
import androidx.media3.test.utils.FakePlayer
import app.podcst.data.AccountChange
import app.podcst.data.Preferences
import app.podcst.data.ProgressRepository
import app.podcst.data.Scope
import app.podcst.data.Scopes
import app.podcst.data.SessionRepository
import app.podcst.data.SyncOutcome
import app.podcst.data.WorkScheduler
import app.podcst.database.PlayerEntity
import app.podcst.database.PodcstDatabase
import app.podcst.database.entity
import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.MemoryCookies
import app.podcst.network.testing.PlaybackFixtures.episode
import app.podcst.network.testing.Reply
import app.podcst.network.testing.StateFixtures
import app.podcst.playback.audio.AudioStages
import app.podcst.playback.audio.SourceTimeline
import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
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
class SessionEndPlaybackTest {
    private val application = RuntimeEnvironment.getApplication()
    private val remembered = File(application.noBackupFilesDir, "session.json")
    private val playing = episode(1)
    private val next = episode(3)
    private val remote = StateFixtures(ACCOUNT) { Reply("null") }
    private var live = true
    private val server = FakeServer(MemoryCookies("live")) { call ->
        when {
            call.path == "/api/auth/session" -> Reply(if (live) """{"user":{"id":"$ACCOUNT","email":"owner@podcst.test"}}""" else """{"user":null}""")
            live -> remote.route(call)
            else -> Reply("""{"code":"unauthenticated","message":"Unauthorized"}""", 401)
        }
    }
    private var scopes: Scopes? = null
    private var player: FakePlayer? = null

    @After fun close() {
        player?.release()
        scopes?.close()
        PodcstDatabase.delete(application, Scope.key(ACCOUNT))
        remembered.delete()
    }

    private suspend fun TestScope.listening(): Pair<SessionRepository, PlaybackFixture> {
        remembered.writeText("""{"id":"$ACCOUNT","email":"owner@podcst.test"}""")
        val session = SessionRepository(application, server.api)
        val scopes = Scopes(application, session.session).also { scopes = it }
        scopes.database.episodes().upsert(listOf(playing.entity(), next.entity()))
        scopes.database.player().save(listOf(playing.identity.value, next.identity.value), PlayerEntity(current = playing.identity.value, positionMs = 3672000, active = true, pausedAt = null))
        val progress = ProgressRepository(server.api, scopes, object : WorkScheduler {
            override fun syncProgress() = Unit
            override fun refreshFeeds() = Unit
        })
        val transport = FakePlayer(bufferingDelayMs = 0).also { player = it }
        val renderers = PodcstRenderersFactory(application, object : AudioStages {
            override fun effects(timeline: SourceTimeline): Nothing = error("No audio is decoded in this fixture")
            override fun limiter(): Nothing = error("No audio is decoded in this fixture")
        })
        val coordinator = PlaybackCoordinator(scopes, progress, Preferences(application), renderers.sink, object : ForwardingPlayer(transport) {
            override fun clearMediaItems() = transport.setMediaItems(emptyList())
            override fun seekTo(positionMs: Long) = transport.setPosition(positionMs)
        }, backgroundScope)
        session.checkpointAccountWork = { coordinator.checkpointAndSuspend() }
        session.suspendAccountWork = { coordinator.beginAccountChange() }
        session.resumeAccountWork = { coordinator.resumeAccountWork() }
        session.accountChange = AccountChange { account ->
            coordinator.checkpointAndSuspend()
            scopes.switch(account)
            coordinator.switchAccount()
        }
        val fixture = PlaybackFixture(coordinator, transport, progress, server, backgroundScope, backgroundScope.coroutineContext[Job]!!.children.toSet())
        session.restore()
        fixture.hydrated()
        coordinator.resume()
        transport.setPosition(3673000)
        assertTrue(coordinator.state.value.requested)
        return session to fixture
    }

    private suspend fun PlaybackFixture.assertStillListening(session: SessionRepository) {
        assertTrue(session.session.value.signInRequired)
        assertEquals(ACCOUNT, scopes?.current?.value?.accountId)
        assertTrue(coordinator.state.value.requested)
        assertEquals(playing.identity, coordinator.state.value.episode?.identity)
        assertEquals(listOf(playing, next).map { it.identity }, coordinator.state.value.queue.episodes.map { it.identity })
        assertEquals(1, player.mediaItemCount)
        assertTrue(player.playWhenReady)

        val asked = server.calls.size
        coordinator.pause()
        settle()
        assertEquals(3673000L, scopes?.database?.progress()?.get(playing.identity.value)?.positionMs)
        assertEquals(true, scopes?.durable?.status?.value?.pending)
        coordinator.resume()
        assertTrue(coordinator.state.value.requested)
        coordinator.next()
        assertEquals(next.identity, coordinator.state.value.episode?.identity)
        assertTrue(coordinator.state.value.requested)
        coordinator.pause()
        settle()
        assertEquals(listOf(playing, next).map { it.identity.value }, scopes?.database?.episodes()?.queue()?.map { it.identity })
        assertEquals(asked, server.calls.size)
    }

    @Test fun aSessionCheckThatFindsNoSessionDuringPlaybackLeavesThePlayerAndQueueAlone() = runTest {
        val (session, fixture) = listening()
        live = false
        session.restore()
        fixture.assertStillListening(session)
    }

    @Test fun anUnauthenticatedProgressSyncDuringPlaybackLeavesThePlayerAndQueueAlone() = runTest {
        val (session, fixture) = listening()
        live = false
        assertEquals(SyncOutcome.Done, fixture.progress.sync())
        fixture.assertStillListening(session)
    }

    private companion object {
        const val ACCOUNT = "owner"
    }
}
