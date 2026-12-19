# ---------- Stage 1: build the jar (Maven runs inside Docker, nothing to install on the Mac)
FROM maven:3.9-eclipse-temurin-21 AS build
WORKDIR /src
COPY pom.xml .
RUN mvn -q -B dependency:go-offline
COPY src ./src
RUN mvn -q -B package -DskipTests

# ---------- Stage 2: small runtime image, JRE only
FROM eclipse-temurin:21-jre
WORKDIR /app
COPY --from=build /src/target/app.jar /app/app.jar

# Non-root numeric user (required for Pod Security "restricted" / runAsNonRoot)
USER 10001:10001
EXPOSE 8080

# JVM sizes itself from the container memory limit.
# ExitOnOutOfMemoryError: a heap OOM kills the process so Kubernetes restarts it.
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=70 -XX:+UseSerialGC -XX:+ExitOnOutOfMemoryError -Xss512k"

ENTRYPOINT ["java", "-jar", "/app/app.jar"]
