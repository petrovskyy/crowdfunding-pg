package dev.pgskip.domain;

public enum Outcome {
    CREATED("created"),
    REPLAYED("replayed"),
    INSUFFICIENT("insufficient"),
    CONFLICT("conflict"),
    ERROR("error");

    private final String wire;

    Outcome(String wire) { this.wire = wire; }

    public String wire() { return wire; }
}
