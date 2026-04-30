package dev.pgskip.config;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

import javax.sql.DataSource;

@Configuration
@EnableConfigurationProperties(PgskipProperties.class)
public class DataSourceConfig {

    @Bean
    public DataSource dataSource(PgskipProperties props) {
        var db = props.getDb();
        var url = "jdbc:postgresql://" + db.getHost() + ":" + db.getPort() + "/" + db.getName();

        // Phase 1: when PGSKIP_DB_PASS_SECRET_NAME is set, pull the password
        // (and optionally the user) from AWS Secrets Manager. Phase 0 leaves
        // the env var unset and this is a no-op fall-through to db.getPass().
        var resolvedUser = DbSecretLoader.resolveUser(db.getUser());
        var resolvedPass = DbSecretLoader.resolvePassword(db.getPass());

        var cfg = new HikariConfig();
        cfg.setPoolName("pgskip");
        cfg.setJdbcUrl(url);
        cfg.setUsername(resolvedUser);
        cfg.setPassword(resolvedPass);
        cfg.setDriverClassName("org.postgresql.Driver");

        // Pool sizing — overridden via spring.datasource.hikari.* yaml binding when present.
        // The yaml binding does not apply here because we're constructing Hikari directly,
        // so we read PGSKIP_HIKARI_MAX from env explicitly.
        var maxPool = Integer.parseInt(System.getenv().getOrDefault("PGSKIP_HIKARI_MAX", "30"));
        cfg.setMaximumPoolSize(maxPool);
        cfg.setMinimumIdle(maxPool);
        // 30s — long enough to absorb a brief pgbouncer queue spike under load
        // without flooding callers with SQLTimeoutException; pgbouncer itself
        // has query_wait_timeout=30 so this is the matching client-side budget.
        cfg.setConnectionTimeout(30_000);
        cfg.setValidationTimeout(1_000);
        cfg.setKeepaliveTime(30_000);
        cfg.setIdleTimeout(0);
        cfg.setMaxLifetime(1_800_000);
        cfg.setAutoCommit(true);

        // pgjdbc driver props. We intentionally do NOT set prepareThreshold=0 — the harness
        // runs pgbouncer 1.22+ with max_prepared_statements>0 (see contract.md "pgbouncer +
        // pgjdbc gotcha"), which preserves server-side prepares through the pooler.
        cfg.addDataSourceProperty("reWriteBatchedInserts", "true");
        cfg.addDataSourceProperty("assumeMinServerVersion", "16");
        cfg.addDataSourceProperty("socketTimeout", "30");
        cfg.addDataSourceProperty("tcpKeepAlive", "true");
        cfg.addDataSourceProperty("ApplicationName", "pgskip-app");

        return new HikariDataSource(cfg);
    }
}
