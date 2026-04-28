package dev.pgskip.api;

import com.fasterxml.jackson.annotation.JsonProperty;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotNull;

import java.util.UUID;

public record OrderRequest(
        @NotNull @JsonProperty("user_id") UUID userId,
        @NotNull @Min(1) @JsonProperty("share_count") Integer shareCount
) { }
