package app.podcst

import app.podcst.data.SessionState
import app.podcst.data.Standing
import app.podcst.model.User
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class NoticeTest {
    private val account = User("3f9a6c2e8b1d4f7a0c5e9b2d6a8f1c3e7b4d0a92", "listener@example.com")
    private val ended = SessionState(account, Standing.SignInRequired, loading = false)

    @Test fun anEndedSessionNamesTheRememberedAccount() {
        assertEquals(Notice.SignIn("listener@example.com"), notice(updateRequired = false, ended, deleting = false))
    }

    @Test fun aRetiredBuildShowsOnlyTheUpdate() {
        assertEquals(Notice.Update, notice(updateRequired = true, ended, deleting = false))
        assertEquals(Notice.Update, notice(updateRequired = true, ended, deleting = true))
        assertEquals(Notice.Update, notice(updateRequired = true, SessionState(loading = false), deleting = false))
    }

    @Test fun aDeletionRecordTakesPrecedenceOverTheSignInNotice() {
        assertNull(notice(updateRequired = false, ended, deleting = true))
    }

    @Test fun nothingIsShownWhileTheAccountHoldsItsCredentialOrForAGuest() {
        for (standing in listOf(Standing.Unverified, Standing.Verified, Standing.Deleting)) {
            assertNull(notice(updateRequired = false, ended.copy(standing = standing), deleting = false))
        }
        assertNull(notice(updateRequired = false, SessionState(loading = false), deleting = false))
    }
}
