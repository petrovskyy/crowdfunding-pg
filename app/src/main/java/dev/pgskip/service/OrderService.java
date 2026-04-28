package dev.pgskip.service;

import dev.pgskip.api.OrderRequest;
import dev.pgskip.api.OrderResponse;

import java.util.UUID;

public interface OrderService {

    /**
     * Reserve shares for an order. Caller has already validated the request and ensured
     * the idempotency claim is held. The implementation runs the reservation in a single
     * transaction; on insufficient inventory it throws InsufficientInventoryException
     * carrying the post-rollback available count.
     */
    OrderResponse reserve(UUID orderId, String idempotencyKey, OrderRequest req, long startNanos);
}
