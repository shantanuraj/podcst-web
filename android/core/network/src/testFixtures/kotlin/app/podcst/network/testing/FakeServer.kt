package app.podcst.network.testing

import app.podcst.model.PlaybackRules
import app.podcst.network.PodcstApi
import app.podcst.network.SessionCookieStore
import java.util.concurrent.CopyOnWriteArrayList
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

data class Reply(val body: String = "{}", val code: Int = 200, val cookie: String? = null, val retryAfter: Long? = null)

data class Call(val path: String, val body: String, val query: String? = null, val method: String = "GET", val credential: String? = null)

class MemoryCookies(@Volatile private var value: String? = null) : SessionCookieStore {
    override fun read() = value
    override fun write(value: String) { this.value = value }
    override fun clear() { value = null }
}

class FakeServer(val cookies: SessionCookieStore, private val route: (Call) -> Reply) {
    constructor(route: (Call) -> Reply) : this(MemoryCookies(), route)

    val calls = CopyOnWriteArrayList<Call>()

    private val client = OkHttpClient.Builder().addInterceptor { chain ->
        val request = chain.request()
        val call = Call(request.url.encodedPath, request.body?.let { body -> Buffer().also(body::writeTo).readUtf8() }.orEmpty(), request.url.query, request.method, request.header("Cookie")?.removePrefix("session="))
        calls += call
        val reply = route(call)
        Response.Builder()
            .request(request)
            .protocol(Protocol.HTTP_1_1)
            .code(reply.code)
            .message("")
            .apply { reply.cookie?.let { header("Set-Cookie", "session=$it; Path=/") } }
            .apply { reply.retryAfter?.let { header("Retry-After", it.toString()) } }
            .body(reply.body.toResponseBody("application/json".toMediaType()))
            .build()
    }.build()

    suspend fun awaitCall(predicate: (Call) -> Boolean): Call = withContext(Dispatchers.Default) {
        withTimeout(5_000) {
            while (calls.none(predicate)) delay(10)
            calls.first(predicate)
        }
    }

    val api = PodcstApi(client, cookies, PlaybackRules.userAgent("1.0", 1), "https://podcst.test/".toHttpUrl())

    companion object {
        const val USER = """{"user":{"id":"u1","email":"you@podcst.app","hasPasskey":true}}"""
    }
}
