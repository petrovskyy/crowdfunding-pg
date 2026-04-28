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

/**
 * Design 3 — single-row counter + orders ledger.
 *
 * One transaction per order:
 *   UPDATE offerings
 *      SET available_shares = available_shares - $k,
 *          reserved_shares  = reserved_shares  + $k
 *    WHERE id = 1 AND available_shares >= $k;
 *   -- if rows-affected = 0, abort with InsufficientInventory
 *   INSERT INTO orders (order_id, offering_id, user_id, quantity) VALUES (...);
 *   COMMIT;
 *
 * Concurrent decrements are serialised by the row lock acquired by the
 * UPDATE. The non-negative CHECK constraint on offerings.available_shares is
 * the safety net; the WHERE predicate is the fast path that avoids the
 * constraint-violation rollback. Cost per order is ~constant in K (one row
 * update, one row insert, idempotency rows).
 */
@Service
public class SingleCounterOrderService implements OrderService {

    /** Single-offering study: there's only one row in offerings (id=1). */
    private static final short OFFERING_ID = (short) 1;

    private final DataSource ds;
    private final IdempotencyService idem;

    public SingleCounterOrderService(DataSource ds, IdempotencyService idem) {
        this.ds = ds;
        this.idem = idem;
    }

    @Override
    public OrderResponse reserve(UUID orderId, String idempotencyKey, OrderRequest req, long startNanos) {
        int k = req.shareCount();
        long userIdLong = req.userId().getLeastSignificantBits();

        try (Connection c = ds.getConnection()) {
            c.setAutoCommit(false);
            try {
                // Atomic test-and-decrement with non-negative guard. If insufficient,
                // returns 0 rows-affected and we bail.
                try (PreparedStatement upd = c.prepareStatement(
                        "UPDATE offerings " +
                        "   SET available_shares = available_shares - ?, " +
                        "       reserved_shares  = reserved_shares  + ? " +
                        " WHERE id = ? AND available_shares >= ?")) {
                    upd.setInt(1, k);
                    upd.setInt(2, k);
                    upd.setShort(3, OFFERING_ID);
                    upd.setInt(4, k);
                    int updated = upd.executeUpdate();
                    if (updated == 0) {
                        c.rollback();
                        long avail = readAvailable(c);
                        throw new InsufficientInventoryException(avail);
                    }
                    if (updated != 1) {
                        // Should be impossible — id is the PK.
                        throw new SQLException("UPDATE offerings affected " + updated + " rows; expected 1");
                    }
                }

                // Persist the order row. Single insert; PK enforces no double-record on
                // any retry that gets past idempotency.
                try (PreparedStatement ins = c.prepareStatement(
                        "INSERT INTO orders (order_id, offering_id, user_id, quantity) " +
                        "VALUES (?, ?, ?, ?)")) {
                    ins.setObject(1, orderId);
                    ins.setShort(2, OFFERING_ID);
                    ins.setLong(3, userIdLong);
                    ins.setInt(4, k);
                    ins.executeUpdate();
                }

                long elapsedMs = (System.nanoTime() - startNanos) / 1_000_000L;
                var resp = new OrderResponse(orderId, req.userId(), k, k, Design.COUNTER.wire(), elapsedMs);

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
                "SELECT available_shares FROM offerings WHERE id = ?")) {
            ps.setShort(1, OFFERING_ID);
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
                return rs.getLong(1);
            }
        }
    }
}
