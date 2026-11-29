package app.podcst.playback.media

import android.content.Context
import androidx.media3.common.MediaItem
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.NoOpCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.offline.DownloadManager
import app.podcst.model.Episode
import app.podcst.model.PlaybackRules
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executors
import okhttp3.OkHttpClient

class MediaStore(context: Context, client: OkHttpClient, version: String) {
    var accountId: String? = null
    var blocked: (String) -> Boolean = { false }
    val scopeKey: String get() = app.podcst.data.Scope.key(accountId)
    fun cacheKey(episode: Episode): String {
        check(accountId?.let(blocked) != true) { "Account deletion is pending" }
        return scopedKey(scopeKey, episode)
    }
    fun scopedItem(episode: Episode): MediaItem.Builder = item(episode).setCustomCacheKey(cacheKey(episode))

    fun eraseStreaming(account: String) {
        val prefix = app.podcst.data.Scope.key(account) + ":"
        streaming.keys.filter { it.startsWith(prefix) }.forEach(streaming::removeResource)
        check(streaming.keys.none { it.startsWith(prefix) }) { "Unable to remove cached audio" }
    }

    private val root = File(context.noBackupFilesDir, "media")
    private val database = StandaloneDatabaseProvider(context)
    private val http = OkHttpDataSource.Factory(client).setUserAgent(PlaybackRules.userAgent(version))
    private val network = DataSource.Factory { ScreenedDataSource(http.createDataSource()) }
    val downloads = SimpleCache(File(root, "downloads"), NoOpCacheEvictor(), database)
    private val streaming = SimpleCache(File(root, "streaming"), LeastRecentlyUsedCacheEvictor(PlaybackRules.TRANSIENT_CACHE_BYTES), database)

    val dataSource: DataSource.Factory = CacheDataSource.Factory()
        .setCache(downloads)
        .setCacheWriteDataSinkFactory(null)
        .setUpstreamDataSourceFactory(
            CacheDataSource.Factory()
                .setCache(streaming)
                .setUpstreamDataSourceFactory(network)
                .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR),
        )

    val downloadManager = DownloadManager(
        context,
        database,
        downloads,
        CacheDataSource.Factory().setCache(streaming).setUpstreamDataSourceFactory(network),
        Executors.newFixedThreadPool(DOWNLOAD_THREADS),
    ).apply { maxParallelDownloads = DOWNLOAD_THREADS }

    fun usedBytes(): Long = downloads.cacheSpace

    fun purgeStreaming() {
        streaming.keys.toList().forEach(streaming::removeResource)
    }

    companion object {
        private const val DOWNLOAD_THREADS = 2

        fun item(episode: Episode): MediaItem.Builder = MediaItem.Builder()
            .setUri(episode.file.url)
            .setCustomCacheKey(key(episode))
            .setMimeType(episode.file.type.takeIf { it.startsWith("audio/") && it != "audio/mpeg3" })

        fun scopedKey(scope: String, episode: Episode) = "$scope:${key(episode)}"

        fun key(episode: Episode): String {
            val identity = episode.mediaIdentity ?: episode.id?.let { "episode:$it" }
                ?: episode.podcastId?.let { "podcast:$it:${episode.guid}" }
                ?: "${episode.feed}\u001F${episode.guid}"
            return MessageDigest.getInstance("SHA-256").digest(identity.toByteArray()).joinToString("") { "%02x".format(it) }
        }
    }
}
