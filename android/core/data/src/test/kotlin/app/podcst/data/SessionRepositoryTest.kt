package app.podcst.data

import app.podcst.database.PodcstDatabase
import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.MemoryCookies
import app.podcst.network.testing.Reply
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class SessionRepositoryTest {
    private val context = RuntimeEnvironment.getApplication()
    private val remembered = File(context.noBackupFilesDir, "session.json")

    @After fun forget() { remembered.delete() }

    private fun remember() = remembered.writeText("""{"id":"u1","email":" You@Podcst.app","hasPasskey":true}""")

    @Test fun delayedRestorationResumesReadersBeforeAnnouncingCompletion() = runTest {
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val server = FakeServer { call ->
            check(call.path == "/api/auth/session")
            arrived.complete(Unit)
            runBlocking { release.await() }
            Reply("""{"user":null}""")
        }
        val session = SessionRepository(context, server.api)
        val scopes = Scopes(context, session.session)
        val completed = mutableListOf<Boolean>()
        val observation = backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            session.session.collect { if (!it.loading) completed += scopes.verified }
        }
        try {
            val restoring = async { session.restore() }
            arrived.await()
            assertTrue(session.session.value.loading)
            assertTrue(completed.isEmpty())
            release.complete(Unit)
            restoring.await()
            assertEquals(listOf(true), completed)
        } finally {
            release.complete(Unit)
            observation.cancel()
            scopes.close()
            PodcstDatabase.delete(context, Scope.key(null))
        }
    }

    @Test fun theRememberedAccountIsActiveBeforeAnyAnswerWithOrWithoutItsCredential() = runTest {
        remember()
        for (credential in listOf("token", null)) {
            val session = SessionRepository(context, FakeServer(MemoryCookies(credential)) { error("Nothing was asked") }.api)
            val scopes = Scopes(context, session.session)
            try {
                assertEquals("u1", session.user?.id)
                assertEquals(if (credential == null) Standing.SignInRequired else Standing.Unverified, session.session.value.standing)
                assertNull(session.verifiedAccount)
                assertEquals("u1", scopes.current.value.accountId)
                assertFalse(scopes.verified)
                assertEquals(credential == null, scopes.reading)
            } finally {
                scopes.close()
                PodcstDatabase.delete(context, Scope.key("u1"))
            }
        }
    }

    @Test fun repeatedGuestVerificationDoesNotRetirePlayback() = verifiesWithoutRetiring("""{"user":null}""", null)

    @Test fun repeatedAccountVerificationDoesNotRetirePlayback() = verifiesWithoutRetiring(FakeServer.USER, "token")

    @Test fun failedVerificationPreservesPlaybackAndTheConfirmedAccount() = runTest {
        var reply = Reply(FakeServer.USER)
        val session = SessionRepository(context, FakeServer(MemoryCookies("token")) { reply }.api)
        session.restore()
        var syncing = true
        session.suspendAccountSync = { syncing = false }
        session.suspendAccountWork = { fail("Revalidation must not retire playback") }
        session.accountChange = AccountChange { fail("An unavailable server cannot change the account") }
        session.resumeAccountWork = { syncing = true }
        reply = Reply("{}", 503)
        session.restore()
        assertEquals("u1", session.user?.id)
        assertEquals("u1", session.verifiedAccount)
        assertEquals(Standing.Verified, session.session.value.standing)
        assertNotNull(session.session.value.error)
        assertTrue(syncing)
        assertFalse(session.session.value.loading)
    }

    @Test fun cancelledVerificationPreservesPlaybackAndSuspendsSync() = runTest {
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        var delayed = false
        val session = SessionRepository(context, FakeServer(MemoryCookies("token")) {
            if (delayed) { arrived.complete(Unit); runBlocking { release.await() } }
            Reply(FakeServer.USER)
        }.api)
        session.restore()
        var syncing = true
        session.suspendAccountSync = { syncing = false }
        session.suspendAccountWork = { fail("Cancelled revalidation must not retire playback") }
        session.resumeAccountWork = { syncing = true }
        delayed = true
        val restoring = async { session.restore() }
        try {
            arrived.await()
            restoring.cancelAndJoin()
            assertEquals("u1", session.user?.id)
            assertNull(session.verifiedAccount)
            assertFalse(syncing)
            assertFalse(session.session.value.loading)
        } finally { release.complete(Unit) }
    }

    @Test fun aDifferentIdentityIsPreparedBeforeItIsPublished() = runTest {
        var next = Reply(FakeServer.USER)
        val session = SessionRepository(context, FakeServer(MemoryCookies("token")) { next }.api)
        session.restore()
        val prepared = mutableListOf<String?>()
        session.accountChange = AccountChange { account ->
            assertEquals("u1", session.user?.id)
            prepared += account
        }
        next = Reply(FakeServer.USER.replace("u1", "u2"))
        session.restore()
        assertEquals(listOf<String?>("u2"), prepared)
        assertEquals("u2", session.verifiedAccount)
    }

    @Test fun anAnswerThatEndsTheSessionNeverLeavesTheAccount() = runTest {
        for (reply in listOf(Reply("""{"user":null}"""), Reply("""{"message":"Unauthorized"}""", 401))) {
            var next = Reply(FakeServer.USER)
            val server = FakeServer(MemoryCookies("token")) { next }
            val session = SessionRepository(context, server.api)
            session.restore()
            val resumed = mutableListOf<String?>()
            session.accountChange = AccountChange { fail("The account stays on this device") }
            session.suspendAccountWork = { fail("An ended session must not retire playback") }
            session.checkpointAccountWork = { fail("An ended session is not a departure") }
            session.resumeAccountWork = { resumed += it }
            next = reply
            session.restore()
            assertEquals("u1", session.user?.id)
            assertTrue(session.session.value.signInRequired)
            assertNull(session.verifiedAccount)
            assertNull(server.cookies.read())
            assertTrue(remembered.exists())
            assertEquals(listOf<String?>("u1"), resumed)
            val asked = server.calls.size
            session.restore()
            assertEquals(asked, server.calls.size)
            assertFalse(session.session.value.loading)
        }
    }

    @Test fun aFailedSignInWhileSignInIsRequiredReturnsToTheSameStateWithPlaybackResumed() = runTest {
        remember()
        val session = SessionRepository(context, FakeServer { Reply("""{"message":"Invalid or expired code"}""", 400) }.api)
        val steps = mutableListOf<String>()
        session.checkpointAccountWork = { steps += "checkpoint" }
        session.suspendAccountWork = { steps += "retire" }
        session.resumeAccountWork = { steps += "resume $it" }
        session.accountChange = AccountChange { fail("Nothing changed the account") }
        assertFalse(session.signIn(" You@Podcst.app", "000000"))
        assertEquals(listOf("checkpoint", "retire", "resume u1"), steps)
        assertTrue(session.session.value.signInRequired)
        assertEquals("Invalid or expired code", session.session.value.error)
        assertEquals(" You@Podcst.app", session.user?.email)
    }

    @Test fun aSignInTheServerDoesNotHonourLeavesTheRememberedAccountInPlace() = runTest {
        remember()
        val server = FakeServer { call -> if (call.path == "/api/auth/email-login") Reply("""{"verified":true}""", cookie = "fresh") else Reply("""{"user":null}""") }
        val session = SessionRepository(context, server.api)
        session.accountChange = AccountChange { fail("The account stays on this device") }
        assertFalse(session.signIn(" You@Podcst.app", "123456"))
        assertEquals("fresh", server.calls.last().credential)
        assertNull(server.cookies.read())
        assertEquals("u1", session.user?.id)
        assertTrue(session.session.value.signInRequired)
    }

    @Test fun deletionBlockedAccountRetiresPlaybackBeforeVerification() = runTest {
        var suspended = false
        var blocked = false
        val session = SessionRepository(context, FakeServer(MemoryCookies("token")) {
            if (blocked) assertTrue(suspended)
            Reply(FakeServer.USER)
        }.api)
        session.restore()
        session.deletionBlocked = { blocked }
        session.suspendAccountWork = { suspended = true }
        session.resumeAccountWork = { fail("Deletion must keep account work suspended") }
        blocked = true
        session.restore()
        assertTrue(suspended)
        assertEquals(Standing.Deleting, session.session.value.standing)
        assertEquals("u1", session.verifiedAccount)
    }

    private fun verifiesWithoutRetiring(body: String, credential: String?) = runTest {
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        var delayed = false
        val session = SessionRepository(context, FakeServer(MemoryCookies(credential)) {
            if (delayed) { arrived.complete(Unit); runBlocking { release.await() } }
            Reply(body)
        }.api)
        session.restore()
        var syncing = true
        session.suspendAccountSync = { syncing = false }
        session.suspendAccountWork = { fail("Revalidation must not retire playback") }
        session.accountChange = AccountChange { fail("The same account must not be prepared again") }
        session.resumeAccountWork = { syncing = true }
        delayed = true
        val restoring = async { session.restore() }
        try {
            arrived.await()
            assertFalse(syncing)
            assertTrue(session.session.value.loading)
            release.complete(Unit)
            restoring.await()
            assertTrue(syncing)
            assertEquals(Standing.Verified, session.session.value.standing)
            assertNull(session.session.value.error)
            assertFalse(session.session.value.loading)
        } finally { release.complete(Unit) }
    }
}
