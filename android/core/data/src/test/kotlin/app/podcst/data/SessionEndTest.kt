package app.podcst.data

import app.podcst.database.PlayerEntity
import app.podcst.database.PodcstDatabase
import app.podcst.database.entity
import app.podcst.model.*
import app.podcst.network.SessionCookieStore
import app.podcst.network.testing.Call
import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.MemoryCookies
import app.podcst.network.testing.PlaybackFixtures
import app.podcst.network.testing.Reply
import app.podcst.network.testing.StateFixtures
import java.io.File
import java.io.IOException
import kotlin.time.Duration
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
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
class SessionEndTest {
    private inner class Device(test: TestScope, cookies: SessionCookieStore) {
        val server = FakeServer(cookies) { call -> answer(call) ?: served(call) }
        val session = SessionRepository(application, server.api)
        val deletion = AccountDeletionRepository(application, server.api, session)
        val scopes = Scopes(application, session.session, DurableState(File(directory, "state.json")))
        val library = LibraryRepository(server.api, scopes, CatalogRepository(server.api, scopes, clock), clock)
        val progress = ProgressRepository(server.api, scopes, scheduler, clock)
        val stars = StarRepository(File(directory, "stars.json"), server.api.starRemote(), test.backgroundScope, session.session, clock, UnconfinedTestDispatcher(test.testScheduler))
        val foreground = ForegroundSync(stars, progress, library)
        val changes = mutableListOf<String?>()
        var checkpoints = 0
        var retirements = 0

        init {
            session.deletionBlocked = deletion::blocked
            server.api.deletionBlocked = { session.user?.id?.let(deletion::blocked) == true }
            deletion.suspend = { session.suspendForDeletion() }
            deletion.clean = { _, _ -> fail("Nothing confirmed this deletion") }
            session.checkpointAccountWork = { checkpoints++; scopes.checkpoint(); stars.checkpoint() }
            session.suspendAccountSync = stars::suspendSync
            session.suspendAccountWork = { retirements++; stars.retire() }
            session.resumeAccountWork = stars::resumeSync
            session.accountChange = AccountChange { account ->
                changes += account
                stars.retire()
                stars.switchAccount(account, activate = false)
                scopes.switch(account)
            }
            devices += this
        }

        val state get() = session.session.value
        val account get() = scopes.durable.account(ACCOUNT)
        val asked get() = server.calls.map { it.path }

        suspend fun idle(span: Duration) {
            val until = now + span
            while (now < until) {
                now += SyncRules.foregroundTick
                foreground.tick()
            }
        }

        suspend fun fill() {
            scopes.database.episodes().upsert(listOf(queued.entity(), downloaded.entity()))
            scopes.database.player().save(listOf(queued.identity.value), PlayerEntity(current = queued.identity.value, positionMs = 61_000, active = true, pausedAt = null))
            scopes.retainedMediaIdentities = { setOf(downloaded.identity.value) }
            assertTrue(stars.star(starred))
            stars.refresh()
            progress.record(queued, 61.seconds, false)
        }

        suspend fun assertKept() {
            assertEquals(ACCOUNT, state.user?.id)
            assertEquals(ACCOUNT, scopes.current.value.accountId)
            assertEquals(listOf(queued.identity.value), scopes.database.episodes().queue().map { it.identity })
            assertEquals(PlayerEntity(current = queued.identity.value, positionMs = 61_000, active = true, pausedAt = null), scopes.database.player().player())
            assertNotNull(scopes.database.episodes().get(downloaded.identity.value))
            assertEquals(61_000L, scopes.database.progress().get(queued.identity.value)?.positionMs)
            assertTrue(FOLLOWED in account.followed())
            assertTrue(FOLLOWED in library.podcasts.first().map { it.id })
            assertTrue(stars.status.value.ready)
            assertTrue(starred.id in stars.status.value.items.map { it.id })
            assertEquals(61, account.progressOverlay()[queued.id]?.positionSeconds)
            assertTrue(scopes.durable.status.value.pending)
            assertTrue(changes.isEmpty())
            assertEquals(0, retirements)
        }

        fun close() {
            val owner = scopes.current.value
            scopes.close()
            PodcstDatabase.delete(application, owner.key)
        }
    }

    private val application = RuntimeEnvironment.getApplication()
    private val directory = File(application.noBackupFilesDir, "session-end").apply { mkdirs() }
    private val remembered = File(application.noBackupFilesDir, "session.json")
    private val scheduler = object : WorkScheduler { override fun syncProgress() = Unit; override fun refreshFeeds() = Unit }
    private val json = Json { encodeDefaults = true }
    private val contracts = File(checkNotNull(System.getProperty("podcst.contracts")))
    private val devices = mutableListOf<Device>()
    private val sessions = mutableMapOf(LIVE to ACCOUNT)
    private val remote = StateFixtures(ACCOUNT) { Reply("null") }
    private val queued = PlaybackFixtures.episode(11)
    private val downloaded = PlaybackFixtures.episode(12)
    private val starred = PlaybackFixtures.episode(21)
    private var now = Duration.ZERO
    private val clock = { now.inWholeMilliseconds }
    private var answer: (Call) -> Reply? = { null }
    private var issued = FRESH
    private var followed = setOf(FOLLOWED)
    private var followRevision = 1L
    private var members = listOf<Long>()
    private var listRevision = 0L

    @After fun close() {
        devices.forEach { runCatching { it.close() } }
        for (account in listOf(null, ACCOUNT, OTHER)) PodcstDatabase.delete(application, Scope.key(account))
        directory.deleteRecursively()
        remembered.delete()
        File(application.noBackupFilesDir, "account-deletions.json").delete()
        File(application.noBackupFilesDir, "session.secret").delete()
    }

    private fun user(account: String) = """{"user":{"id":"$account","email":"${EMAILS.getValue(account)}","name":null,"image":null,"hasPasskey":false}}"""

    private fun served(call: Call): Reply {
        val account = sessions[call.credential]
        return when {
            call.path == "/api/auth/email-login" -> Reply("""{"verified":true}""", cookie = issued)
            call.path == "/api/auth/logout" -> Reply("""{"success":true}""")
            call.path == "/api/auth/session" -> Reply(account?.let(::user) ?: """{"user":null}""")
            call.path == PAGE -> Reply("""{"freshness":$FRESHNESS,"episodes":[],"total":0,"hasMore":false}""")
            account == null -> Reply("""{"code":"unauthenticated","message":"Unauthorized"}""", 401)
            call.path == "/api/account/deletion" && call.method == "POST" -> Reply(Json.parseToJsonElement(File(contracts, "deletion/fixtures.json").readText()).jsonObject.getValue("prepared").toString().replace("\"a\"", "\"$account\""))
            call.path == "/api/lists" -> Reply("""{"protocol":1,"accountId":"$account","generation":"${remote.generation}","lists":[{"id":"$LIST","kind":"starred","name":null,"revision":"$listRevision","itemCount":${members.size}}]}""")
            call.path == "/api/lists/$LIST/changes" -> star(account, Json.parseToJsonElement(call.body).jsonObject)
            call.path == "/api/lists/$LIST/items" -> Reply("""{"protocol":1,"accountId":"$account","generation":"${remote.generation}","listId":"$LIST","revision":"$listRevision","items":[${members.joinToString(",") { """{"episodeId":"$it","addedAt":$it,"availability":"available","freshness":null,"episode":null}""" }}],"nextCursor":null}""")
            call.path == "/api/progress" -> remote.route(call)
            call.path == "/api/subscriptions" && call.method == "POST" -> follow(json.decodeFromString(call.body))
            call.path == "/api/subscriptions" && call.query == "view=membership" -> Reply(json.encodeToString(StateSnapshot(1, account, remote.generation, StateRevision(followRevision.toString()), followed.map { StateFollowItem(StateID(it.toString()), StateID(followRevision.toString()), null, StateAvailability.available) })))
            call.path == "/api/subscriptions" -> Reply(followed.joinToString(",", "[", "]") { """{"id":"$it","feed":"https://feed.test/$it","title":"Podcast $it","episodes":[],"freshness":$FRESHNESS}""" })
            else -> error("Unexpected ${call.method} ${call.path}")
        }
    }

    private fun star(account: String, batch: kotlinx.serialization.json.JsonObject): Reply {
        val changes = batch.getValue("changes").jsonArray.map { it.jsonObject }
        for (change in changes) {
            val id = change.getValue("episodeId").jsonPrimitive.content.toLong()
            members = if (change.getValue("op").jsonPrimitive.content == "add") members + id else members - id
        }
        listRevision++
        return Reply("""{"protocol":1,"accountId":"$account","generation":"${remote.generation}","clientId":${batch.getValue("clientId")},"sequence":${batch.getValue("sequence")},"listId":"$LIST","revision":"$listRevision","results":[${changes.joinToString(",") { """{"episodeId":${it.getValue("episodeId")},"status":"applied"}""" }}]}""")
    }

    private fun follow(batch: StateBatch<StateFollowChange>): Reply {
        for (change in batch.changes) {
            followRevision++
            followed = if (change.followed) followed + change.podcastId.value.toLong() else followed - change.podcastId.value.toLong()
        }
        return Reply(json.encodeToString(StateAcknowledgement(1, batch.accountId, remote.generation, batch.clientId, batch.sequence, StateRevision(followRevision.toString()), batch.changes.map { StateFollowResult(it.podcastId, StateResult.applied) })))
    }

    private fun remember() = remembered.writeText("""{"id":"$ACCOUNT","email":"${EMAILS.getValue(ACCOUNT)}"}""")

    private suspend fun TestScope.signedIn(cookies: SessionCookieStore = MemoryCookies(LIVE)): Device {
        remember()
        return Device(this, cookies).also { device ->
            device.session.restore()
            device.foreground.refresh()
            assertEquals(Standing.Verified, device.state.standing)
            device.fill()
        }
    }

    private suspend fun TestScope.signedOutByTheServer(): Device = signedIn().also { device ->
        sessions.clear()
        device.session.restore()
        assertTrue(device.state.signInRequired)
    }

    @Test fun everySharedCaseEndsInItsStatedOutcome() = runTest {
        val cases = Json.parseToJsonElement(File(contracts, "api/session-end.json").readText()).jsonObject.getValue("cases").jsonArray.map { it.jsonObject }
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val name = case.getValue("name").jsonPrimitive.content
            val required = when (val request = case.getValue("request").jsonPrimitive.content) {
                "session" -> false
                "required" -> true
                else -> throw AssertionError("$name: unknown request $request")
            }
            val status = case.getValue("status").takeUnless { it is JsonNull }?.jsonPrimitive?.content?.toInt()
            val body = case.getValue("body").let { if (it is JsonPrimitive) it.content else it.toString() }
            remember()
            val device = Device(this, MemoryCookies(LIVE))
            if (required) {
                device.session.restore()
                device.foreground.refresh()
            }
            val before = device.state
            answer = { call -> if (status == null) throw IOException("unreachable") else Reply(body, status).takeIf { required == (call.path != "/api/auth/session") } }
            if (required) assertTrue(name, runCatching { device.server.api.followState() }.isFailure) else device.session.restore()
            val asked = device.server.calls.last()
            assertEquals(name, LIVE, asked.credential)
            assertEquals(name, if (required) "/api/subscriptions" else "/api/auth/session", asked.path)
            if (!required && device.state.standing == Standing.Verified) device.foreground.refresh() else testScheduler.runCurrent()
            when (val outcome = case.getValue("outcome").jsonPrimitive.content) {
                "signed_in" -> {
                    assertEquals(name, Standing.Verified, device.state.standing)
                    assertEquals(name, LIVE, device.server.cookies.read())
                }
                "sign_in_required" -> {
                    assertTrue(name, device.state.signInRequired)
                    assertNull(name, device.server.cookies.read())
                }
                "unchanged" -> {
                    assertEquals(name, before.standing, device.state.standing)
                    assertEquals(name, LIVE, device.server.cookies.read())
                }
                else -> throw AssertionError("$name: unknown outcome $outcome")
            }
            assertEquals(name, ACCOUNT, device.state.user?.id)
            assertEquals(name, ACCOUNT, device.scopes.current.value.accountId)
            assertTrue(name, device.changes.isEmpty())
            assertEquals(name, 0, device.retirements)
            assertTrue(name, remembered.exists())
            answer = { null }
            device.close()
            devices -= device
        }
    }

    @Test fun aSessionCheckThatFindsNoSessionKeepsTheAccountAndItsWork() = runTest {
        val device = signedIn()
        val owner = device.scopes.current.value
        sessions.clear()
        device.session.restore()

        assertTrue(device.state.signInRequired)
        assertEquals(EMAILS.getValue(ACCOUNT), device.state.user?.email)
        assertNull(device.state.error)
        assertFalse(device.state.loading)
        assertNull(device.server.cookies.read())
        assertSame(owner, device.scopes.current.value)
        device.assertKept()

        val asked = device.server.calls.size
        val later = PlaybackFixtures.episode(22)
        device.progress.record(downloaded, 9.seconds, false)
        assertTrue(device.stars.star(later))
        device.library.toggle(Podcast(id = 8, feed = "https://feed.test/8", title = "Podcast 8"), subscribed = false)
        device.session.restore()
        device.foreground.refresh()
        device.idle(30.minutes)
        device.stars.retry()
        device.progress.sync()
        device.library.refresh()
        assertNull(device.progress.restoreLatest())
        assertTrue(runCatching { StateRecovery(device.server.api, device.scopes).useSyncedVersion(SyncedVersion(owner, device.scopes.epoch, device.account, emptyList())) }.isFailure)
        assertEquals(asked, device.server.calls.size)

        assertEquals(listOf(11L, 12L), device.account.progressQueued.map { it.episodeId.value.toLong() })
        assertEquals(setOf(FOLLOWED, 8L), device.account.followed())
        assertEquals(setOf(21L, 22L), device.stars.status.value.items.map { it.id }.toSet())
        assertTrue(device.stars.status.value.pending)
        assertNull(device.stars.status.value.error)
        device.assertKept()
    }

    @Test fun anOfflineRelaunchKeepsTheAccountAndAsksNothing() = runTest {
        val first = signedOutByTheServer()
        val cookies = first.server.cookies
        first.scopes.close()
        answer = { throw IOException("offline") }

        val relaunched = Device(this, cookies)
        assertTrue(relaunched.state.signInRequired)
        assertEquals(ACCOUNT, relaunched.scopes.current.value.accountId)
        assertTrue(relaunched.stars.status.value.ready)
        relaunched.session.restore()
        relaunched.foreground.refresh()
        relaunched.idle(30.minutes)

        assertTrue(relaunched.state.signInRequired)
        assertFalse(relaunched.state.loading)
        assertEquals(EMAILS.getValue(ACCOUNT), relaunched.state.user?.email)
        assertTrue(relaunched.server.calls.isEmpty())
        relaunched.assertKept()
    }

    @Test fun signingInAgainAsTheSameAccountResumesAndSendsWhatWasKept() = runTest {
        val device = signedOutByTheServer()
        val owner = device.scopes.current.value
        device.library.toggle(Podcast(id = 8, feed = "https://feed.test/8", title = "Podcast 8"), subscribed = false)
        assertTrue(device.stars.star(PlaybackFixtures.episode(22)))
        val asked = device.server.calls.size
        sessions[FRESH] = ACCOUNT

        assertTrue(device.session.signIn(EMAILS.getValue(ACCOUNT), "123456"))
        device.foreground.refresh()

        assertEquals(Standing.Verified, device.state.standing)
        assertEquals(FRESH, device.server.cookies.read())
        assertTrue(device.changes.isEmpty())
        assertSame(owner, device.scopes.current.value)
        val sent = device.server.calls.drop(asked)
        assertTrue(sent.none { it.credential == LIVE })
        assertEquals(1, sent.count { it.path == "/api/progress" && it.method == "PUT" && it.credential == FRESH })
        assertEquals(1, sent.count { it.path == "/api/subscriptions" && it.method == "POST" && it.credential == FRESH })
        assertEquals(1, sent.count { it.path == "/api/lists/$LIST/changes" && it.credential == FRESH })
        assertEquals(setOf(FOLLOWED, 8L), followed)
        assertEquals(listOf(21L, 22L), members)
        assertFalse(device.account.pending)
        assertFalse(device.stars.status.value.pending)
        assertFalse(device.scopes.durable.status.value.pending)
        assertEquals(listOf(queued.identity.value), device.scopes.database.episodes().queue().map { it.identity })
        assertNotNull(device.scopes.database.episodes().get(downloaded.identity.value))
        assertEquals(listOf(22L, 21L), device.stars.status.value.items.map { it.id })
    }

    @Test fun signingInAsAnotherAccountTakesTheAccountChangePath() = runTest {
        val device = signedOutByTheServer()
        sessions[FRESH] = OTHER

        assertTrue(device.session.signIn(EMAILS.getValue(OTHER), "123456"))

        assertEquals(listOf<String?>(OTHER), device.changes)
        assertEquals(1, device.checkpoints)
        assertEquals(OTHER, device.state.user?.id)
        assertEquals(Standing.Verified, device.state.standing)
        assertEquals(OTHER, device.scopes.current.value.accountId)
        assertTrue(device.account.pending)
        assertFalse(device.scopes.durable.status.value.pending)
        assertTrue(device.stars.status.value.items.isEmpty())
    }

    @Test fun signingOutWhileSignInIsRequiredIsTheVoluntarySignOut() = runTest {
        val device = signedOutByTheServer()
        val asked = device.server.calls.size

        device.session.signOut()

        assertEquals(listOf<String?>(null), device.changes)
        assertEquals(1, device.checkpoints)
        assertEquals(1, device.retirements)
        assertNull(device.state.user)
        assertEquals(Standing.Verified, device.state.standing)
        assertNull(device.scopes.current.value.accountId)
        assertFalse(remembered.exists())
        assertEquals(asked, device.server.calls.size)
        assertTrue(device.account.pending)
    }

    @Test fun aServerFailureARetiredBuildAndALostConnectionChangeNothing() = runTest {
        val device = signedIn()
        val owner = device.scopes.current.value
        val failures = listOf<(Call) -> Reply>(
            { Reply("""{"code":"unavailable","message":"State unavailable"}""", 503) },
            { Reply("""{"code":"update_required","message":"Update Podcst to keep using this app"}""", 426, retryAfter = 3600) },
            { Reply("""{"message":"Request origin refused"}""", 403) },
            { Reply("""{"message":"Too many requests"}""", 429, retryAfter = 60) },
            { Reply("{}") },
            { throw IOException("offline") },
        )
        for ((index, failure) in failures.withIndex()) {
            answer = failure
            device.session.restore()
            testScheduler.runCurrent()
            assertEquals(Standing.Verified, device.state.standing)
            assertEquals(index == 1, device.server.api.updateRequired.value != null)
            assertEquals(LIVE, device.server.cookies.read())
            assertSame(owner, device.scopes.current.value)
            device.assertKept()

            answer = { null }
            now += SyncRules.retryAdviceLimit
            device.session.restore()
            testScheduler.runCurrent()
            device.stars.refresh()
            assertEquals(Standing.Verified, device.state.standing)
            assertNull(device.server.api.updateRequired.value)
            now += SyncRules.retryAdviceLimit
            answer = { call -> failure(call).takeIf { call.path != "/api/auth/session" } }
            assertEquals(SyncOutcome.Retry, device.progress.sync())
            assertEquals(Standing.Verified, device.state.standing)
            assertEquals(LIVE, device.server.cookies.read())
            device.assertKept()
            answer = { null }
            now += SyncRules.retryAdviceLimit
            assertEquals(SyncOutcome.Done, device.progress.sync())
            device.stars.refresh()
            device.progress.record(queued, 61.seconds, false)
        }
    }

    @Test fun anUnauthenticatedStateRouteMidSessionRequiresSignInAndKeepsTheFrozenWork() = runTest {
        val device = signedIn()
        val owner = device.scopes.current.value
        answer = { call -> Reply("""{"code":"unauthenticated","message":"Unauthorized"}""", 401).takeIf { call.method == "PUT" } }

        assertEquals(SyncOutcome.Done, device.progress.sync())

        assertTrue(device.state.signInRequired)
        assertNull(device.server.cookies.read())
        assertSame(owner, device.scopes.current.value)
        val frozen = device.account.progressFlight
        assertNotNull(frozen)
        assertNull(frozen?.ack)
        assertNull(device.account.progressBlocked)
        assertTrue(device.scopes.durable.status.value.pending)
        assertNull(device.scopes.durable.status.value.error)
        assertTrue(device.stars.status.value.ready)
        assertTrue(device.changes.isEmpty())
        assertEquals(0, device.retirements)

        val asked = device.server.calls.size
        device.idle(30.minutes)
        device.session.restore()
        assertEquals(asked, device.server.calls.size)
        assertEquals(frozen, device.account.progressFlight)

        answer = { null }
        sessions[FRESH] = ACCOUNT
        assertTrue(device.session.signIn(EMAILS.getValue(ACCOUNT), "123456"))
        assertEquals(SyncOutcome.Done, device.progress.sync())
        val writes = device.server.calls.filter { it.method == "PUT" }
        assertEquals(listOf(LIVE, FRESH), writes.map { it.credential })
        assertEquals(writes.first().body, writes.last().body)
        assertFalse(device.account.pending)
    }

    @Test fun aDeletionRecordKeepsItsRulesAndARefusalConfirmsNothing() = runTest {
        val device = signedIn()
        device.deletion.prepare(ACCOUNT)
        assertNull(device.deletion.error.value)
        assertEquals(Standing.Deleting, device.state.standing)
        answer = { call -> Reply("""{"message":"Unauthorized"}""", 401).takeIf { call.method == "DELETE" } }

        device.deletion.submit(ACCOUNT, "123456")

        assertTrue(device.state.signInRequired)
        assertTrue(device.deletion.blocked(ACCOUNT))
        val record = device.deletion.records.value.single()
        assertEquals(DeletionStatus.unknown, record.outcome)
        assertNull(record.cleanup)
        assertEquals(ACCOUNT, device.scopes.current.value.accountId)
        assertTrue(device.account.pending)
        assertNotNull(device.scopes.database.episodes().get(downloaded.identity.value))

        val retired = device.retirements
        device.session.restore()
        assertEquals(retired + 1, device.retirements)
        device.deletion.submit(ACCOUNT, "123456")
        assertEquals("Sign in to the same account again", device.deletion.error.value)
        assertEquals(1, device.server.calls.count { it.method == "DELETE" })
    }

    @Test fun anUnreadableCredentialRequiresSignInWithoutTouchingWhatIsStored() = runTest {
        val secret = File(application.noBackupFilesDir, "session.secret").apply { writeBytes(byteArrayOf(12, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)) }
        val stored = secret.readBytes()
        remember()
        val profile = remembered.readText()

        val device = Device(this, SecureStore(application, "session"))
        assertTrue(device.state.signInRequired)
        device.session.restore()
        device.foreground.refresh()
        device.idle(30.minutes)

        assertTrue(device.state.signInRequired)
        assertEquals(ACCOUNT, device.scopes.current.value.accountId)
        assertTrue(device.server.calls.isEmpty())
        assertArrayEquals(stored, secret.readBytes())
        assertEquals(profile, remembered.readText())
        assertTrue(device.changes.isEmpty())
        assertEquals(0, device.retirements)
    }

    private companion object {
        const val ACCOUNT = "3f9a6c2e8b1d4f7a0c5e9b2d6a8f1c3e7b4d0a92"
        const val OTHER = "7c1e5a9d3b2f4e6a8c0d1b3f5a7e9c2d4b6f8a01"
        const val LIVE = "live"
        const val FRESH = "fresh"
        const val FOLLOWED = 7L
        const val LIST = "0c339753-cb50-477c-843e-e641b414a060"
        const val PAGE = "/api/feed/episodes"
        const val FRESHNESS = """{"content":"cached","state":"fresh","checkedAtMs":1791499200000,"retryAtMs":null}"""
        val EMAILS = mapOf(ACCOUNT to "listener@example.com", OTHER to "other@example.com")
    }
}
