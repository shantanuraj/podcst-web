package app.podcst.model

import kotlinx.serialization.KSerializer
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

open class ClosedSet<T : Enum<T>>(name: String, values: List<T>, private val unknown: T, private val wire: (T) -> String = { it.name }) : KSerializer<T> {
    private val known = values.associateBy(wire)
    override val descriptor = PrimitiveSerialDescriptor(name, PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: T) = encoder.encodeString(wire(value))
    override fun deserialize(decoder: Decoder): T = known[decoder.decodeString()] ?: unknown
}
