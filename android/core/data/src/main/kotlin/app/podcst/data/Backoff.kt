package app.podcst.data

import app.podcst.model.SyncRules
import app.podcst.network.ApiException

internal const val RECOVERY_REQUIRED = "recovery_required"
private val FENCES = setOf("account_mismatch", "sequence_conflict", RECOVERY_REQUIRED)

internal class StateFence : IllegalStateException("Saved changes need recovery before syncing can continue.")

internal val Throwable.fence: String? get() = when (this) {
    is StateFence -> RECOVERY_REQUIRED
    is ApiException -> code?.takeIf { it in FENCES }
    else -> null
}

internal val Throwable.unauthenticated: Boolean get() = this is ApiException && (status == 401 || code == "unauthenticated")

internal class Backoff(private val clock: () -> Long) {
    private var failures = 0
    private var backedOff = 0L
    private var advised = 0L

    val waiting: Boolean @Synchronized get() = clock() < maxOf(backedOff, advised)

    @Synchronized fun reset() { failures = 0; backedOff = 0 }

    @Synchronized fun failed(failure: Throwable) {
        val now = clock()
        backedOff = now + minOf(SyncRules.retryMaximum, SyncRules.retryInitial * (1 shl minOf(failures++, 16))).inWholeMilliseconds
        (failure as? ApiException)?.retryAfterSeconds?.let { advised = now + it.coerceIn(0, SyncRules.retryAdviceLimit.inWholeSeconds) * 1000 }
    }
}
