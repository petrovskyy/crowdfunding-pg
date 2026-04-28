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
