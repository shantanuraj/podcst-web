package app.podcst.data

import app.podcst.model.SyncRules
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.delay

class ForegroundSync(
    private val stars: StarRepository,
    private val progress: ProgressRepository,
    private val library: LibraryRepository,
) {
    suspend fun refresh() {
        stars.refresh()
        attempt { progress.sync() }
        attempt { library.refresh() }
    }

    suspend fun tick() {
        stars.poll()
        attempt { progress.poll() }
        attempt { library.poll() }
    }

    suspend fun run(): Nothing {
        while (true) {
            delay(SyncRules.foregroundTick)
            tick()
        }
    }

    private suspend fun attempt(work: suspend () -> Unit) {
        try { work() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
    }
}
