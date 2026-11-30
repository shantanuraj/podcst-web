package app.podcst.data

import android.content.Context
import app.podcst.model.User
import app.podcst.network.PodcstApi
import java.io.File
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json

enum class Standing { Unverified, Verified, Deleting, SignInRequired }

data class SessionState(
    val user: User? = null,
    val standing: Standing = Standing.Unverified,
    val epoch: Long = 0,
    val loading: Boolean = true,
    val error: String? = null,
) {
    val signInRequired: Boolean get() = standing == Standing.SignInRequired
    val verifiedAccount: String? get() = user?.id.takeIf { standing == Standing.Verified || standing == Standing.Deleting }

    fun syncs(accountId: String?): Boolean = standing == Standing.Verified && user?.id == accountId
    fun reads(accountId: String?): Boolean = accountId == null || user?.id == accountId && (standing == Standing.Verified || signInRequired)
}

fun interface AccountChange {
    suspend fun prepare(accountId: String?)
}

class SessionRepository(context: Context, private val api: PodcstApi) {
    private val file = File(context.noBackupFilesDir, "session.json")
    private val mutex = Mutex()
    private val state = MutableStateFlow(remembered().let { SessionState(it, standing(it, verified = false)) })
    val session: StateFlow<SessionState> = state.asStateFlow()
    val user: User? get() = state.value.user
    val verifiedAccount: String? get() = state.value.verifiedAccount
    var deletionBlocked: ((String) -> Boolean)? = null
    var checkpointAccountWork: (suspend () -> Unit)? = null
    var accountChange: AccountChange? = null
    var suspendAccountSync: (() -> Unit)? = null
    var suspendAccountWork: (() -> Unit)? = null
    var resumeAccountWork: ((String?) -> Unit)? = null

    init {
        api.sessionEnded = {
            state.update { it.copy(standing = if (it.loading) it.standing else standing(it.user, it.standing == Standing.Verified), epoch = it.epoch + 1) }
        }
    }

    suspend fun restore() {
        mutex.withLock {
            try {
                if (state.value.signInRequired) settle(verified = false) else identify(leaving = false) { api.sessionUser() }
            } finally {
                state.update { it.copy(loading = false) }
            }
        }
    }

    suspend fun sendCode(email: String): Boolean = attempt { api.sendCode(email) }

    suspend fun signIn(email: String, code: String): Boolean = changing { api.signIn(email, code) }

    suspend fun signInWithPasskey(email: String?, authenticate: suspend (String) -> String): Boolean = changing {
        val challenge = api.passkeyChallenge()
        api.signInWithPasskey(authenticate(challenge.requestJson), challenge)
    }

    suspend fun registerPasskey(create: suspend (String) -> String): Boolean = attempt {
        val challenge = api.passkeyRegistration()
        api.registerPasskey(create(challenge.requestJson), challenge)
        mutex.withLock { api.sessionUser()?.let { remember(it) } }
    }

    suspend fun signOut() = mutex.withLock {
        leave()
        var verified = false
        try {
            remember(null)
            verified = true
            api.signOut()
            state.update { it.copy(error = null) }
        } finally {
            settle(verified)
            state.update { it.copy(loading = false) }
        }
    }

    suspend fun serializeDeletion(work: suspend () -> Unit) = mutex.withLock { work() }

    fun suspendForDeletion() {
        state.update { it.copy(standing = if (it.standing == Standing.Verified) Standing.Deleting else it.standing, epoch = it.epoch + 1) }
        suspendAccountWork?.invoke()
    }

    fun resumeAfterDeletionCancellation(account: String) {
        if (verifiedAccount == account) settle(verified = true)
    }

    suspend fun forgetDeletedAccount(account: String) {
        if (state.value.user?.id != account) return
        api.clearSession()
        check(!file.exists() || file.delete()) { "Unable to remove saved account. Retry cleanup." }
        remember(null)
        settle(verified = true)
    }

    fun dismissError() = state.update { it.copy(error = null) }

    private suspend fun changing(block: suspend () -> User?): Boolean = mutex.withLock {
        try { identify(leaving = true, block) } finally { state.update { it.copy(loading = false) } }
    }

    private suspend fun identify(leaving: Boolean, check: suspend () -> User?): Boolean {
        val confirmed = !leaving && state.value.standing == Standing.Verified
        if (leaving) leave() else pause()
        var verified = false
        try {
            val found = check()
            if (found != null) remember(found)
            verified = found != null || state.value.user == null
            state.update { it.copy(error = null) }
            return found != null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            verified = confirmed
            state.update { it.copy(error = failure.message) }
            return false
        } finally {
            settle(verified)
        }
    }

    private fun blocked(account: String?) = account != null && deletionBlocked?.invoke(account) == true

    private fun standing(user: User?, verified: Boolean) = when {
        user != null && !api.hasSession -> Standing.SignInRequired
        !verified -> Standing.Unverified
        blocked(user?.id) -> Standing.Deleting
        else -> Standing.Verified
    }

    private fun pause() {
        state.update { it.copy(standing = Standing.Unverified, epoch = it.epoch + 1, loading = true) }
        if (blocked(state.value.user?.id)) suspendAccountWork?.invoke() else suspendAccountSync?.invoke()
    }

    private suspend fun leave() {
        checkpointAccountWork?.invoke()
        state.update { it.copy(standing = Standing.Unverified, epoch = it.epoch + 1, loading = true) }
        suspendAccountWork?.invoke()
    }

    private fun settle(verified: Boolean) {
        val settled = state.updateAndGet { it.copy(standing = standing(it.user, verified)) }
        when {
            blocked(settled.user?.id) -> suspendAccountWork?.invoke()
            settled.standing == Standing.Unverified -> suspendAccountSync?.invoke()
            else -> resumeAccountWork?.invoke(settled.user?.id)
        }
    }

    private suspend fun attempt(block: suspend () -> Unit): Boolean = try {
        block()
        state.update { it.copy(error = null) }
        true
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (failure: Exception) {
        state.update { it.copy(error = failure.message) }
        false
    }

    private suspend fun remember(value: User?) {
        if (state.value.user?.id != value?.id) {
            file.delete()
            accountChange?.prepare(value?.id)
        }
        state.update { it.copy(user = value) }
        if (value != null) file.writeText(json.encodeToString(User.serializer(), value)) else file.delete()
    }

    private fun remembered(): User? = runCatching { json.decodeFromString(User.serializer(), file.readText()) }.getOrNull()

    private companion object {
        val json = Json { ignoreUnknownKeys = true }
    }
}
