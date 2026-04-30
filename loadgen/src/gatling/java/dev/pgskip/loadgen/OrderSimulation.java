package dev.pgskip.loadgen;

import io.gatling.javaapi.core.CoreDsl;
import io.gatling.javaapi.core.OpenInjectionStep;
import io.gatling.javaapi.core.ScenarioBuilder;
import io.gatling.javaapi.core.Simulation;
import io.gatling.javaapi.http.HttpDsl;
import io.gatling.javaapi.http.HttpProtocolBuilder;

import java.time.Duration;
import java.util.Iterator;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ThreadLocalRandom;
import java.util.stream.Stream;

/**
 * Order load simulation for the pg-skip study.
 *
 * Reads its configuration from environment variables (set by the run-test.sh
 * orchestrator and forwarded into the loadgen container by docker compose):
 *
 * <ul>
 *     <li>{@code BASE_URL}        — e.g. http://app:8080</li>
 *     <li>{@code TARGET_RPS}      — sustained req/s after warmup</li>
 *     <li>{@code WARMUP_SEC}      — warmup duration in seconds</li>
 *     <li>{@code DURATION_SEC}    — sustained-rate duration in seconds</li>
 *     <li>{@code AVG_K}           — average shares per order</li>
 *     <li>{@code K_DISTRIBUTION}  — "constant" or "exponential"
 *         <ul>
 *             <li>constant:    K = AVG_K every request.</li>
 *             <li>exponential: K = (int) (-ln(1 - U) * AVG_K), clamped to
 *                 [1, 10 × AVG_K].</li>
 *         </ul>
 *     </li>
 *     <li>{@code DESIGN}          — "single" or "partitioned" (sent as X-Design header)</li>
 * </ul>
 *
 * <p>Uses the Gatling <b>open injection model</b>: requests are issued at a
 * constant rate independent of the application's response latency. This is
 * the right choice for this study because we're measuring the database under
 * load — closed-model back-pressure would mask DB slowdowns.
 *
 * <p>422 responses are NOT failures — depleting inventory is a valid run
 * outcome. We bucket them under their own status group via {@code .check}.
 */
public class OrderSimulation extends Simulation {

    private static final String BASE_URL = envOr("BASE_URL", "http://app:8080");
    private static final int TARGET_RPS = envInt("TARGET_RPS", 100);
    private static final int WARMUP_SEC = envInt("WARMUP_SEC", 10);
    private static final int DURATION_SEC = envInt("DURATION_SEC", 60);
    private static final int AVG_K = envInt("AVG_K", 10);
    private static final String K_DISTRIBUTION = envOr("K_DISTRIBUTION", "constant");
    private static final String DESIGN = envOr("DESIGN", "single");

    private final HttpProtocolBuilder httpProtocol = HttpDsl.http
            .baseUrl(BASE_URL)
            .acceptHeader("application/json")
            .contentTypeHeader("application/json")
            .userAgentHeader("pgskip-gatling/0.1")
            // Pool TCP connections across virtual users instead of one-shot
            // per VU. Without this, Gatling's open-injection model opens a
            // fresh socket per request — at 1k+ rps the SYN/ACK + TIME_WAIT
            // cycle starves the pod's ephemeral port budget and many
            // requests fail client-side. Connection sharing is the standard
            // pattern for sustained high-rps load tests.
            .shareConnections()
            // Default cap for shareConnections is 6 per host (HTTP/1.1 RFC
            // recommendation). At 4k rps with ~30 ms server-side latency,
            // 6 connections × 16 req/s/conn ≈ 96 rps — the rest of the
            // load queues client-side, masquerading as app slowness.
            // 500 is generous: enough for ~10k+ rps with sub-100ms server
            // latency before the cap matters.
            .maxConnectionsPerHost(500);

    /** Feeder yielding one fresh idempotency key and request body per request. */
    private final Iterator<Map<String, Object>> feeder = Stream
            .<Map<String, Object>>generate(() -> {
                String idemKey = UUID.randomUUID().toString();
                String userId = UUID.randomUUID().toString();
                int k = drawK();
                String body = "{\"user_id\":\"" + userId
                        + "\",\"share_count\":" + k + "}";
                return Map.of(
                        "idemKey", idemKey,
                        "body", body
                );
            })
            .iterator();

    private final ScenarioBuilder scn = CoreDsl.scenario("reserve")
            .feed(feeder)
            .exec(HttpDsl.http("POST /orders")
                    .post("/orders")
                    .header("Idempotency-Key", "#{idemKey}")
                    .header("X-Design", DESIGN)
                    .body(CoreDsl.StringBody("#{body}"))
                    .check(HttpDsl.status().in(200, 201, 409, 422, 503)));

    public OrderSimulation() {
        OpenInjectionStep warmup = CoreDsl.constantUsersPerSec(TARGET_RPS)
                .during(Duration.ofSeconds(WARMUP_SEC));
        OpenInjectionStep sustained = CoreDsl.constantUsersPerSec(TARGET_RPS)
                .during(Duration.ofSeconds(DURATION_SEC));

        setUp(scn.injectOpen(warmup, sustained).protocols(httpProtocol))
                // Don't fail the build on 422 / 409 — those are valid outcomes under
                // depletion or idempotent replay races. We DO fail on outright errors
                // (5xx beyond 503, connection failures) implicitly because the .check
                // above won't accept them. Assertions are intentionally absent — at
                // ceiling-finding rps the achieved-vs-target ratio IS the signal we're
                // measuring; failing the simulation on it would mask the result.
                ;
    }

    private static int drawK() {
        if ("exponential".equalsIgnoreCase(K_DISTRIBUTION)) {
            double u = ThreadLocalRandom.current().nextDouble();
            // Avoid log(0).
            if (u >= 1.0) u = 0.999_999;
            int k = (int) Math.round(-Math.log(1 - u) * AVG_K);
            if (k < 1) k = 1;
            int max = 10 * AVG_K;
            if (k > max) k = max;
            return k;
        }
        return AVG_K;
    }

    private static String envOr(String key, String fallback) {
        String v = System.getenv(key);
        return (v == null || v.isBlank()) ? fallback : v;
    }

    private static int envInt(String key, int fallback) {
        String v = System.getenv(key);
        if (v == null || v.isBlank()) return fallback;
        try {
            return Integer.parseInt(v.trim());
        } catch (NumberFormatException e) {
            return fallback;
        }
    }
}
