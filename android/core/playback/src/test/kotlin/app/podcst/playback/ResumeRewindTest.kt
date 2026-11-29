package app.podcst.playback

import androidx.media3.common.PlaybackException
import app.podcst.model.Moment
import kotlin.time.Duration
import kotlin.time.Duration.Companion.days
import kotlin.time.Duration.Companion.hours
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ResumeRewindTest {
    private val harness = PlaybackHarness()
    private val start = 3672.seconds

    @After
    fun close() = harness.close()

    @Test
    fun eachStepAppliesFromItsBoundary() = runTest {
        val fixture = playing()
        val steps = listOf(
            5.minutes - 1.milliseconds to Duration.ZERO,
            5.minutes to 10.seconds,
            1.hours - 1.milliseconds to 10.seconds,
            1.hours to 15.seconds,
            1.days - 1.milliseconds to 15.seconds,
            1.days to 30.seconds,
            30.days to 30.seconds,
        )
        steps.forEach { (paused, rewind) ->
            fixture.player.setPosition(start.inWholeMilliseconds)
            fixture.coordinator.pause()
            harness.now += paused.inWholeMilliseconds
            fixture.coordinator.resume()
            assertEquals("after $paused", start - rewind, fixture.coordinator.state.value.position)
            assertEquals(start - rewind, fixture.player.currentPosition.milliseconds)
        }
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun rewindIsClampedAtZero() = runTest {
        val fixture = playing()
        fixture.player.setPosition(4_000)
        fixture.coordinator.pause()
        harness.now += 1.hours.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(Duration.ZERO, fixture.coordinator.state.value.position)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun seekingWhilePausedClearsThePause() = runTest {
        val fixture = playing()
        fixture.coordinator.pause()
        fixture.coordinator.seek(1000.seconds)
        harness.now += 1.hours.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(1000.seconds, fixture.coordinator.state.value.position)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun restoringAnotherPositionClearsThePause() = runTest {
        val fixture = playing()
        fixture.coordinator.pause()
        fixture.coordinator.restore(harness.phone, 1000.seconds)
        harness.now += 1.hours.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(1000.seconds, fixture.coordinator.state.value.position)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun onePauseRewindsOnce() = runTest {
        val fixture = playing()
        fixture.coordinator.pause()
        harness.now += 1.hours.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(start - 15.seconds, fixture.coordinator.state.value.position)
        fixture.player.setPlayerError(PlaybackException("lost", null, PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED))
        assertEquals(PlaybackStatus.Failed, fixture.coordinator.state.value.status)
        fixture.settle()
        assertNull(harness.scopes.database.player().player()?.pausedAt)
        harness.now += 1.hours.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(start - 15.seconds, fixture.coordinator.state.value.position)
        assertEquals(start - 15.seconds, fixture.player.currentPosition.milliseconds)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun backwardsClockRewindsNothing() = runTest {
        val fixture = playing()
        fixture.coordinator.pause()
        harness.now -= 1.days.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(start, fixture.coordinator.state.value.position)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun stoppedSessionRewindsWhenItLoadsAgain() = runTest {
        val fixture = playing()
        fixture.coordinator.stop()
        assertEquals(0, fixture.player.mediaItemCount)
        harness.now += 1.days.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(start - 30.seconds, fixture.coordinator.state.value.position)
        assertEquals(start - 30.seconds, fixture.player.currentPosition.milliseconds)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun pauseInstantSurvivesRelaunchWithTheSavedQueue() = runTest {
        val fixture = playing()
        val paused = harness.now
        fixture.coordinator.pause()
        fixture.settle()
        assertEquals(paused, harness.scopes.database.player().player()?.pausedAt)
    }

    @Test
    fun restoredSessionRewindsFromThePersistedPause() = runTest {
        val fixture = harness.fixture(this, pausedAt = harness.now - 2.hours.inWholeMilliseconds)
        fixture.hydrated()
        assertEquals(0, fixture.player.mediaItemCount)
        fixture.coordinator.resume()
        assertEquals(start - 15.seconds, fixture.coordinator.state.value.position)
        assertEquals(start - 15.seconds, fixture.player.currentPosition.milliseconds)
        fixture.coordinator.pause()
        fixture.settle()
    }

    @Test
    fun clipsNeverRewind() = runTest {
        val fixture = harness.fixture(this, pausedAt = harness.now - 2.hours.inWholeMilliseconds)
        fixture.hydrated()
        fixture.coordinator.open(harness.web, Moment.Clip(60.seconds, 120.seconds))
        fixture.player.setPosition(90_000)
        fixture.coordinator.pause()
        harness.now += 1.days.inWholeMilliseconds
        fixture.coordinator.resume()
        assertEquals(90.seconds, fixture.coordinator.state.value.position)
        fixture.coordinator.pause()
        fixture.coordinator.keepClip(play = true)
        assertEquals(90.seconds, fixture.coordinator.state.value.position)
        fixture.coordinator.pause()
        fixture.settle()
    }

    private suspend fun TestScope.playing(): PlaybackFixture {
        val fixture = harness.fixture(this)
        fixture.hydrated()
        fixture.coordinator.resume()
        assertEquals(start, fixture.coordinator.state.value.position)
        return fixture
    }
}
