package com.devopsbank;

import java.net.InetAddress;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.availability.AvailabilityChangeEvent;
import org.springframework.boot.availability.LivenessState;
import org.springframework.boot.availability.ReadinessState;
import org.springframework.context.ApplicationEventPublisher;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/**
 * DevOps-BANK accounts-api.
 *
 * Real endpoints:   /api/accounts, /api/info, /actuator/health/{liveness,readiness}
 * Fault endpoints:  /simulate/*  (used to reproduce production incidents on Kubernetes)
 * Slow start:       set env STARTUP_DELAY_SECONDS=90
 */
@SpringBootApplication
@RestController
public class AccountsApplication {

    // Holds leaked memory so the garbage collector can never free it.
    private static final List<Object> LEAK = new ArrayList<>();
    private static volatile int leakedMb = 0;

    private final JdbcTemplate jdbc;
    private final ApplicationEventPublisher events;

    public AccountsApplication(JdbcTemplate jdbc, ApplicationEventPublisher events) {
        this.jdbc = jdbc;
        this.events = events;
    }

    public static void main(String[] args) throws InterruptedException {
        int delay = Integer.parseInt(System.getenv().getOrDefault("STARTUP_DELAY_SECONDS", "0"));
        if (delay > 0) {
            System.out.println("[simulate] Slow start: sleeping " + delay + "s before the HTTP port opens");
            Thread.sleep(delay * 1000L);
        }
        SpringApplication.run(AccountsApplication.class, args);
    }

    // ---------------------------------------------------------------- real API

    @GetMapping("/api/accounts")
    public List<Map<String, Object>> accounts() {
        return jdbc.queryForList("SELECT id, holder, account_type, balance FROM accounts ORDER BY id");
    }

    @GetMapping("/api/info")
    public Map<String, Object> info() throws Exception {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("app", "accounts-api");
        m.put("version", System.getenv().getOrDefault("APP_VERSION", "1.0.0"));
        m.put("environment", System.getenv().getOrDefault("APP_ENV", "local"));
        m.put("pod", InetAddress.getLocalHost().getHostName());
        m.put("heapMaxMb", Runtime.getRuntime().maxMemory() / 1024 / 1024);
        m.put("leakedMb", leakedMb);
        return m;
    }

    // ---------------------------------------------------------------- fault injection

    /**
     * type=native (default): off-heap memory -> container exceeds its memory limit -> OOMKilled (exit 137)
     * type=heap:             Java heap -> java.lang.OutOfMemoryError -> JVM exits (exit 3) -> CrashLoopBackOff
     */
    @GetMapping("/simulate/memory-leak")
    public Map<String, Object> memoryLeak(@RequestParam(defaultValue = "50") int mb,
                                          @RequestParam(defaultValue = "native") String type) {
        for (int i = 0; i < mb; i++) {
            if ("heap".equals(type)) {
                byte[] block = new byte[1024 * 1024];
                Arrays.fill(block, (byte) 1);
                LEAK.add(block);
            } else {
                ByteBuffer block = ByteBuffer.allocateDirect(1024 * 1024);
                for (int j = 0; j < block.capacity(); j += 4096) {
                    block.put(j, (byte) 1); // touch every page so it really uses RAM
                }
                LEAK.add(block);
            }
            leakedMb++;
        }
        return result("memory-leak", "type=" + type + ", total leaked=" + leakedMb + " MB");
    }

    /** Burns CPU on N threads for N seconds. Use it to trigger HPA scaling or CPU throttling. */
    @GetMapping("/simulate/cpu-spike")
    public Map<String, Object> cpuSpike(@RequestParam(defaultValue = "120") int seconds,
                                        @RequestParam(defaultValue = "2") int threads) {
        long end = System.currentTimeMillis() + seconds * 1000L;
        for (int t = 0; t < threads; t++) {
            Thread worker = new Thread(() -> {
                double x = 0;
                while (System.currentTimeMillis() < end) {
                    x += Math.sqrt(x + 1);
                }
            });
            worker.setDaemon(true);
            worker.start();
        }
        return result("cpu-spike", threads + " threads for " + seconds + "s");
    }

    /** Hard crash with exit code 1 -> restart -> CrashLoopBackOff if repeated. */
    @GetMapping("/simulate/crash")
    public Map<String, Object> crash() {
        new Thread(() -> {
            sleepQuietly(500);
            System.out.println("[simulate] Crashing with exit code 1");
            Runtime.getRuntime().halt(1);
        }).start();
        return result("crash", "process exits with code 1 in 0.5s");
    }

    /** /actuator/health/liveness starts returning 503 -> kubelet restarts the container. */
    @GetMapping("/simulate/liveness-fail")
    public Map<String, Object> livenessFail() {
        AvailabilityChangeEvent.publish(events, this, LivenessState.BROKEN);
        return result("liveness-fail", "liveness is now BROKEN");
    }

    /** /actuator/health/readiness returns 503 -> pod removed from Service endpoints (no restart). */
    @GetMapping("/simulate/readiness-fail")
    public Map<String, Object> readinessFail() {
        AvailabilityChangeEvent.publish(events, this, ReadinessState.REFUSING_TRAFFIC);
        return result("readiness-fail", "readiness is now REFUSING_TRAFFIC");
    }

    @GetMapping("/simulate/readiness-recover")
    public Map<String, Object> readinessRecover() {
        AvailabilityChangeEvent.publish(events, this, ReadinessState.ACCEPTING_TRAFFIC);
        return result("readiness-recover", "readiness is now ACCEPTING_TRAFFIC");
    }

    /** Slow response, for timeout / probe-timeout scenarios. */
    @GetMapping("/simulate/slow")
    public Map<String, Object> slow(@RequestParam(defaultValue = "10") int seconds) {
        sleepQuietly(seconds * 1000L);
        return result("slow", "responded after " + seconds + "s");
    }

    // ---------------------------------------------------------------- helpers

    private static Map<String, Object> result(String action, String detail) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("simulated", action);
        m.put("detail", detail);
        return m;
    }

    private static void sleepQuietly(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
