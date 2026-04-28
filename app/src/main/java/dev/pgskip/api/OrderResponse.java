package dev.pgskip.api;

import com.fasterxml.jackson.annotation.JsonProperty;

import java.util.UUID;

public record OrderResponse(
        @JsonProperty("order_id") UUID orderId,
        @JsonProperty("user_id") UUID userId,
        @JsonProperty("share_count_requested") int shareCountRequested,
        @JsonProperty("share_count_reserved") int shareCountReserved,
        @JsonProperty("design") String design,
        @JsonProperty("elapsed_ms") long elapsedMs
) { }
