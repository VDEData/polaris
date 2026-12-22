package polaris.engine

import java.net.SocketTimeoutException
import java.net.UnknownHostException

/**
 * Why a source gave no routes. The page says different things for a phone with no signal, a
 * planner that can't be reached and a trip nobody serves. Ported from Polaris/Engine/SearchModel.swift.
 */
sealed interface SourceFailure {
    val words: String

    /** The phone has no way out. */
    data object Offline : SourceFailure { override val words get() = "Offline" }
    /** It answered: it has no routes for this trip. */
    data object NoRoutes : SourceFailure { override val words get() = "No routes" }
    /** Asked, with no usable answer, and why: "Timed out", "Key rejected". */
    data class Unreachable(val why: String) : SourceFailure { override val words get() = why }

    companion object {
        const val NO_ANSWER = "Didn't answer"

        fun of(error: Throwable): SourceFailure = when {
            error == ProviderError.NoRoutes -> NoRoutes
            error is ProviderError -> Unreachable(error.errorDescription)
            meansOffline(error) -> Offline
            error is SocketTimeoutException -> Unreachable("Timed out")
            error is java.io.InterruptedIOException && error.message == "timeout" -> Unreachable("Timed out")
            else -> Unreachable(NO_ANSWER)
        }

        /** The failure that reads [words], for a kept copy of a search, which holds only them. */
        fun reading(words: String): SourceFailure = when (words) {
            Offline.words -> Offline
            NoRoutes.words -> NoRoutes
            else -> Unreachable(words)
        }

        /**
         * The phone couldn't get out at all, rather than the other end not answering: the name
         * lookup fails, the connect finds no network (ENETUNREACH, no route to host), or the
         * network went away under a request. A server refusing the connection is not offline.
         */
        private fun meansOffline(error: Throwable): Boolean = generateSequence(error) { it.cause }.take(5).any { e ->
            val said = e.message ?: ""
            e is UnknownHostException || e is java.net.NoRouteToHostException ||
                (e is java.net.ConnectException && ("ENETUNREACH" in said || "Network is unreachable" in said)) ||
                (e is java.net.SocketException && "caused connection abort" in said)
        }
    }
}
