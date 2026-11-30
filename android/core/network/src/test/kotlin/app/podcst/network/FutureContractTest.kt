package app.podcst.network

import app.podcst.model.*
import app.podcst.network.testing.FakeServer
import app.podcst.network.testing.Reply
import java.io.File
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class FutureContractTest {
    private val contracts = File(checkNotNull(System.getProperty("podcst.contracts")))
    private val fixtures = File(contracts, "fixtures/future")
    private val index = Json.parseToJsonElement(File(fixtures, "index.json").readText()).jsonObject
    private val account = "3f9a6c2e8b1d4f7a0c5e9b2d6a8f1c3e7b4d0a92"
    private val generation = "17adbd84-d0e4-4e2d-ad9f-b084efee3211"
    private val client = "a7a2e014-b64f-4487-9c92-71cd59fc0cf7"
    private val list = "0c339753-cb50-477c-843e-e641b414a060"

    private fun api(name: String) = FakeServer { Reply(File(fixtures, name).readText(), index.getValue(name).jsonObject.getValue("status").jsonPrimitive.int) }.api

    private fun conservative(freshness: FeedFreshness?) {
        assertEquals(FeedFreshness.Content.missing, freshness?.content)
        assertEquals(FeedFreshness.State.unavailable, freshness?.state)
    }

    @Test
    fun aLaterServerIsReadConservativelyAndNeverFailsAResponse() = runTest {
        assertEquals(fixtures.listFiles().orEmpty().map { it.name }.toSet() - "index.json", index.keys)
        for (name in index.keys) when (name) {
            "account.json" -> api(name).account().preferences!!.let { assertEquals(name, 3.0, it.speed, 0.0); assertFalse(name, it.supported) }
            "deletion-status.json" -> assertEquals(name, DeletionStatus.unknown, api(name).deletionStatus("receipt").status)
            "feed-episodes.json" -> api(name).episodes(900001).let { assertEquals(name, 1, it.episodes.size); conservative(it.freshness) }
            "feed-refresh.json" -> conservative(api(name).refresh(1).freshness)
            "subscriptions.json" -> api(name).subscriptions().single().let { assertEquals(name, 1, it.episodes.size); conservative(it.freshness) }
            "follow-state.json" -> assertEquals(name, listOf(StateAvailability.available, StateAvailability.unavailable), api(name).followState().items.map { it.availability })
            "follow-changes.json" -> assertEquals(name, StateResult.unchanged, api(name).changeFollows(StateBatch(1, account, generation, client, StateID("1"), listOf(StateFollowChange(StateID("910001"), true)))).results.single().status)
            "follow-resolution.json" -> api(name).resolveSubscriptions(account, generation, listOf("https://example.invalid/a", "https://example.invalid/b", "https://example.invalid/c")).items.let { items ->
                assertEquals(name, listOf(FeedResolutionItem.Status.resolved, FeedResolutionItem.Status.unavailable, FeedResolutionItem.Status.retry), items.map { it.status })
                assertNull(name, items.last().retryAfterSeconds)
            }
            "progress-changes.json" -> assertEquals(name, StateResult.unchanged, api(name).changeProgress(StateBatch(1, account, generation, client, StateID("1"), listOf(StateProgressChange(StateID("910001"), 12, null)))).results.single().status)
            "progress-changes.refused.json" -> (runCatching { api(name).changeProgress(StateBatch(1, account, generation, client, StateID("1"), listOf(StateProgressChange(StateID("910001"), 12, null)))) }.exceptionOrNull() as ApiException).let {
                assertEquals(name, 422, it.status)
                assertEquals(name, "x-future", it.code)
            }
            "progress-state.json" -> assertEquals(name, 12, api(name).progressState(listOf(9007199254740993)).items.single().progress?.positionSeconds)
            "lists.json" -> api(name).lists().lists.let { lists ->
                assertEquals(name, "x-future", lists.first().kind)
                assertEquals(name, list, lists.single { it.kind == "starred" }.id)
            }
            "list-items.membership.json" -> assertEquals(name, listOf(ListAvailability.Available, ListAvailability.Unavailable), api(name).listMembership(list).items.map { it.availability })
            "list-items.episodes.json" -> api(name).listEpisodes(list).items.let { items ->
                assertEquals(name, listOf(ListAvailability.Available, ListAvailability.Unavailable), items.map { it.membership.availability })
                assertEquals(name, 910001L, items.first().episode?.id)
                conservative(items.first().freshness)
            }
            "list-changes.json" -> assertEquals(
                name,
                listOf(ListChangeResult.Status.Applied, ListChangeResult.Status.Unchanged, ListChangeResult.Status.NotFound),
                api(name).changeList(list, ListBatch(client, "9007199254740993", listOf(910001L, 910002L, 910003L).map { ListChange(ListChange.Operation.Add, it) }), account, generation, false).results.map { it.status },
            )
            else -> throw AssertionError("Unmapped future fixture $name")
        }
    }
}
