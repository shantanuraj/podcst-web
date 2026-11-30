package app.podcst.network

import app.podcst.model.Chapter
import app.podcst.model.ChapterSource
import app.podcst.model.EpisodeChapters
import app.podcst.model.PlaybackRules
import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.Serializable

@Serializable
internal data class WireChapter(val title: String, val start: Double)

@Serializable
internal data class WireEpisodeChapters(val chapters: List<WireChapter>, val source: ChapterSource) {
    fun domain(): EpisodeChapters {
        if (source == ChapterSource.None) return EpisodeChapters()
        require(chapters.size >= PlaybackRules.MINIMUM_CHAPTERS)
        require(chapters.all { it.start.isFinite() && it.start >= 0 && it.title.isNotBlank() })
        require(chapters.zipWithNext().all { (a, b) -> a.start < b.start })
        return EpisodeChapters(chapters.map { Chapter(it.title, it.start.seconds) }, source)
    }
}
