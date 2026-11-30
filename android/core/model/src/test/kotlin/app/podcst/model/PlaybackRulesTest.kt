package app.podcst.model

import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.long
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Test

class PlaybackRulesTest {
    private val rules = Contracts.read("playback/rules.json")

    @Test
    fun resumeRewindFollowsTheContract() {
        val steps = rules.getValue("resume").jsonObject.getValue("rewind").jsonArray.map {
            it.jsonObject.getValue("pausedSeconds").jsonPrimitive.long.seconds to it.jsonObject.getValue("seconds").jsonPrimitive.long.seconds
        }
        assertEquals(steps, PlaybackRules.resumeRewind)
    }

    @Test
    fun mediaFloorsFollowTheContract() {
        val media = rules.getValue("media").jsonObject
        assertEquals(media.getValue("minimumDownloadBytes").jsonPrimitive.long, PlaybackRules.MINIMUM_DOWNLOAD_BYTES)
        assertEquals(media.getValue("minimumTextDownloadBytes").jsonPrimitive.long, PlaybackRules.MINIMUM_TEXT_DOWNLOAD_BYTES)
    }

    @Test
    fun userAgentNamesTheVersionPlatformAndBuild() {
        val template = rules.getValue("client").jsonObject.getValue("userAgent").string
        assertEquals(template.replace("{version}", "2.4.1").replace("{platform}", "Android").replace("{build}", "417"), PlaybackRules.userAgent("2.4.1", 417))
        assertEquals("Podcst/2.4.1 (+https://www.podcst.app; Android; build 417)", PlaybackRules.userAgent("2.4.1", 417))
    }

    @Test
    fun syncCadenceFollowsTheContract() {
        val sync = rules.getValue("sync").jsonObject
        val retry = sync.getValue("retry").jsonObject
        fun seconds(section: kotlinx.serialization.json.JsonObject, key: String) = section.getValue(key).jsonPrimitive.long.seconds
        assertEquals(seconds(sync, "foregroundTickSeconds"), SyncRules.foregroundTick)
        assertEquals(seconds(sync, "idleRefreshSeconds"), SyncRules.idleRefresh)
        assertEquals(seconds(sync, "libraryRefreshSeconds"), SyncRules.libraryRefresh)
        assertEquals(seconds(retry, "initialSeconds"), SyncRules.retryInitial)
        assertEquals(seconds(retry, "maximumSeconds"), SyncRules.retryMaximum)
        assertEquals(seconds(retry, "adviceLimitSeconds"), SyncRules.retryAdviceLimit)
    }
}
