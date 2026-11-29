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
    fun userAgentNamesTheVersionAndPlatform() {
        assertEquals("Podcst/2.4.1 (+https://www.podcst.app; Android)", PlaybackRules.userAgent("2.4.1"))
    }
}
