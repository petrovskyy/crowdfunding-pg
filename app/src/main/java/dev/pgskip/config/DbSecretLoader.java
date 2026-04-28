package dev.pgskip.config;

import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.secretsmanager.SecretsManagerClient;
import software.amazon.awssdk.services.secretsmanager.model.GetSecretValueRequest;
import software.amazon.awssdk.services.secretsmanager.model.GetSecretValueResponse;

/**
 * Helper that resolves the DB password.
 *
 * Resolution order:
 *   1. If PGSKIP_DB_PASS_SECRET_NAME (or _ARN) is set, fetch the secret from
 *      AWS Secrets Manager. The secret value is JSON: {"username":"...",
 *      "password":"...", "app_user":"...", "app_password":"..."}. We pick
 *      "app_password" if present (Phase 1 layout), else "password".
 *   2. Otherwise fall back to the PGSKIP_DB_PASS env var (Phase 0 + tests).
 *
 * The class deliberately avoids referring to AWS SDK types from any
 * top-level Spring bean so the SDK classes only load when the env var is
 * set — Phase 0 stays cold-cache-cheap.
 */
final class DbSecretLoader {

    private DbSecretLoader() {}

    static String resolvePassword(String fallback) {
        String secretName = firstNonEmpty(
            System.getenv("PGSKIP_DB_PASS_SECRET_NAME"),
            System.getenv("PGSKIP_DB_PASS_SECRET_ARN"));
        if (secretName == null) {
            return fallback;
        }

        String region = firstNonEmpty(
            System.getenv("AWS_REGION"),
            System.getenv("AWS_DEFAULT_REGION"));

        var builder = SecretsManagerClient.builder();
        if (region != null) {
            builder = builder.region(Region.of(region));
        }
        try (SecretsManagerClient client = builder.build()) {
            GetSecretValueResponse resp = client.getSecretValue(
                GetSecretValueRequest.builder().secretId(secretName).build());
            String json = resp.secretString();
            // Lightweight JSON parse — avoid pulling in Jackson here.
            String appPw = extractField(json, "app_password");
            if (appPw != null && !appPw.isEmpty()) return appPw;
            String pw = extractField(json, "password");
            if (pw != null && !pw.isEmpty()) return pw;
            throw new IllegalStateException(
                "Secrets Manager value at " + secretName + " is missing "
                + "'app_password' and 'password' keys.");
        }
    }

    /** App-specific username from the same secret, or fallback. */
    static String resolveUser(String fallback) {
        String secretName = firstNonEmpty(
            System.getenv("PGSKIP_DB_PASS_SECRET_NAME"),
            System.getenv("PGSKIP_DB_PASS_SECRET_ARN"));
        if (secretName == null) {
            return fallback;
        }
        String region = firstNonEmpty(
            System.getenv("AWS_REGION"),
            System.getenv("AWS_DEFAULT_REGION"));
        var builder = SecretsManagerClient.builder();
        if (region != null) {
            builder = builder.region(Region.of(region));
        }
        try (SecretsManagerClient client = builder.build()) {
            GetSecretValueResponse resp = client.getSecretValue(
                GetSecretValueRequest.builder().secretId(secretName).build());
            String appUser = extractField(resp.secretString(), "app_user");
            return (appUser != null && !appUser.isEmpty()) ? appUser : fallback;
        }
    }

    /**
     * Extract a top-level string field from a flat JSON object without
     * depending on Jackson. We control the value (it's our Terraform output),
     * so a forgiving substring parse is enough.
     */
    private static String extractField(String json, String key) {
        if (json == null) return null;
        String pattern = "\"" + key + "\"";
        int idx = json.indexOf(pattern);
        if (idx < 0) return null;
        int colon = json.indexOf(':', idx + pattern.length());
        if (colon < 0) return null;
        int q1 = json.indexOf('"', colon);
        if (q1 < 0) return null;
        int q2 = q1 + 1;
        StringBuilder out = new StringBuilder();
        while (q2 < json.length()) {
            char c = json.charAt(q2);
            if (c == '\\' && q2 + 1 < json.length()) {
                char esc = json.charAt(q2 + 1);
                if (esc == '"') out.append('"');
                else if (esc == '\\') out.append('\\');
                else if (esc == 'n') out.append('\n');
                else if (esc == 't') out.append('\t');
                else out.append(esc);
                q2 += 2;
                continue;
            }
            if (c == '"') return out.toString();
            out.append(c);
            q2++;
        }
        return null;
    }

    private static String firstNonEmpty(String... vs) {
        for (String v : vs) {
            if (v != null && !v.isEmpty()) return v;
        }
        return null;
    }
}
