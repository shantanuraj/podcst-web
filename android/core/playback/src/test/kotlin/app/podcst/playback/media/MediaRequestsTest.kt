package app.podcst.playback.media

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.offline.Download
import androidx.media3.exoplayer.offline.DownloadRequest
import androidx.media3.exoplayer.scheduler.Requirements
import app.podcst.model.PlaybackRules
import java.util.concurrent.CopyOnWriteArrayList
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.asResponseBody
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MediaRequestsTest {
    private data class Served(val type: String, val size: Int, val declared: Boolean = true)

    private val application = RuntimeEnvironment.getApplication()
    private val requests = CopyOnWriteArrayList<Request>()
    private val files = mutableMapOf<String, Served>()
    private val client = OkHttpClient.Builder().addInterceptor { chain ->
        val request = chain.request().also(requests::add)
        val served = files.getValue(request.url.encodedPath)
        val from = request.header("Range")?.removePrefix("bytes=")?.substringBefore('-')?.toInt() ?: 0
        val body = ByteArray(served.size - from) { (from + it).toByte() }
        Response.Builder()
            .request(request)
            .protocol(Protocol.HTTP_1_1)
            .code(if (from > 0) 206 else 200)
            .message("")
            .header("Content-Type", served.type)
            .apply { if (served.declared) header("Content-Length", body.size.toString()) }
            .apply { if (from > 0) header("Content-Range", "bytes $from-${served.size - 1}/${if (served.declared) served.size else "*"}") }
            .body(Buffer().write(body).asResponseBody(served.type.toMediaType(), if (served.declared) body.size.toLong() else -1))
            .build()
    }.build()
    private val userAgent = PlaybackRules.userAgent("2.4.1", 417)
    private val media = MediaStore(application, client, userAgent).also { it.downloadManager.requirements = Requirements(0) }

    @After
    fun close() {
        media.downloadManager.release()
        media.downloads.release()
        application.noBackupFilesDir.resolve("media").deleteRecursively()
    }

    @Test
    fun streamingAndDownloadRequestsCarryTheUserAgent() {
        files["/audio.mp3"] = Served("audio/mpeg", 102_400)
        read("/audio.mp3")
        download("/audio.mp3")
        assertEquals(2, requests.size)
        assertEquals("Podcst/2.4.1 (+https://www.podcst.app; Android; build 417)", userAgent)
        assertTrue(requests.all { it.header("User-Agent") == userAgent })
    }

    @Test
    fun downloadsBelowTheFloorAreRejectedWithNothingKept() {
        files["/tiny.mp3"] = Served("audio/mpeg", 10_239)
        files["/portal.mp3"] = Served("text/html; charset=utf-8", 102_400)
        files["/chunked.mp3"] = Served("audio/mpeg", 5_000, declared = false)
        listOf("/tiny.mp3", "/portal.mp3", "/chunked.mp3").forEach { assertEquals(it, Download.STATE_FAILED, download(it).state) }
        assertEquals(0, media.usedBytes())
        assertTrue(media.downloads.keys.isEmpty())
    }

    @Test
    fun downloadsAtTheFloorAreKept() {
        files["/edge.mp3"] = Served("audio/mpeg", 10_240)
        files["/audio.mp3"] = Served("audio/mpeg", 102_400)
        files["/text.mp3"] = Served("text/plain", 204_800)
        files["/chunked.mp3"] = Served("audio/mpeg", 102_400, declared = false)
        mapOf("/edge.mp3" to 10_240L, "/audio.mp3" to 102_400L, "/text.mp3" to 204_800L, "/chunked.mp3" to 102_400L).forEach { (path, size) ->
            val download = download(path)
            assertEquals(path, Download.STATE_COMPLETED, download.state)
            assertEquals(path, size, download.bytesDownloaded)
        }
    }

    @Test
    fun streamingRejectsJunkBeforeAnyByteIsServed() {
        files["/portal.mp3"] = Served("text/html", 4_096, declared = false)
        val source = media.dataSource.createDataSource()
        assertThrows(IllegalStateException::class.java) { source.open(DataSpec(uri("/portal.mp3"))) }
        source.close()
    }

    @Test
    fun aSmallTrailingRangeOfALargeFileIsAccepted() {
        files["/large.mp3"] = Served("audio/mpeg", 2_000_000)
        files["/unsized.mp3"] = Served("audio/mpeg", 2_000_000, declared = false)
        listOf("/large.mp3", "/unsized.mp3").forEach { path ->
            val bytes = read(path, position = 1_999_000)
            assertArrayEquals(ByteArray(1_000) { (1_999_000 + it).toByte() }, bytes)
        }
    }

    private fun uri(path: String) = Uri.parse("https://cdn.test$path")

    private fun read(path: String, position: Long = 0): ByteArray {
        val source = media.dataSource.createDataSource()
        source.open(DataSpec.Builder().setUri(uri(path)).setPosition(position).build())
        val bytes = generateSequence { ByteArray(8_192).let { buffer -> source.read(buffer, 0, buffer.size).takeIf { it != C.RESULT_END_OF_INPUT }?.let { buffer.copyOf(it) } } }
            .fold(ByteArray(0), ByteArray::plus)
        source.close()
        return bytes
    }

    private fun download(path: String): Download {
        val id = "scope:$path"
        media.downloadManager.addDownload(DownloadRequest.Builder(id, uri(path)).setCustomCacheKey(id).build())
        media.downloadManager.resumeDownloads()
        repeat(1_000) {
            ShadowLooper.idleMainLooper()
            media.downloadManager.downloadIndex.getDownload(id)?.takeIf { it.state == Download.STATE_COMPLETED || it.state == Download.STATE_FAILED }?.let { return it }
            Thread.sleep(10)
        }
        error("$path did not finish")
    }
}
