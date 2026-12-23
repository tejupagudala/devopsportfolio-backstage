# ${{ values.name }}

${{ values.description }}

## Ownership

- Owner: ${{ values.owner }}
- Lifecycle: Experimental
- Created using the Backstage Spring Boot Golden Path

## Prerequisites

- Java 21
- Maven 3.9+
- Docker

## Build and test

```bash
mvn clean verify
```

## Run locally

```bash
mvn spring-boot:run
```

## Build the container image

```bash
docker build -t ${{ values.name }}:local .
```

## Run the container

```bash
docker run --rm -p 8080:8080 ${{ values.name }}:local
```

## Application endpoints

| Endpoint | Purpose |
|---|---|
| /api/info | Service information |
| /actuator/health | Application health |
| /actuator/health/readiness | Readiness probe |
| /actuator/health/liveness | Liveness probe |
| /actuator/prometheus | Prometheus metrics |

## Smoke tests

With the application running:

```bash
curl -fsS http://localhost:8080/actuator/health
curl -fsS http://localhost:8080/api/info
```

## Developer Portal

https://idp.thedevopsportfolio.online

## Troubleshooting

- Build failure: Run mvn clean verify and inspect test failures.
- Application startup failure: Check application logs.
- Container failure: Check Docker container logs.
- Health check failure: Inspect the actuator health endpoint.
