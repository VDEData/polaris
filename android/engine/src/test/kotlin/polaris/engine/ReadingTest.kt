package polaris.engine

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.runBlocking
import polaris.engine.MultiBusFixture.busLeg
import polaris.engine.MultiBusFixture.stopA
import polaris.engine.MultiBusFixture.t0
import kotlin.coroutines.CoroutineContext
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Long answers are read away from whoever asked, who may be on the main thread. */
class ReadingTest {
    /** A thread to one side that counts what it's given. */
    private class Aside : CoroutineDispatcher() {
        var count = 0
        override fun dispatch(context: CoroutineContext, block: Runnable) { count += 1; block.run() }
    }

    private val aside = Aside()
    private val http = HTTP(object : HttpTransport {
        override val reading get() = aside
        override suspend fun send(request: HttpRequest) = HttpResponse(200, """{"stopTimes":[]}""".toByteArray())
    }, "test")

    @Test fun departuresAreReadToOneSide() = runBlocking {
        val provider = DepartureProvider(http)
        provider.board(busLeg())
        assertEquals(1, aside.count)
        provider.nearby(stopA, t0)
        provider.nearbyWithStops(stopA, t0)
        assertEquals(3, aside.count)
    }

    @Test fun onAPhoneThatIsNotTheMainThread() {
        assertEquals(Dispatchers.Default, OkHttpTransport().reading)
        assertTrue(HTTP({ HttpResponse(200, ByteArray(0)) }, "test").reading == kotlin.coroutines.EmptyCoroutineContext)
    }
}
