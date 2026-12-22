package polaris.engine

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.time.Clock
import java.time.Instant
import java.util.UUID

// Ported from Polaris/Engine/SearchModel.swift.

sealed interface ProviderStatus {
    data object Loading : ProviderStatus
    data class Done(val count: Int) : ProviderStatus
    data class Failed(val why: SourceFailure) : ProviderStatus {
        /** From its words alone, as a kept copy of a search has them. */
        constructor(reason: String) : this(SourceFailure.reading(reason))
        val reason: String get() = why.words
    }
    data class Off(val reason: String) : ProviderStatus
}

data class SearchState(
    val query: JourneyQuery? = null,
    val statuses: Map<ProviderID, ProviderStatus> = emptyMap(),
    /** Every source's journeys, merged; the screen ranks them by the chosen order. */
    val journeys: List<Journey> = emptyList(),
    /** TfL's reports on the network, checked against every source's journeys. */
    val network: NetworkStatus? = null,
    /** TfL's status is still on its way: the search isn't over until it's in (or has failed). */
    val checkingNetwork: Boolean = false,
) {
    val isSearching: Boolean get() = checkingNetwork || statuses.values.any { it == ProviderStatus.Loading }
}

/** Which Android app is asking, for a Google key restricted to it. Neither value is a secret. */
data class AppIdentity(val packageName: String = "", val certificateSha1: String? = null) {
    companion object {
        /**
         * The form Google's `X-Android-Cert` header takes: the SHA-1 of the signing certificate
         * (its DER bytes) as hexadecimal, upper case, with no colons.
         */
        fun fingerprint(certificate: ByteArray): String =
            java.security.MessageDigest.getInstance("SHA-1").digest(certificate).joinToString("") { "%02X".format(it) }
    }
}

/**
 * One search across every enabled source. Results merge in as each source
 * answers, so the fast ones show while the slow ones are still working.
 *
 * Request budget per search: Google 5, 1 or 0 by `GoogleAllowance` (counted before sending),
 * TfL 1 (3 when deep), Transitous exactly 1, and TfL's network status 2 unless any search fetched
 * it in the last 3 minutes (`NetworkStatusCache.shared`), skipped when TfL is off.
 *
 * Starting a search cancels the one before, as on iOS, and nothing the earlier one gets back
 * afterwards reaches the state.
 */
class SearchModel(
    private val http: HTTP,
    private val usage: GoogleUsage,
    private val networkCache: NetworkStatusCache = NetworkStatusCache.shared,
    private val clock: Clock = Clock.systemUTC(),
    private val app: AppIdentity = AppIdentity(),
    /** How long a source's later answers gather before the list changes for them. */
    private val settlingMillis: Long = 500,
    /** Who a search asks, given Google's key and how many requests it may have, and TfL's key: a test's own sources stand in for the networks. */
    private val planners: (googleKey: String?, googleRequests: Int, tflKey: String?) -> List<JourneyProvider> = { googleKey, googleRequests, tflKey ->
        listOf(GoogleRoutesProvider(http, googleKey, app.packageName, app.certificateSha1, googleRequests), TfLProvider(http, tflKey), TransitousProvider(http))
    },
) {
    private val _state = MutableStateFlow(SearchState())
    val state: StateFlow<SearchState> = _state.asStateFlow()

    // Guarded by `this`: the search that may still write, and what it has found.
    private var generation = 0
    private var running: Job? = null
    private var found: List<Journey> = emptyList()
    /** The list is about to change for answers already in `found` ([publishSoon]). */
    private var gathering: Job? = null

    /** Runs to completion, or returns early when another search starts; cancel the caller to drop it. */
    suspend fun search(query: JourneyQuery, settings: AppSettings) {
        val caller = currentCoroutineContext()[Job]
        try {
            // The search runs in a job of its own, so a newer search cancels just this one and
            // whoever called it carries on.
            coroutineScope { run(query, settings, coroutineContext[Job]!!) }
        } catch (e: CancellationException) {
            // Replaced by a newer search: return quietly. A cancelled caller is passed on.
            if (caller?.isActive == false) throw e
        }
    }

    private suspend fun run(query: JourneyQuery, settings: AppSettings, own: Job) {
        val mine = synchronized(this) {
            running?.cancel()
            running = own
            found = emptyList()
            gathering = null
            ++generation
        }

        // Google within its free monthly allowance: every deep-search way under 700 this month,
        // one under 900, none past that. Planned and counted in one step.
        val now = clock.instant()
        // Each key read once: the plan, the count, the status and the request all follow one read.
        val keys = settings.readKeys()
        val googleKey = (keys.google as? AppSettings.Key.Use)?.value
        val tflKey = (keys.tfl as? AppSettings.Key.Use)?.value
        val google = googlePlan(settings.isEnabled(ProviderID.google), googleKey != null, settings.deepSearch, usage.allowance, now)
        val googleRequests = if (google is GooglePlan.Ask) usage.reserve(settings.deepSearch, GoogleRoutesProvider.variants.size, now) else 0
        val providers = planners(googleKey, googleRequests, tflKey)
        // A key that is saved but can't be read right now: that source waits this search out rather
        // than going without the key or with another one (AppSettings never hands over the build's).
        val tflUnreadable = keys.tfl == AppSettings.Key.Unreadable
        val googleUnreadable = keys.google == AppSettings.Key.Unreadable
        val statuses = mutableMapOf<ProviderID, ProviderStatus>()
        for (provider in providers) {
            statuses[provider.id] = when {
                !settings.isEnabled(provider.id) -> ProviderStatus.Off("Turned off")
                provider.id == ProviderID.tfl && tflUnreadable -> ProviderStatus.Off(UNREADABLE_KEY)
                provider.id == ProviderID.google && googleUnreadable -> ProviderStatus.Off(UNREADABLE_KEY)
                provider.id == ProviderID.google && (google is GooglePlan.Off || googleRequests == 0) ->
                    ProviderStatus.Off((google as? GooglePlan.Off)?.reason ?: "Free allowance used this month")
                else -> ProviderStatus.Loading
            }
        }
        // MapKit's transit estimate has no Android counterpart yet.
        statuses[ProviderID.apple] = ProviderStatus.Off("Not on Android")
        // TfL's status is TfL's too: skipped with TfL, or while its saved key can't be read.
        val checksNetwork = settings.isEnabled(ProviderID.tfl) && !tflUnreadable
        write(mine) { SearchState(query = query, statuses = statuses.toMap(), checkingNetwork = checksNetwork) }

        val deep = settings.deepSearch
        val active = providers.filter { statuses[it.id] == ProviderStatus.Loading }
        coroutineScope {
            for (provider in active) {
                // Reading the answers and folding them together is work enough to drop frames.
                launch(http.reading) {
                    val result = try {
                        Result.success(provider.journeys(query, deep) { receive(mine, it, this@coroutineScope) })
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Result.failure(e)
                    }
                    finish(mine, result, provider.id)
                }
            }
            if (checksNetwork) {
                launch(http.reading) {
                    // Without it the routes still show, just unchecked.
                    val status = networkCache.status(http, tflKey)
                    write(mine) { state -> publish(state.copy(network = status, checkingNetwork = false)) }
                }
            }
        }
    }

    /**
     * Some of a source's journeys, while it may still have more coming: its status stays "loading"
     * until the last. The first routes show at once; later ones a moment after, together, so the
     * list isn't reordered for every one.
     */
    private fun receive(mine: Int, new: List<Journey>, search: CoroutineScope) = write(mine) { state ->
        found = found + new
        if (state.journeys.isEmpty()) publish(state) else state.also { publishSoon(mine, search) }
    }

    /** A source has said all it will. */
    private fun finish(mine: Int, result: Result<List<Journey>>, provider: ProviderID) = write(mine) { state ->
        result.fold(
            onSuccess = { all -> publish(state).let { it.copy(statuses = it.statuses + (provider to ProviderStatus.Done(all.size))) } },
            onFailure = { error -> state.copy(statuses = state.statuses + (provider to ProviderStatus.Failed(SourceFailure.of(error)))) },
        )
    }

    private fun publishSoon(mine: Int, search: CoroutineScope) {
        if (gathering != null) return
        gathering = search.launch(http.reading) {
            delay(settlingMillis)
            write(mine) { publish(it) }
        }
    }

    /** Changes the state only while `mine` is still the current search: a replaced one's answers are dropped. */
    private inline fun write(mine: Int, change: (SearchState) -> SearchState) = synchronized(this) {
        if (mine == generation) _state.value = change(_state.value)
    }

    private fun publish(state: SearchState): SearchState {
        gathering?.cancel()
        gathering = null
        val merged = keepingIDs(state.journeys, JourneyMerger.merge(found))
        return state.copy(journeys = merged.map { noticed(it, state.network, linesChecked = !state.checkingNetwork) })
    }

    sealed interface GooglePlan {
        data class Ask(val requests: Int) : GooglePlan
        data class Off(val reason: String) : GooglePlan
    }

    companion object {
        /** A source whose saved key can't be read right now (the phone not yet unlocked, the Keystore busy). */
        const val UNREADABLE_KEY = "Saved key can't be read yet"

        /**
         * The engine as the app uses it: the real network, the build's contact, the app's identity
         * for Google. Tests pass their own transport to the same factory.
         */
        fun create(
            settings: AppSettings,
            usage: GoogleUsage,
            appVersion: String,
            app: AppIdentity,
            transport: HttpTransport = OkHttpTransport(),
            networkCache: NetworkStatusCache = NetworkStatusCache.shared,
            clock: Clock = Clock.systemUTC(),
        ) = SearchModel(HTTP(transport, appVersion) { settings.contact }, usage, networkCache, clock, app)

        /** What a search asks Google: every deep-search way under 700 this month, one under 900, none past. */
        fun googlePlan(enabled: Boolean, hasKey: Boolean, deep: Boolean, allowance: GoogleAllowance, now: Instant): GooglePlan {
            if (!enabled) return GooglePlan.Off("Turned off")
            if (!hasKey) return GooglePlan.Off("Add a key in Settings")
            val requests = allowance.searchRequests(deep, GoogleRoutesProvider.variants.size, now)
            return if (requests > 0) GooglePlan.Ask(requests) else GooglePlan.Off("Free allowance used this month")
        }

        /** Why a source gave nothing, in its words ([SourceFailure]). */
        fun describe(error: Throwable): String = SourceFailure.of(error).words

        /** Rides TfL's network status says nothing about: what came with the journey is the only word there is. */
        private val outsideStatus = setOf(LegMode.bus, LegMode.coach, LegMode.ferry, LegMode.cableCar, LegMode.other)

        /**
         * The journey with what TfL says about it: the network's status, then what came with its own
         * rides, as information. That is the only word there is on a bus. For the Tube and trains the
         * status knows which stretch of a line is hit, so what the journey says of a whole line is
         * used only when the status was asked for and never came ([linesChecked], with no [network]).
         */
        fun noticed(journey: Journey, network: NetworkStatus?, linesChecked: Boolean): Journey {
            val fromStatus = network?.notices(journey) ?: emptyList()
            val said = fromStatus.map { it.title + it.detail }.toSet()
            val fromRides = journey.legs.flatMap { leg ->
                leg.reports.filter { !(it.isLine && leg.mode !in outsideStatus && (network != null || !linesChecked)) }
                    .map { ServiceNotice(it.title, it.detail, ServiceNotice.Severity.minor, ProviderID.tfl, leg.id) }
            }
            return journey.copy(notices = fromStatus + fromRides.filter { it.title + it.detail !in said })
        }

        /**
         * The journeys as merged now, each with the id its copy on screen already has: another
         * source's copy taking the lead of a route leaves its card where it is, rather than
         * swapping it for a new one.
         */
        fun keepingIDs(shown: List<Journey>, merged: List<Journey>): List<Journey> {
            if (shown.isEmpty()) return merged
            val left = shown.toMutableList()
            val ids = arrayOfNulls<String>(merged.size)
            // The same departure first, then one close enough to be merged with it.
            val matches = listOf<(Journey, Journey) -> Boolean>(
                { a, b -> a.firstBoarding == b.firstBoarding && a.routeSignature == b.routeSignature }, JourneyMerger::isSame,
            )
            for (match in matches) for (i in merged.indices) {
                if (ids[i] != null) continue
                val j = left.indexOfFirst { match(it, merged[i]) }
                if (j >= 0) ids[i] = left.removeAt(j).id
            }
            val used = ids.filterNotNull().toMutableSet()
            return merged.mapIndexed { i, journey ->
                // One not on screen keeps its own id, unless a card above has taken it over.
                val id = ids[i] ?: if (journey.id in used) UUID.randomUUID().toString() else journey.id
                used += id
                if (id == journey.id) journey else journey.copy(id = id)
            }
        }
    }
}
