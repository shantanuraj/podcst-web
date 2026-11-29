package app.podcst.playback.media

import androidx.media3.common.C
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.HttpUtil
import app.podcst.model.PlaybackRules

internal class ScreenedDataSource(private val upstream: HttpDataSource) : DataSource by upstream {
    private var prefix = ByteArray(0)
    private var served = 0

    override fun open(dataSpec: DataSpec): Long {
        val length = upstream.open(dataSpec)
        val type = header("Content-Type").orEmpty()
        val floor = if (type.startsWith("text/", ignoreCase = true)) PlaybackRules.MINIMUM_TEXT_DOWNLOAD_BYTES else PlaybackRules.MINIMUM_DOWNLOAD_BYTES
        val size = if (upstream.responseCode == 200) HttpUtil.getContentLength(header("Content-Length"), null) else HttpUtil.getDocumentSize(header("Content-Range"))
        val known = size != C.LENGTH_UNSET.toLong()
        if (!known && dataSpec.position < floor) prefix = prefetch((floor - dataSpec.position).toInt())
        val total = if (known) size else dataSpec.position + prefix.size
        check(total >= floor || !known && dataSpec.length != C.LENGTH_UNSET.toLong()) { "${dataSpec.uri} is $total bytes of $type, not audio" }
        return length
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (served == prefix.size) return upstream.read(buffer, offset, length)
        val count = minOf(length, prefix.size - served)
        prefix.copyInto(buffer, offset, served, served + count)
        served += count
        return count
    }

    override fun close() {
        prefix = ByteArray(0)
        served = 0
        upstream.close()
    }

    private fun prefetch(wanted: Int): ByteArray {
        val bytes = ByteArray(wanted)
        var filled = 0
        while (filled < wanted) {
            val read = upstream.read(bytes, filled, wanted - filled)
            if (read == C.RESULT_END_OF_INPUT) break
            filled += read
        }
        return bytes.copyOf(filled)
    }

    private fun header(name: String): String? = upstream.responseHeaders.entries.firstOrNull { name.equals(it.key, ignoreCase = true) }?.value?.firstOrNull()
}
