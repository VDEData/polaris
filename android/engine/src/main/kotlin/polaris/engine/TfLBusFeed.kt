package polaris.engine

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.time.Instant

/**
 * What TfL answers about buses, asked for once however many are listening: the routes, which don't
 * change while the app runs, and each line's times, asked for at most every half minute.
 *
 * Each listener opens a [Reader]. A request goes on for as long as a reader waits for it. When the
 * last one leaves, it's dropped as if it had never been sent, so whoever wants the line next asks
 * straight away instead of waiting behind a request nobody wanted.
 */
class TfLBusFeed(
    private val http: HTTP,
    private val budget: TfLRequestBudget = TfLRequestBudget.shared,
    private val clock: () -> Instant = Instant::now,
    dispatcher: CoroutineDispatcher = Dispatchers.Default,
) {
    /** Why TfL hasn't answered: too many requests for now, or it couldn't be reached. */
    enum class Problem { rateLimited, unreachable }

    /** One line's times as TfL gave them [at] a moment. */
    data class Answer(
        val predictions: List<TfLBuses.Prediction>,
        /** Calls behind the buses that this answer leaves out: see [TfLBuses.passed]. */
        val passed: List<TfLBuses.Prediction>,
        val at: Instant,
    )

    /** The lines TfL has answered about recently, by id. */
    data class Times(
        val answers: Map<String, Answer>,
        /** Set when the last request for one of the lines came to nothing, even if an earlier answer still holds. */
        val problem: Problem?,
        /** When it's worth asking again: once every line can be asked for in one request. */
        val nextInSeconds: Double,
    )

    /** A line's routes, both ways. With a [problem], one way or more is still to be found out. */
    data class Routes(val routes: List<TfLBuses.Route>, val problem: Problem?)

    private class Line {
        var askedAt: Instant? = null
        var answer: Answer? = null
        var problem: Problem? = null

        fun waitSeconds(now: Instant): Double =
            askedAt?.let { now since it }?.takeIf { it in 0.0..ASK_EVERY_SECONDS }?.let { ASK_EVERY_SECONDS - it } ?: 0.0
    }

    private data class RouteKey(val lineID: String, val direction: String)

    /** What came of asking for a line's route one way. Nothing to show for it is only believed for so long. */
    private class RouteAnswer(val routes: List<TfLBuses.Route>, val problem: Problem?, val at: Instant) {
        fun holds(now: Instant): Boolean = when {
            routes.isNotEmpty() -> true
            problem != null -> (now since at) in 0.0..<RETRY_ROUTE_SECONDS
            else -> (now since at) in 0.0..<NO_ROUTE_SECONDS
        }
    }

    /** A request on its way, and who is waiting for it. */
    private class Flight(val abandon: (Flight) -> Unit) {
        lateinit var job: Job
        val waiting = mutableListOf<Reader>()
    }

    private sealed interface Reply<out T> {
        data class Got<T>(val value: T) : Reply<T>
        /** TfL understood and has nothing for it. */
        data object Refused : Reply<Nothing>
        data class Failed(val problem: Problem) : Reply<Nothing>
    }

    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val lock = Any()
    private val lines = mutableMapOf<String, Line>()
    private val lineFlights = mutableMapOf<String, Flight>()
    private val routeAnswers = mutableMapOf<RouteKey, RouteAnswer>()
    private val routeFlights = mutableMapOf<RouteKey, Flight>()

    fun reader(): Reader = Reader()

    /**
     * Seconds until asking about these lines again would bring anything new: half a minute after TfL
     * was last asked, whoever asked. Screens that go by this change together.
     */
    fun waitSeconds(lineIDs: List<String>): Double = synchronized(lock) {
        val now = clock()
        val wait = lineIDs.maxOfOrNull { lines[normal(it)]?.waitSeconds(now) ?: 0.0 } ?: 0.0
        // None of them could be asked about: not again at once.
        if (wait > 0.0) wait.coerceAtLeast(1.0) else ASK_EVERY_SECONDS
    }

    /** The routes already known for a line, without asking. */
    fun knownRoutes(lineID: String): List<TfLBuses.Route> {
        val id = normal(lineID)
        return synchronized(lock) { DIRECTIONS.flatMap { routeAnswers[RouteKey(id, it)]?.routes.orEmpty() } }.distinct()
    }

    inner class Reader internal constructor() : AutoCloseable {
        private var closed = false

        /** The latest times for [lineIDs], asking TfL in one request for the ones that are due. */
        suspend fun times(lineIDs: List<String>, appKey: String?): Times {
            val wanted = lineIDs.map(::normal).distinct()
            var asked = false
            var refused = false
            val flights = synchronized(lock) {
                if (closed) return Times(emptyMap(), null, ASK_EVERY_SECONDS)
                val now = clock()
                val due = wanted.filter { it !in lineFlights && lines.getOrPut(it, ::Line).waitSeconds(now) <= 0.0 }
                if (due.isNotEmpty()) {
                    if (budget.take(appKey, now)) { ask(due, appKey, now); asked = true } else refused = true
                }
                board(wanted.mapNotNull { lineFlights[it] })
            }
            await(flights)
            return synchronized(lock) {
                val now = clock()
                Times(
                    answers = wanted.mapNotNull { id ->
                        lines[id]?.answer?.takeIf { (now since it.at) <= BusSnapshot.FRESH_SECONDS }?.let { id to it }
                    }.toMap(),
                    problem = if (refused) Problem.rateLimited else wanted.firstNotNullOfOrNull { lines[it]?.problem },
                    nextInSeconds = if (asked || refused) ASK_EVERY_SECONDS
                    else wanted.maxOfOrNull { lines[it]?.waitSeconds(now) ?: 0.0 }?.coerceAtLeast(1.0) ?: ASK_EVERY_SECONDS,
                )
            }
        }

        /** A line's routes, asking TfL for the [directions] that aren't known yet. */
        suspend fun routes(lineID: String, appKey: String?, directions: List<String> = DIRECTIONS): Routes {
            val keys = directions.map { RouteKey(normal(lineID), it.lowercase()) }.distinct()
            var refused = false
            val flights = synchronized(lock) {
                if (closed) return Routes(emptyList(), Problem.unreachable)
                val now = clock()
                board(keys.filter { routeAnswers[it]?.holds(now) != true }.mapNotNull { key ->
                    routeFlights[key]
                        ?: if (budget.take(appKey, now)) askRoute(key, appKey) else { refused = true; null }
                })
            }
            await(flights)
            val problem = synchronized(lock) { keys.firstNotNullOfOrNull { routeAnswers[it]?.problem } }
            return Routes(knownRoutes(lineID), if (refused) Problem.rateLimited else problem)
        }

        /** Stops listening. Requests only this reader was waiting for are dropped. */
        override fun close() = synchronized(lock) {
            closed = true
            (lineFlights.values + routeFlights.values).toSet().forEach { leave(it) }
        }

        private fun board(flights: List<Flight>): List<Flight> = flights.distinct().onEach { it.waiting += this }

        private suspend fun await(flights: List<Flight>) {
            try {
                flights.forEach { it.job.start() }
                flights.forEach { it.job.join() }
            } finally {
                synchronized(lock) { flights.forEach(::leave) }
            }
        }

        private fun leave(flight: Flight) {
            if (flight.waiting.remove(this) && flight.waiting.isEmpty() && !flight.job.isCompleted) {
                flight.abandon(flight)
                flight.job.cancel()
            }
        }
    }

    private fun ask(lineIDs: List<String>, appKey: String?, now: Instant) {
        val flight = Flight { flight ->
            for (id in lineIDs) if (lineFlights.remove(id, flight)) lines[id]?.askedAt = null
        }
        for (id in lineIDs) {
            lines.getOrPut(id, ::Line).askedAt = now
            lineFlights[id] = flight
        }
        flight.job = scope.launch(start = CoroutineStart.LAZY) {
            val reply = request { TfLBuses.parseArrivals(http.data(TfLBuses.arrivalsRequest(lineIDs, appKey))) }
            if (reply is Reply.Refused && lineIDs.size > 1) {
                // One line TfL doesn't know spoils the answer for all of them.
                for (id in lineIDs) {
                    val alone = if (budget.take(appKey, clock())) {
                        request { TfLBuses.parseArrivals(http.data(TfLBuses.arrivalsRequest(id, appKey))) }
                    } else Reply.Failed(Problem.rateLimited)
                    land(listOf(id), alone, flight)
                }
            } else land(lineIDs, reply, flight)
        }
    }

    private fun land(lineIDs: List<String>, reply: Reply<List<TfLBuses.Prediction>>, flight: Flight) = synchronized(lock) {
        val at = clock()
        for (id in lineIDs) {
            // Dropped by everyone who wanted it: a newer request may have answered by now.
            if (!lineFlights.remove(id, flight)) continue
            val line = lines.getOrPut(id, ::Line)
            when (reply) {
                is Reply.Got -> {
                    val fresh = if (lineIDs.size == 1) reply.value else reply.value.filter { it.lineID == id }
                    val before = line.answer
                    line.answer = Answer(fresh, before?.let { TfLBuses.passed(it.predictions + it.passed, fresh, at) }.orEmpty(), at)
                    line.problem = null
                }
                // It doesn't know the line, so nothing runs on it.
                Reply.Refused -> {
                    line.answer = Answer(emptyList(), emptyList(), at)
                    line.problem = null
                }
                is Reply.Failed -> line.problem = reply.problem
            }
        }
    }

    private fun askRoute(key: RouteKey, appKey: String?): Flight {
        val flight = Flight { routeFlights.remove(key, it) }
        routeFlights[key] = flight
        flight.job = scope.launch(start = CoroutineStart.LAZY) {
            val reply = request { TfLBuses.parseRoutes(http.data(TfLBuses.routeRequest(key.lineID, key.direction, appKey))) }
            synchronized(lock) {
                if (routeFlights.remove(key, flight)) {
                    routeAnswers[key] = RouteAnswer(
                        routes = (reply as? Reply.Got)?.value.orEmpty(),
                        problem = (reply as? Reply.Failed)?.problem,
                        at = clock(),
                    )
                }
            }
        }
        return flight
    }

    private suspend fun <T> request(ask: suspend () -> T): Reply<T> = try {
        Reply.Got(ask())
    } catch (e: CancellationException) {
        throw e
    } catch (e: ProviderError.Http) {
        when (e.code) {
            429 -> Reply.Failed(Problem.rateLimited)
            in 400..499 -> Reply.Refused
            else -> Reply.Failed(Problem.unreachable)
        }
    } catch (_: Exception) {
        Reply.Failed(Problem.unreachable)
    }

    private fun normal(lineID: String): String = TfLBuses.lineID(lineID) ?: lineID.lowercase()

    companion object {
        /** TfL works its times out anew every half minute, so asking sooner says nothing new. */
        const val ASK_EVERY_SECONDS = 30.0

        /** A route that couldn't be fetched is asked for again on the next round. */
        const val RETRY_ROUTE_SECONDS = 25.0

        /** TfL saying it has no such route is believed for this long. */
        const val NO_ROUTE_SECONDS = 600.0

        val DIRECTIONS = listOf("inbound", "outbound")
    }
}
