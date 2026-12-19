# 02-app: The NetBanking application (ready-made, no coding needed)

| Tier | What it is | Image | Build needed? |
|---|---|---|---|
| Frontend | `netbanking-ui`: one static `index.html` | `nginxinc/nginx-unprivileged:alpine` (official) | No. The HTML is mounted from a ConfigMap by Helm |
| Backend | `accounts-api`: tiny Spring Boot 3.5 API (Java 21) | `devops-bank/accounts-api:1.0.0` | Yes, one `docker build` |
| Database | PostgreSQL 16 | `postgres:16-alpine` (official) | No |

Only the backend is built. Maven runs inside Docker, so you only need Docker Desktop on the Mac.

## Build and load into the cluster

```bash
cd 02-app/accounts-api
docker build -t devops-bank/accounts-api:1.0.0 .
kind load docker-image devops-bank/accounts-api:1.0.0 --name bank-prod
```

The first build downloads Maven dependencies and takes a few minutes. Later builds use the cache.
To simulate a "new release" for rollout scenarios, build the same code with tag `1.0.1` and set `APP_VERSION=1.0.1` in Helm values.

## Backend endpoints

| Endpoint | Purpose |
|---|---|
| `GET /api/accounts` | Reads accounts from PostgreSQL |
| `GET /api/info` | Version, environment and **pod name** (see which pod served you during rollouts) |
| `GET /actuator/health/liveness` | Liveness probe |
| `GET /actuator/health/readiness` | Readiness probe. **Includes the DB check**: DB down means pod NotReady |

## Fault-injection endpoints (to reproduce production incidents)

| Endpoint | What happens in Kubernetes | Scenario |
|---|---|---|
| `/simulate/memory-leak?mb=100` | Off-heap memory grows past the container limit, so the pod is **OOMKilled (exit 137)** | OOMKilled |
| `/simulate/memory-leak?mb=100&type=heap` | Java heap OOM, the JVM exits (exit 3), restart | CrashLoopBackOff from app OOM |
| `/simulate/cpu-spike?seconds=120&threads=2` | CPU at the limit: throttling, HPA scales out | HPA, CPU throttling |
| `/simulate/crash` | Process exits with code 1, restart | CrashLoopBackOff |
| `/simulate/liveness-fail` | Liveness returns 503, kubelet restarts the container | Liveness restarts |
| `/simulate/readiness-fail` | Readiness returns 503, pod removed from Service endpoints, **no restart** | Readiness vs liveness |
| `/simulate/readiness-recover` | Pod accepts traffic again | |
| `/simulate/slow?seconds=10` | Slow response | Timeouts, probe timeouts |
| env `STARTUP_DELAY_SECONDS=90` | Port opens late, so without a startupProbe liveness kills it in a loop | Slow JVM start / startupProbe |

Other incidents need no code. You cause them with Kubernetes itself: wrong image tag, missing Secret (`DB_PASSWORD` has no default on purpose), wrong `DB_HOST` in the ConfigMap, scaling Postgres to 0, a NetworkPolicy, draining a node, and so on.

## Configuration (env vars set by Helm)

| Variable | Source | Default |
|---|---|---|
| `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER` | ConfigMap | `postgres`, `5432`, `bankdb`, `bankuser` |
| `DB_PASSWORD` | Secret | **none: the app fails fast if missing** |
| `APP_VERSION`, `APP_ENV` | ConfigMap | `1.0.0`, `local` |
| `STARTUP_DELAY_SECONDS` | values (scenario only) | `0` |

## Memory sizing (8 GB Mac)
The JVM uses 70% of the container memory limit for heap (`-XX:MaxRAMPercentage=70`).
A memory limit of **384Mi** works for this app. Below about 300Mi, Spring Boot itself struggles to start, which is also a realistic scenario.
