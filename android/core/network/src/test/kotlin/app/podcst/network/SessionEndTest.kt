package app.podcst.network

import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.MemoryCookies
import app.podcst.network.testing.Reply
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SessionEndTest {
    private var ended = 0
    private fun server(credential: String?, route: (app.podcst.network.testing.Call) -> Reply) =
        FakeServer(MemoryCookies(credential), route).also { it.api.sessionEnded = { ended++ } }

    @Test fun aRefusalDiscardsTheCredentialItsRequestCarriedAndNothingElse() = runTest {
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val server = server("first") { call ->
            if (call.credential == "first") { arrived.complete(Unit); runBlocking { release.await() } }
            Reply("""{"message":"Unauthorized"}""", 401)
        }
        val refused = async { runCatching { server.api.account() } }
        arrived.await()
        server.cookies.write("second")
        release.complete(Unit)
        assertEquals(401, (refused.await().exceptionOrNull() as ApiException).status)
        assertEquals("second", server.cookies.read())
        assertEquals(0, ended)

        assertEquals(401, (runCatching { server.api.account() }.exceptionOrNull() as ApiException).status)
        assertNull(server.cookies.read())
        assertFalse(server.api.hasSession)
        assertEquals(1, ended)

        assertEquals(401, (runCatching { server.api.account() }.exceptionOrNull() as ApiException).status)
        assertNull(server.calls.last().credential)
        assertEquals(1, ended)
    }

    @Test fun anAnswerToARequestSentBeforeSigningInIsIgnored() = runTest {
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val server = server("first") { arrived.complete(Unit); runBlocking { release.await() }; Reply("""{"user":null}""") }
        val check = async { runCatching { server.api.sessionUser() } }
        arrived.await()
        server.api.beginAuthentication()
        release.complete(Unit)
        assertTrue(check.await().exceptionOrNull() is CancellationException)
        assertEquals("first", server.cookies.read())
        assertEquals(0, ended)
    }

    @Test fun theSessionCheckEndsOnlyOnAnExplicitNullUser() = runTest {
        for (body in listOf("{}", """{"account":null}""", "<html>Sign in to this network</html>", "")) {
            val server = server("live") { Reply(body) }
            assertEquals(body, "invalid_response", (runCatching { server.api.sessionUser() }.exceptionOrNull() as ApiException).code)
            assertEquals(body, "live", server.cookies.read())
        }
        assertEquals(0, ended)

        val guest = server(null) { Reply("""{"user":null}""") }
        assertNull(guest.api.sessionUser())
        assertEquals(0, ended)

        val server = server("live") { Reply("""{"user":null}""") }
        assertNull(server.api.sessionUser())
        assertNull(server.cookies.read())
        assertEquals(1, ended)
    }

    @Test fun onlyAnUnauthenticatedAnswerEndsASessionOnOtherRoutes() = runTest {
        for (reply in listOf(
            Reply("""{"code":"request_forbidden","message":"Request origin refused"}""", 403),
            Reply("""{"code":"update_required","message":"Update Podcst to keep using this app"}""", 426),
            Reply("""{"code":"rate_limited","message":"Too many requests"}""", 429),
            Reply("""{"code":"unavailable","message":"State unavailable"}""", 503),
            Reply("""{"message":"Podcast not found"}""", 404),
        )) {
            val server = server("live") { reply }
            assertEquals(reply.code, (runCatching { server.api.followState() }.exceptionOrNull() as ApiException).status)
            assertEquals("live", server.cookies.read())
        }
        assertEquals(0, ended)

        val public = server("live") { Reply("""{"message":"Podcast unavailable"}""", 401) }
        assertEquals(401, (runCatching { public.api.top("us", 30) }.exceptionOrNull() as ApiException).status)
        assertNull(public.calls.single().credential)
        assertEquals("live", public.cookies.read())
        assertEquals(0, ended)

        val coded = server("live") { Reply("""{"code":"unauthenticated","message":"Unauthorized"}""", 403) }
        assertEquals(403, (runCatching { coded.api.followState() }.exceptionOrNull() as ApiException).status)
        assertNull(coded.cookies.read())
        assertEquals(1, ended)
    }

    @Test fun signingOutWithoutACredentialAsksNothingOfTheServer() = runTest {
        val guest = server(null) { error("Nothing to revoke") }
        guest.api.signOut()
        assertTrue(guest.calls.isEmpty())

        val server = server("live") { Reply("""{"success":true}""") }
        server.api.signOut()
        assertEquals("live", server.calls.single().credential)
        assertEquals("/api/auth/logout", server.calls.single().path)
        assertNull(server.cookies.read())
        assertEquals(0, ended)
    }
}
