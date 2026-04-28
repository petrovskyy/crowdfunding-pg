package dev.pgskip.config;

import dev.pgskip.domain.Design;
import dev.pgskip.service.OrderService;
import dev.pgskip.service.PartitionedOrderService;
import dev.pgskip.service.SingleCounterOrderService;
import dev.pgskip.service.SingleTableOrderService;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

import java.util.Map;

@Configuration
public class DesignConfig {

    private static final Logger log = LoggerFactory.getLogger(DesignConfig.class);

    @Bean
    public Design defaultDesign(PgskipProperties props) {
        var d = Design.fromWire(props.getDesign());
        log.info("default design={} partitionCount={}", d.wire(), props.getPartitionCount());
        return d;
    }

    @Bean
    public Map<Design, OrderService> orderServices(SingleTableOrderService single,
                                                   PartitionedOrderService partitioned,
                                                   SingleCounterOrderService counter) {
        return Map.of(
                Design.SINGLE, single,
                Design.PARTITIONED, partitioned,
                Design.COUNTER, counter
        );
    }
}
