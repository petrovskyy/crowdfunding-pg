package dev.pgskip.service;

public class IdempotencyConflictException extends RuntimeException {
    public IdempotencyConflictException(String msg) { super(msg); }
}
