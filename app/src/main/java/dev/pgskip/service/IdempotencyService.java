package dev.pgskip.service;

import com.fasterxml.jackson.databind.ObjectMapper;
import dev.pgskip.api.OrderRequest;
import dev.pgskip.api.OrderResponse;
import org.postgresql.util.PGobject;
import org.springframework.stereotype.Service;

import javax.sql.DataSource;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Types;
import java.util.Arrays;

/**
 * Implements the §2.2 claim-or-replay pattern.
 *
 * The hash covers user_id + share_count (the request body fields per the contract). Two requests
 * with the same Idempotency-Key but different bodies will compute different hashes and trigger
 * a 409 from the replay path.
 */
@Service
public class IdempotencyService {

    private final DataSource ds;
    private final ObjectMapper json;

    public IdempotencyService(DataSource ds, ObjectMapper json) {
        this.ds = ds;
        this.json = json;
    }

    public sealed interface ClaimResult {
        record Claimed() implements ClaimResult { }
        record Replay(OrderResponse response) implements ClaimResult { }
        record Conflict(String message) implements ClaimResult { }
        record InProgress() implements ClaimResult { }
    }

    public byte[] hash(OrderRequest req) {
        try {
            var md = MessageDigest.getInstance("SHA-256");
            md.update(req.userId().toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
            md.update((byte) 0);
            md.update(Integer.toString(req.shareCount()).getBytes(java.nio.charset.StandardCharsets.UTF_8));
            return md.digest();
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("SHA-256 unavailable", e);
        }
    }

    /**
     * Atomic claim. If we win the race we own the key; if not we either replay the prior
     * response, return a 409 conflict, or signal in-progress.
     */
    public ClaimResult claimOrReplay(String key, byte[] requestHash) {
        try (Connection c = ds.getConnection()) {
            // Spec §2.2: INSERT ... ON CONFLICT DO NOTHING RETURNING is the only race-free
            // "claim if not exists". RETURNING with DO NOTHING returns nothing on conflict.
            try (PreparedStatement ps = c.prepareStatement(
                    "INSERT INTO idempotency_keys (key, request_hash, status) VALUES (?, ?, 0) " +
                    "ON CONFLICT (key) DO NOTHING " +
                    "RETURNING key")) {
                ps.setString(1, key);
                ps.setBytes(2, requestHash);
                try (ResultSet rs = ps.executeQuery()) {
                    if (rs.next()) {
                        return new ClaimResult.Claimed();
                    }
                }
            }

            // Lost the race — read the existing row and decide.
            try (PreparedStatement ps = c.prepareStatement(
                    "SELECT status, request_hash, response_payload FROM idempotency_keys WHERE key = ?")) {
                ps.setString(1, key);
                try (ResultSet rs = ps.executeQuery()) {
                    if (!rs.next()) {
                        // Race window — original row deleted (e.g. retention) between the
                        // ON CONFLICT and the SELECT. Treat as in-progress; client retries.
                        return new ClaimResult.InProgress();
                    }
                    int status = rs.getInt("status");
                    byte[] storedHash = rs.getBytes("request_hash");
                    String payload = rs.getString("response_payload");

                    if (!Arrays.equals(storedHash, requestHash)) {
                        return new ClaimResult.Conflict("key already used with different payload");
                    }
                    if (status == 1 && payload != null) {
                        var resp = json.readValue(payload, OrderResponse.class);
                        return new ClaimResult.Replay(resp);
                    }
                    if (status == 0) {
                        return new ClaimResult.InProgress();
                    }
                    if (status == 2) {
                        // Failed terminally — spec §2.2 recommends treat-as-failed.
                        return new ClaimResult.Conflict("prior request failed");
                    }
                    return new ClaimResult.InProgress();
                }
            }
        } catch (Exception e) {
            throw new RuntimeException("idempotency claim failed", e);
        }
    }

    /**
     * Complete the idempotency record inside the caller's transaction. The AND status=0 guard
     * (spec §2.2) prevents a confused retry handler from overwriting a completed row.
     */
    public void complete(Connection txn, String key, OrderResponse response) throws SQLException {
        String payload;
        try {
            payload = json.writeValueAsString(response);
        } catch (Exception e) {
            throw new SQLException("failed to serialise response", e);
        }
        var jsonObj = new PGobject();
        jsonObj.setType("jsonb");
        jsonObj.setValue(payload);

        try (PreparedStatement ps = txn.prepareStatement(
                "UPDATE idempotency_keys " +
                "SET status = 1, response_payload = ?, order_id = ?, completed_at = clock_timestamp() " +
                "WHERE key = ? AND status = 0")) {
            ps.setObject(1, jsonObj);
            ps.setObject(2, response.orderId(), Types.OTHER);
            ps.setString(3, key);
            int n = ps.executeUpdate();
            if (n != 1) {
                throw new SQLException("idempotency complete affected " + n + " rows; expected 1");
            }
        }
    }

    /**
     * Mark an in-progress idempotency row as failed. Best-effort; runs in its own
     * transaction because the main work has already rolled back.
     */
    public void markFailed(String key) {
        try (Connection c = ds.getConnection();
             PreparedStatement ps = c.prepareStatement(
                 "UPDATE idempotency_keys SET status = 2, completed_at = clock_timestamp() " +
                 "WHERE key = ? AND status = 0")) {
            ps.setString(1, key);
            ps.executeUpdate();
        } catch (SQLException ignored) {
            // best-effort; surfaced via metrics in caller path
        }
    }

}
