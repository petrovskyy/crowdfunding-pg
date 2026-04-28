package dev.pgskip.service;

public class InsufficientInventoryException extends RuntimeException {
    private final long available;

    public InsufficientInventoryException(long available) {
        super("insufficient inventory: available=" + available);
        this.available = available;
    }

    public long available() { return available; }
}
