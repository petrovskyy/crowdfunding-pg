package dev.pgskip.service;

import dev.pgskip.api.OrderRequest;
import dev.pgskip.api.OrderResponse;
import dev.pgskip.config.PgskipProperties;
import dev.pgskip.domain.Design;
import org.springframework.stereotype.Service;

import javax.sql.DataSource;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/**
 * Implements the spec §3.2 multi-partition transaction protocol.
 *
 * Two invariants must hold simultaneously:
 *   1. Contention is spread across partitions (otherwise N>1 buys nothing). The starting
 *      partition is hash(idempotency_key) mod N.
 *   2. Lock acquisition order is strictly ascending partition_id (deadlock-freedom proof,
 *      spec §3.3).
 *
 * Two-pass approach to satisfy both:
 *   Pass A (no row locks): ring-walk from `start`, doing unlocked SELECTs, building a
 *      tentative plan of (pid, available_seen, want).
 *   Pass B (with row locks): re-sort the planned partitions ascending, SELECT FOR UPDATE
 *      each in turn, and re-validate that the previously-seen `available` still holds.
 *      If any partition's available shrunk, replan into adjacent partitions IN ASCENDING
 *      order — i.e. only spill into partitions with id strictly greater than the highest
 *      already-locked id, preserving the ascending invariant.
 *
 * In the common case (capacity_per_partition >= 4 * max_K per spec §3.6), pass A returns
 * exactly one partition and pass B is a single SELECT FOR UPDATE + UPDATE.
 */
@Service
public class PartitionedOrderService implements OrderService {

    private final DataSource ds;
    private final IdempotencyService idem;
    private final int partitionCount;

    public PartitionedOrderService(DataSource ds, IdempotencyService idem, PgskipProperties props) {
        this.ds = ds;
        this.idem = idem;
        this.partitionCount = props.getPartitionCount();
    }

    @Override
    public OrderResponse reserve(UUID orderId, String idempotencyKey, OrderRequest req, long startNanos) {
        int k = req.shareCount();
        long userIdLong = req.userId().getLeastSignificantBits();
        int start = Math.floorMod(stableHash(idempotencyKey), partitionCount);

        try (Connection c = ds.getConnection()) {
            c.setAutoCommit(false);
            try {
                // Pass A: unlocked scan to identify candidate partitions in ring order from start.
                List<int[]> candidates = scanCandidates(c, k, start);
                int candidateSum = 0;
                for (int[] cand : candidates) candidateSum += cand[1];
                if (candidateSum < k) {
                    // No way to satisfy — bail before taking any locks.
                    c.rollback();
                    long available = readGlobalAvailable(c);
                    throw new InsufficientInventoryException(available);
                }

                // Sort planned partitions ascending — this is the lock order (§3.3).
                candidates.sort((a, b) -> Integer.compare(a[0], b[0]));

                // Pass B: locked SELECT + UPDATE in ascending pid order. If any partition's
                // available shrunk between pass A and pass B, fall back to ascending spill.
                int remaining = k;
                List<int[]> plan = new ArrayList<>(candidates.size());
                int highestLocked = -1;
                try (PreparedStatement select = c.prepareStatement(
                        "SELECT available FROM share_partitions WHERE partition_id = ? FOR UPDATE")) {
                    for (int[] cand : candidates) {
                        if (remaining == 0) break;
                        int pid = cand[0];
                        if (pid <= highestLocked) continue; // safety: ascending only
                        select.setShort(1, (short) pid);
                        long avail;
                        try (ResultSet rs = select.executeQuery()) {
                            if (!rs.next()) throw new SQLException("partition_id=" + pid + " missing");
                            avail = rs.getLong(1);
                        }
                        int take = (int) Math.min(remaining, avail);
                        if (take > 0) {
                            plan.add(new int[]{pid, take});
                            remaining -= take;
                        }
                        highestLocked = pid;
                    }

                    // Race fallback: if pass-A read was stale, walk strictly upward
                    // (partition_id > highestLocked) to find more inventory.
                    if (remaining > 0) {
                        for (int pid = highestLocked + 1; pid < partitionCount && remaining > 0; pid++) {
                            select.setShort(1, (short) pid);
                            long avail;
                            try (ResultSet rs = select.executeQuery()) {
                                if (!rs.next()) throw new SQLException("partition_id=" + pid + " missing");
                                avail = rs.getLong(1);
                            }
                            int take = (int) Math.min(remaining, avail);
                            if (take > 0) {
                                plan.add(new int[]{pid, take});
                                remaining -= take;
                            }
                            highestLocked = pid;
                        }
                    }
                }

                if (remaining > 0) {
                    c.rollback();
                    long available = readGlobalAvailable(c);
                    throw new InsufficientInventoryException(available);
                }

                // Step 4: apply the plan in ascending order. UPDATE has `available >= take`
                // as a belt-and-braces guard; the CHECK (available >= 0) constraint is the
                // ultimate safety net (spec §3.5).
                try (PreparedStatement upd = c.prepareStatement(
                        "UPDATE share_partitions SET available = available - ?, version = version + 1 " +
                        "WHERE partition_id = ? AND available >= ?");
                     PreparedStatement ins = c.prepareStatement(
                        "INSERT INTO allocations (order_id, partition_id, count, user_id) VALUES (?, ?, ?, ?)")) {

                    for (int[] step : plan) {
                        int pid = step[0];
                        int take = step[1];
                        upd.setLong(1, take);
                        upd.setShort(2, (short) pid);
                        upd.setLong(3, take);
                        int n = upd.executeUpdate();
                        if (n != 1) {
                            throw new SQLException("UPDATE share_partitions affected " + n + " rows; lock invariant violated");
                        }
                        ins.setObject(1, orderId);
                        ins.setShort(2, (short) pid);
                        ins.setInt(3, take);
                        ins.setLong(4, userIdLong);
                        ins.addBatch();
                    }
                    ins.executeBatch();
                }

                long elapsedMs = (System.nanoTime() - startNanos) / 1_000_000L;
                var resp = new OrderResponse(orderId, req.userId(), k, k, Design.PARTITIONED.wire(), elapsedMs);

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

    /**
     * Pass A: unlocked ring-walk from `start` to identify which partitions we want to lock.
     * Returns at most as many partitions as needed to (tentatively) satisfy the request.
     * Read consistency is provided by Postgres' default REPEATABLE-READ-ish semantics within
     * a transaction's snapshot; the values we read here are still the ones we will see in
     * pass B unless another transaction commits in between, which we re-validate via the
     * locked re-read.
     */
    private List<int[]> scanCandidates(Connection c, int k, int start) throws SQLException {
        List<int[]> out = new ArrayList<>();
        int remaining = k;
        try (PreparedStatement ps = c.prepareStatement(
                "SELECT available FROM share_partitions WHERE partition_id = ?")) {
            for (int i = 0; i < partitionCount && remaining > 0; i++) {
                int pid = (start + i) % partitionCount;
                ps.setShort(1, (short) pid);
                long avail;
                try (ResultSet rs = ps.executeQuery()) {
                    if (!rs.next()) throw new SQLException("partition_id=" + pid + " missing");
                    avail = rs.getLong(1);
                }
                int take = (int) Math.min(remaining, avail);
                if (take > 0) {
                    out.add(new int[]{pid, take});
                    remaining -= take;
                }
            }
        }
        return out;
    }

    private long readGlobalAvailable(Connection c) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement(
                "SELECT COALESCE(SUM(available), 0) FROM share_partitions")) {
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
                return rs.getLong(1);
            }
        }
    }

    private static int stableHash(String s) {
        try {
            var md = MessageDigest.getInstance("SHA-256");
            byte[] d = md.digest(s.getBytes(StandardCharsets.UTF_8));
            return ((d[0] & 0xff) << 24) | ((d[1] & 0xff) << 16) | ((d[2] & 0xff) << 8) | (d[3] & 0xff);
        } catch (NoSuchAlgorithmException e) {
            return s.hashCode();
        }
    }
}
