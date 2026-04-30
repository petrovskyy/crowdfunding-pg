plugins {
    java
    id("io.gatling.gradle") version "3.13.5"
}

group = "dev.pgskip"
version = "0.1.0"

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

repositories {
    mavenCentral()
}

dependencies {
    // The gatling plugin pulls in the Gatling Java DSL transitively.
    gatlingImplementation("io.gatling.highcharts:gatling-charts-highcharts:3.13.5")
}

// Configure the source set so our Java simulations under src/gatling/java are picked up.
sourceSets {
    named("gatling") {
        java.srcDir("src/gatling/java")
        resources.srcDir("src/gatling/resources")
    }
}

// Parameters are passed via env vars; the simulation reads them at runtime.
// The Gatling Gradle plugin 3.13.x doesn't expose logLevel/logHttp DSL
// properties — we just use plugin defaults.

// Don't override jvmArgs — the Gatling Gradle plugin's defaults include the
// --add-opens flags Gatling needs to bootstrap on Java 17+ (it reflects
// into java.lang internals via Netty/Pebble). Replacing jvmArgs wipes those
// out and the simulation crashes at startup with IllegalAccessException.
// If Gatling's default 1 GiB heap turns out to be too small at high rps,
// supply args via the JAVA_TOOL_OPTIONS env var (additive) rather than
// replacing jvmArgs here.
