package dev.pgskip.domain;

public enum Design {
    SINGLE("single"),
    PARTITIONED("partitioned"),
    COUNTER("counter");

    private final String wire;

    Design(String wire) {
        this.wire = wire;
    }

    public String wire() {
        return wire;
    }

    public static Design fromWire(String s) {
        if (s == null) return SINGLE;
        return switch (s.trim().toLowerCase()) {
            case "single" -> SINGLE;
            case "partitioned" -> PARTITIONED;
            case "counter" -> COUNTER;
            default -> throw new IllegalArgumentException("unknown design: " + s);
        };
    }
}
