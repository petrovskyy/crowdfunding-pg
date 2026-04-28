package dev.pgskip.service;

import dev.pgskip.api.OrderRequest;
import dev.pgskip.api.OrderResponse;
import dev.pgskip.domain.Design;
import org.springframework.stereotype.Service;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.UUID;

@Service
public class SingleTableOrderService implements OrderService {

    private final DataSource ds;
    private final IdempotencyService idem;

    public SingleTableOrderService(DataSource ds, IdempotencyService idem) {
        this.ds = ds;
        this.idem = idem;
    }

    @Override
    public OrderResponse reserve(UUID orderId, String idempotencyKey, OrderRequest req, long startNanos) {
        int k = req.shareCount();

        try (Connection c = ds.getConnection()) {
            c.setAutoCommit(false);
            try {
                // SELECT ... FOR UPDATE SKIP LOCKED LIMIT K
                long[] ids = new long[k];
                int got = 0;
                try (PreparedStatement ps = c.prepareStatement(
                        "SELECT id FROM shares WHERE state = 0 ORDER BY id FOR UPDATE SKIP LOCKED LIMIT ?")) {
                    ps.setInt(1, k);
                    try (ResultSet rs = ps.executeQuery()) {
                        while (rs.next() && got < k) {
                            ids[got++] = rs.getLong(1);
                        }
                    }
                }

                if (got < k) {
                    c.rollback();
                    long available = readAvailable(c);
                    throw new InsufficientInventoryException(available);
                }

                // Single UPDATE using id = ANY(?) with a Long[] — never N statements.
                Long[] boxed = new Long[k];
                for (int i = 0; i < k; i++) boxed[i] = ids[i];
                var sqlArr = c.createArrayOf("bigint", boxed);
                try (PreparedStatement ps = c.prepareStatement(
                        "UPDATE shares SET state = 1, user_id = ? WHERE id = ANY(?)")) {
                    ps.setLong(1, userIdToLong(req.userId()));
                    ps.setArray(2, sqlArr);
                    int updated = ps.executeUpdate();
                    if (updated != k) {
                        // Should be impossible — we hold row locks on all k ids.
                        throw new SQLException("expected " + k + " updates, got " + updated);
                    }
                }

                long elapsedMs = (System.nanoTime() - startNanos) / 1_000_000L;
                var resp = new OrderResponse(orderId, req.userId(), k, k, Design.SINGLE.wire(), elapsedMs);

                idem.complete(c, idempotencyKey, resp);
                c.commit();
                return resp;
            } catch (RuntimeException | SQLException e) {
                try { c.rollback(); } catch (SQLException ignore) { }
                throw e instanceof RuntimeException re ? re : new RuntimeException(e);
            } finally {
                c.setAutoCommit(true);
            }
        } catch (SQLException e) {
            throw new RuntimeException("reservation failed", e);
        }
    }

    private long readAvailable(Connection c) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement(
                "SELECT count(*) FROM shares WHERE state = 0")) {
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
                return rs.getLong(1);
            }
        }
    }

    /**
     * shares.user_id is bigint per V1 schema; the API accepts UUID. We collapse the UUID into
     * its low 64 bits — the column is opaque (spec §1.1), and the load harness will treat it as
     * such. Collisions are not a correctness concern for this study.
     */
    private static long userIdToLong(UUID u) {
        return u.getLeastSignificantBits();
    }
}
