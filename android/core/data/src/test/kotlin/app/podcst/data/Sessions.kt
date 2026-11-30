package app.podcst.data

import app.podcst.model.User
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update

internal fun sessionOf(account: String?) = MutableStateFlow(SessionState(account?.let { User(it, "$it@podcst.test") }, Standing.Verified, loading = false))

internal fun MutableStateFlow<SessionState>.verify(account: String?) = update { sessionOf(account).value.copy(epoch = it.epoch + 1) }

internal fun MutableStateFlow<SessionState>.suspend() = update { it.copy(standing = Standing.Unverified, epoch = it.epoch + 1) }
