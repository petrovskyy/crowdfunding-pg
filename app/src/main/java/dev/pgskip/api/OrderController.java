package dev.pgskip.api;

import dev.pgskip.domain.Design;
import dev.pgskip.domain.Outcome;
import dev.pgskip.service.IdempotencyConflictException;
import dev.pgskip.service.IdempotencyService;
import dev.pgskip.service.IdempotencyService.ClaimResult;
import dev.pgskip.service.InsufficientInventoryException;
import dev.pgskip.service.OrderService;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import jakarta.validation.Valid;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

import javax.sql.DataSource;
import java.sql.Connection;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

@RestController
public class OrderController {

    private static final Logger log = LoggerFactory.getLogger(OrderController.class);

    private final Map<Design, OrderService> services;
    private final Design defaultDesign;
    private final IdempotencyService idem;
    private final MeterRegistry registry;
    private final DataSource ds;

    public OrderController(Map<Design, OrderService> services,
                           Design defaultDesign,
                           IdempotencyService idem,
                           MeterRegistry registry,
                           DataSource ds) {
        this.services = services;
        this.defaultDesign = defaultDesign;
        this.idem = idem;
        this.registry = registry;
        this.ds = ds;
    }

    @PostMapping(path = "/orders", consumes = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<?> createOrder(
            @RequestHeader(value = "Idempotency-Key", required = false) String idempotencyKey,
            @RequestHeader(value = "X-Design", required = false) String designHeader,
            @Valid @RequestBody OrderRequest req) {

        long startNanos = System.nanoTime();
        Design design = designHeader == null ? defaultDesign : Design.fromWire(designHeader);

        if (idempotencyKey == null || idempotencyKey.isBlank()) {
            return badRequest("missing_idempotency_key", "Idempotency-Key header required",
                    design, null, req, startNanos);
        }
        if (idempotencyKey.length() > 255) {
            return badRequest("invalid_idempotency_key", "key length must be 1..255",
                    design, idempotencyKey, req, startNanos);
        }
        if (req.shareCount() == null || req.shareCount() <= 0) {
            return badRequest("invalid_share_count", "share_count must be > 0",
                    design, idempotencyKey, req, startNanos);
        }

        byte[] reqHash = idem.hash(req);
        ClaimResult claim;
        try {
            claim = idem.claimOrReplay(idempotencyKey, reqHash);
        } catch (RuntimeException e) {
            return error(503, "db_unavailable", e.getMessage(), design, idempotencyKey, req, startNanos);
        }

        switch (claim) {
            case ClaimResult.Replay r -> {
                long elapsedMs = elapsedMs(startNanos);
                record(design, Outcome.REPLAYED, elapsedMs);
                logRequest(idempotencyKey, req, design, Outcome.REPLAYED, 200, elapsedMs);
                // Return 200 OK with the original payload (per contract).
                return ResponseEntity.status(HttpStatus.OK).body(r.response());
            }
            case ClaimResult.Conflict c -> {
                long elapsedMs = elapsedMs(startNanos);
                record(design, Outcome.CONFLICT, elapsedMs);
                logRequest(idempotencyKey, req, design, Outcome.CONFLICT, 409, elapsedMs);
                return ResponseEntity.status(HttpStatus.CONFLICT).body(
                        ErrorResponse.of("idempotency_conflict", c.message()));
            }
            case ClaimResult.InProgress ip -> {
                long elapsedMs = elapsedMs(startNanos);
                record(design, Outcome.CONFLICT, elapsedMs);
                logRequest(idempotencyKey, req, design, Outcome.CONFLICT, 409, elapsedMs);
                return ResponseEntity.status(HttpStatus.CONFLICT)
                        .header("Retry-After", "1")
                        .body(ErrorResponse.of("idempotency_in_progress", "request with same key in flight"));
            }
            case ClaimResult.Claimed claimed -> { /* fall through to reservation */ }
        }

        // We own the key. Run the reservation.
        var orderId = UUID.randomUUID();
        OrderService svc = services.get(design);
        if (svc == null) {
            idem.markFailed(idempotencyKey);
            return error(400, "invalid_design", "unknown design: " + design,
                    design, idempotencyKey, req, startNanos);
        }

        try {
            OrderResponse resp = svc.reserve(orderId, idempotencyKey, req, startNanos);
            long elapsedMs = resp.elapsedMs();
            record(design, Outcome.CREATED, elapsedMs);
            registry.counter("orders.shares_reserved_total", "design", design.wire())
                    .increment(resp.shareCountReserved());
            logRequest(idempotencyKey, req, design, Outcome.CREATED, 201, elapsedMs);
            return ResponseEntity.status(HttpStatus.CREATED).body(resp);
        } catch (InsufficientInventoryException e) {
            // Mark the idempotency row failed so retries don't replay an unrecorded outcome.
            idem.markFailed(idempotencyKey);
            long elapsedMs = elapsedMs(startNanos);
            record(design, Outcome.INSUFFICIENT, elapsedMs);
            logRequest(idempotencyKey, req, design, Outcome.INSUFFICIENT, 422, elapsedMs);
            return ResponseEntity.status(HttpStatus.UNPROCESSABLE_ENTITY)
                    .body(ErrorResponse.insufficient(e.available()));
        } catch (IdempotencyConflictException e) {
            long elapsedMs = elapsedMs(startNanos);
            record(design, Outcome.CONFLICT, elapsedMs);
            logRequest(idempotencyKey, req, design, Outcome.CONFLICT, 409, elapsedMs);
            return ResponseEntity.status(HttpStatus.CONFLICT)
                    .body(ErrorResponse.of("idempotency_conflict", e.getMessage()));
        } catch (RuntimeException e) {
            idem.markFailed(idempotencyKey);
            long elapsedMs = elapsedMs(startNanos);
            record(design, Outcome.ERROR, elapsedMs);
            log.warn("reservation_error key={} design={} err={}", idempotencyKey, design.wire(), e.toString());
            logRequest(idempotencyKey, req, design, Outcome.ERROR, 500, elapsedMs);
            return ResponseEntity.status(HttpStatus.INTERNAL_SERVER_ERROR)
                    .body(ErrorResponse.of("internal_error", "reservation failed"));
        }
    }

    @GetMapping("/healthz")
    public ResponseEntity<Map<String, String>> healthz() {
        return ResponseEntity.ok(Map.of("status", "ok"));
    }

    @GetMapping("/readyz")
    public ResponseEntity<Map<String, String>> readyz() {
        try (Connection c = ds.getConnection()) {
            // Connection-acquire timeout is Hikari's connectionTimeout=5s; the SELECT 1
            // itself is bounded by socketTimeout=30s in driver, but we want a tight 1s
            // budget. setNetworkTimeout requires an executor; simplest: rely on the small
            // fast path. JdbcTemplate gives us a clean queryForObject.
            new JdbcTemplate(ds).queryForObject("SELECT 1", Integer.class);
            return ResponseEntity.ok(Map.of("status", "ready"));
        } catch (Exception e) {
            return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE)
                    .body(Map.of("status", "not_ready", "error", e.getClass().getSimpleName()));
        }
    }

    // ---- helpers ----

    private void record(Design d, Outcome o, long elapsedMs) {
        Timer.builder("orders.duration")
                .tag("design", d.wire())
                .tag("outcome", o.wire())
                .publishPercentileHistogram()
                .register(registry)
                .record(elapsedMs, TimeUnit.MILLISECONDS);
    }

    private static long elapsedMs(long startNanos) {
        return (System.nanoTime() - startNanos) / 1_000_000L;
    }

    private ResponseEntity<ErrorResponse> badRequest(String code, String msg, Design design,
                                                     String key, OrderRequest req, long startNanos) {
        long elapsedMs = elapsedMs(startNanos);
        record(design, Outcome.ERROR, elapsedMs);
        logRequest(key, req, design, Outcome.ERROR, 400, elapsedMs);
        return ResponseEntity.status(HttpStatus.BAD_REQUEST).body(ErrorResponse.of(code, msg));
    }

    private ResponseEntity<ErrorResponse> error(int status, String code, String msg, Design design,
                                                String key, OrderRequest req, long startNanos) {
        long elapsedMs = elapsedMs(startNanos);
        record(design, Outcome.ERROR, elapsedMs);
        logRequest(key, req, design, Outcome.ERROR, status, elapsedMs);
        return ResponseEntity.status(status).body(ErrorResponse.of(code, msg));
    }

    private void logRequest(String key, OrderRequest req, Design design, Outcome outcome,
                            int httpStatus, long elapsedMs) {
        // Single structured log line per request — fields are emitted as JSON via logback
        // logstash encoder + MDC. We use SLF4J's key-value variant for stable field names.
        log.atInfo()
                .addKeyValue("idempotency_key", key)
                .addKeyValue("user_id", req == null ? null : req.userId())
                .addKeyValue("share_count", req == null ? null : req.shareCount())
                .addKeyValue("design", design.wire())
                .addKeyValue("outcome", outcome.wire())
                .addKeyValue("http_status", httpStatus)
                .addKeyValue("latency_ms", elapsedMs)
                .log("order_request");
    }
}
