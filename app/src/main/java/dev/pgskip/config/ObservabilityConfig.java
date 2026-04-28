package dev.pgskip.config;

import io.micrometer.core.instrument.MeterRegistry;
import org.springframework.boot.actuate.autoconfigure.metrics.MeterRegistryCustomizer;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration
public class ObservabilityConfig {

    @Bean
    public MeterRegistryCustomizer<MeterRegistry> commonTagsCustomizer() {
        // application tag is already added via management.metrics.tags.application in yaml.
        // Hook for future global tags (e.g. host, region) without touching yaml.
        return registry -> { };
    }
}
