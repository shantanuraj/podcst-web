package app.podcst.model

import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Test

class UnknownValuesTest {
    private val contract = Contracts.read("api/unknown-values.json")
    private val readers: Map<String, List<KSerializer<*>>> = mapOf(
        "freshness.content" to listOf(FeedFreshness.Content.serializer()),
        "freshness.state" to listOf(FeedFreshness.State.serializer()),
        "resolutionItem.status" to listOf(FeedResolutionItem.Status.serializer()),
        "acknowledgement.status" to listOf(StateResult.serializer(), ListChangeResult.Status.serializer()),
        "follow.availability" to listOf(StateAvailability.serializer()),
        "listItem.availability" to listOf(ListAvailability.serializer()),
        "deletion.status" to listOf(DeletionStatus.serializer()),
        "chapters.source" to listOf(ChapterSource.serializer()),
    )

    private fun <T> KSerializer<T>.read(value: String) = Json.encodeToJsonElement(this, Json.decodeFromJsonElement(this, JsonPrimitive(value)))

    @Test
    fun everyClosedSetReadsKnownValuesAsThemselvesAndUnknownOnesAsItsSubstitute() {
        val fields = contract.getValue("fields").jsonObject
        assertEquals(fields.keys, readers.keys)
        for ((field, rule) in fields) for (reader in readers.getValue(field)) {
            for (value in rule.jsonObject.getValue("known").strings) assertEquals(field, JsonPrimitive(value), reader.read(value))
            assertEquals(field, rule.jsonObject.getValue("unknown"), reader.read(contract.getValue("placeholder").string))
        }
    }
}
