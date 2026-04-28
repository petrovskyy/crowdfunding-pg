package dev.pgskip;

import com.fasterxml.jackson.databind.ObjectMapper;
import dev.pgskip.api.ErrorResponse;
import dev.pgskip.api.OrderRequest;
import dev.pgskip.api.OrderResponse;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestInstance;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.testcontainers.containers.PostgreSQLContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import javax.sql.DataSource;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Paths;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Statement;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

@Testcontainers
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@TestInstance(TestInstance.Lifecycle.PER_CLASS)
class OrderApiIT {

    @Container
    static final PostgreSQLContainer<?> PG = new PostgreSQLContainer<>("postgres:16")
            .withDatabaseName("pgskip")
            .withUsername("pgskip")
            .withPassword("pgskip");

    @DynamicPropertySource
    static void props(DynamicPropertyRegistry r) {
        if (!PG.isRunning()) PG.start();
        var migrations = Paths.get("..", "db", "migrations").toAbsolutePath().normalize();
        r.add("spring.flyway.locations", () -> "filesystem:" + migrations);
        r.add("pgskip.db.host", PG::getHost);
        r.add("pgskip.db.port", () -> PG.getMappedPort(5432));
        r.add("pgskip.db.name", PG::getDatabaseName);
        r.add("pgskip.db.user", PG::getUsername);
        r.add("pgskip.db.pass", PG::getPassword);
        r.add("pgskip.partition-count", () -> 8);
        r.add("pgskip.design", () -> "single");
    }

    @LocalServerPort int port;
    @Autowired DataSource ds;
    @Autowired ObjectMapper json;

    HttpClient http;

    @BeforeAll
    void clientSetup() {
        http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();
    }

    @BeforeEach
    void seed() throws Exception {
        try (Connection c = ds.getConnection(); Statement s = c.createStatement()) {
            s.execute("TRUNCATE TABLE allocations RESTART IDENTITY");
            s.execute("TRUNCATE TABLE share_partitions");
            s.execute("TRUNCATE TABLE shares RESTART IDENTITY");
            s.execute("TRUNCATE TABLE idempotency_keys");

            // Design 1: 10,000 issued shares.
            try (PreparedStatement ps = c.prepareStatement(
                    "INSERT INTO shares (state) SELECT 0 FROM generate_series(1, 10000)")) {
                ps.execute();
            }
            // Design 2: 8 partitions × 1250 shares = 10,000 capacity.
            try (PreparedStatement ps = c.prepareStatement(
                    "INSERT INTO share_partitions (partition_id, capacity, available) " +
                    "SELECT g, 1250, 1250 FROM generate_series(0, 7) g")) {
                ps.execute();
            }
        }
    }

    @ParameterizedTest
    @ValueSource(strings = {"single", "partitioned"})
    void happyPath(String design) throws Exception {
        var req = new OrderRequest(UUID.randomUUID(), 100);
        var resp = post(design, UUID.randomUUID().toString(), req);
        assertEquals(201, resp.statusCode(), resp.body());
        var body = json.readValue(resp.body(), OrderResponse.class);
        assertEquals(100, body.shareCountReserved());
        assertEquals(100, body.shareCountRequested());
        assertEquals(design, body.design());
        assertNotNull(body.orderId());
        reconcile();
    }

    @ParameterizedTest
    @ValueSource(strings = {"single", "partitioned"})
    void idempotentReplay(String design) throws Exception {
        var key = UUID.randomUUID().toString();
        var req = new OrderRequest(UUID.randomUUID(), 50);

        var first = post(design, key, req);
        assertEquals(201, first.statusCode(), first.body());
        var firstBody = json.readValue(first.body(), OrderResponse.class);

        var second = post(design, key, req);
        assertEquals(200, second.statusCode(),
                "second call with same key+body must be 200 OK replay; body=" + second.body());
        var secondBody = json.readValue(second.body(), OrderResponse.class);
        assertEquals(firstBody.orderId(), secondBody.orderId(),
                "replay must return identical order_id");
        assertEquals(firstBody.shareCountReserved(), secondBody.shareCountReserved());
        reconcile();
    }

    @ParameterizedTest
    @ValueSource(strings = {"single", "partitioned"})
    void idempotencyConflict(String design) throws Exception {
        var key = UUID.randomUUID().toString();
        var first = post(design, key, new OrderRequest(UUID.randomUUID(), 25));
        assertEquals(201, first.statusCode(), first.body());

        var second = post(design, key, new OrderRequest(UUID.randomUUID(), 50));
        assertEquals(409, second.statusCode(), "same key + different body must be 409; body=" + second.body());
        var err = json.readValue(second.body(), ErrorResponse.class);
        assertEquals("idempotency_conflict", err.error());
        reconcile();
    }

    @ParameterizedTest
    @ValueSource(strings = {"single", "partitioned"})
    void insufficient(String design) throws Exception {
        // Inventory is 10,000 across both designs in the seed. Request 10,001 — must 422.
        var resp = post(design, UUID.randomUUID().toString(),
                new OrderRequest(UUID.randomUUID(), 10_001));
        assertEquals(422, resp.statusCode(), resp.body());
        var err = json.readValue(resp.body(), ErrorResponse.class);
        assertEquals("insufficient_inventory", err.error());
        assertNotNull(err.available());
        reconcile();
    }

    @ParameterizedTest
    @ValueSource(strings = {"single", "partitioned"})
    void concurrentReserve(String design) throws Exception {
        // 10 threads each try to reserve the entire 10k inventory. Exactly one succeeds.
        int threads = 10;
        ExecutorService pool = Executors.newFixedThreadPool(threads);
        try {
            List<CompletableFuture<HttpResponse<String>>> futures = new ArrayList<>();
            for (int i = 0; i < threads; i++) {
                futures.add(CompletableFuture.supplyAsync(() -> {
                    try {
                        return post(design, UUID.randomUUID().toString(),
                                new OrderRequest(UUID.randomUUID(), 10_000));
                    } catch (Exception e) {
                        throw new RuntimeException(e);
                    }
                }, pool));
            }

            AtomicInteger created = new AtomicInteger();
            AtomicInteger insufficient = new AtomicInteger();
            for (var f : futures) {
                int code;
                try {
                    code = f.get().statusCode();
                } catch (ExecutionException ee) {
                    throw new RuntimeException(ee);
                }
                switch (code) {
                    case 201 -> created.incrementAndGet();
                    case 422 -> insufficient.incrementAndGet();
                    default -> throw new AssertionError("unexpected status: " + code);
                }
            }
            assertEquals(1, created.get(), "exactly one reservation must succeed");
            assertEquals(threads - 1, insufficient.get(),
                    "all other reservations must return 422 (no double-reserve)");
            reconcile();
        } finally {
            pool.shutdownNow();
        }
    }

    @Test
    void healthAndReady() throws Exception {
        var health = http.send(HttpRequest.newBuilder(URI.create(url("/healthz"))).GET().build(),
                HttpResponse.BodyHandlers.ofString());
        assertEquals(200, health.statusCode());
        var ready = http.send(HttpRequest.newBuilder(URI.create(url("/readyz"))).GET().build(),
                HttpResponse.BodyHandlers.ofString());
        assertEquals(200, ready.statusCode());
    }

    @Test
    void prometheusEndpointExposed() throws Exception {
        var resp = http.send(HttpRequest.newBuilder(URI.create(url("/actuator/prometheus"))).GET().build(),
                HttpResponse.BodyHandlers.ofString());
        assertEquals(200, resp.statusCode());
        assertTrue(resp.body().contains("hikaricp"), "should expose hikaricp gauges");
    }

    // ---- helpers ----

    private HttpResponse<String> post(String design, String key, OrderRequest body) throws Exception {
        var req = HttpRequest.newBuilder(URI.create(url("/orders")))
                .header("Content-Type", "application/json")
                .header("Idempotency-Key", key)
                .header("X-Design", design)
                .POST(HttpRequest.BodyPublishers.ofString(json.writeValueAsString(body)))
                .timeout(Duration.ofSeconds(15))
                .build();
        return http.send(req, HttpResponse.BodyHandlers.ofString());
    }

    private String url(String path) { return "http://localhost:" + port + path; }

    private void reconcile() throws Exception {
        try (Connection c = ds.getConnection(); Statement s = c.createStatement()) {
            try (ResultSet rs = s.executeQuery("SELECT count(*) FROM shares WHERE state = 1")) {
                rs.next();
                long reserved1 = rs.getLong(1);
                assertTrue(reserved1 <= 10_000, "Design 1 reserved exceeds inventory: " + reserved1);
            }
            try (ResultSet rs = s.executeQuery(
                    "SELECT COALESCE(SUM(capacity - available), 0) FROM share_partitions")) {
                rs.next();
                long reserved2 = rs.getLong(1);
                assertTrue(reserved2 <= 10_000, "Design 2 reserved exceeds inventory: " + reserved2);
            }
            try (ResultSet rs = s.executeQuery(
                    "SELECT COALESCE(SUM(\"count\"), 0) FROM allocations")) {
                rs.next();
                long allocSum = rs.getLong(1);
                assertTrue(allocSum <= 10_000, "allocations sum exceeds inventory: " + allocSum);
            }
        }
    }
}
