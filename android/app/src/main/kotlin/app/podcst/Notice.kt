package app.podcst

import app.podcst.data.SessionState

sealed interface Notice {
    data object Update : Notice
    data class SignIn(val email: String) : Notice
}

fun notice(updateRequired: Boolean, session: SessionState, deleting: Boolean): Notice? = when {
    updateRequired -> Notice.Update
    session.signInRequired && !deleting -> session.user?.let { Notice.SignIn(it.email) }
    else -> null
}
