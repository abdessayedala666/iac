# Voting App – Docker Compose deployment

This guide explains how to build, configure and run the voting application with Docker and Docker Compose.

## 1. Architecture

The application is made of 7 services:

| Service  | Image / build                  | Role                                                       | Networks              |
|----------|--------------------------------|------------------------------------------------------------|-----------------------|
| `vote`   | built from `./vote` (×3)       | Python/Flask web page where users vote                     | front-tier, back-tier |
| `nginx`  | built from `./nginx`           | Load balancer in front of the 3 `vote` replicas            | front-tier            |
| `result` | built from `./result`          | Node.js web page showing the results live                  | front-tier, back-tier |
| `seed`   | built from `./seed-data`       | Sends 3000 test votes through nginx, then exits            | front-tier            |
| `worker` | built from `./worker`          | .NET program: moves votes from Redis to PostgreSQL         | back-tier             |
| `redis`  | `redis:alpine`                 | Queue that stores incoming votes                           | back-tier             |
| `db`     | `postgres:15-alpine`           | Stores the final votes (persisted in the `db-data` volume) | back-tier             |

Data flow:

```
user ──► nginx:8000 ──► vote (×3) ──► redis ──► worker ──► db ──► result:4000 ──► user
```

Redis, PostgreSQL and the worker are only reachable on the `back-tier` network.

## 2. Project structure

```
.
├── docker-compose.yml       # deploys the whole stack
├── vote/Dockerfile          # python:3.11-slim
├── result/Dockerfile        # node:18-slim
├── worker/Dockerfile        # multi-stage: dotnet/sdk:8.0 -> dotnet/runtime:8.0
├── seed-data/Dockerfile     # python:3.9-slim + apache2-utils (ab)
├── nginx/Dockerfile         # nginx:1.27-alpine + nginx.conf
├── nginx/nginx.conf         # load balancer config (also mounted as a volume)
└── healthchecks/            # redis.sh and postgres.sh, mounted into redis and db
```

## 3. Prerequisites

- Docker Engine 20.10+ (or Docker Desktop)
- Docker Compose v2 (the `docker compose` command)

Check your versions:

```bash
docker --version
docker compose version
```

> **Windows users:** the repository forces LF line endings on `.sh` files (see `.gitattributes`). Keep it that way, or the healthcheck scripts will fail inside the containers.

## 4. Configuration

All configuration is in `docker-compose.yml` and `nginx/nginx.conf`.

| What                     | Where                                         | Default                    |
|--------------------------|-----------------------------------------------|----------------------------|
| Voting page port (host)  | `nginx.ports`                                 | `8000`                     |
| Result page port (host)  | `result.ports`                                | `4000`                     |
| Number of `vote` replicas| `vote.deploy.replicas`                        | `3`                        |
| PostgreSQL user/password | `db.environment`                              | `postgres` / `postgres`    |
| Load balancer upstream   | `nginx/nginx.conf` (`server vote:5000;`)      | all `vote` replicas        |

Notes:
- The PostgreSQL password is also hardcoded in `worker/Program.cs` and `result/server.js`. If you change it in the compose file, change it in the code too.
- `nginx.conf` is copied into the nginx image **and** mounted as a volume at `/etc/nginx/conf.d/default.conf`. Because of the volume, a change to `nginx.conf` only needs `docker compose restart nginx`, not a rebuild.
- Nginx listens on port `8000` inside the container because the `seed` service sends its votes to `http://nginx:8000/`.
- The service names `redis`, `db` and `nginx` must not be renamed: the application code uses them as hostnames.

## 5. Deploy

From the root of the repository:

```bash
# Build the images and start the whole stack in the background
docker compose up --build -d
```

Compose starts the services in this order, waiting for each healthcheck:

1. `redis` and `db` start and become **healthy**
2. `vote` (3 replicas) and `worker` start
3. `nginx` starts once `vote` is healthy
4. `seed` sends 3000 votes, then exits

Check that everything is running:

```bash
docker compose ps
```

`redis`, `db` and the 3 `vote` containers should show `(healthy)`. The `seed` container should show `Exited (0)` once it has finished.

## 6. Use the application

- **Vote:** http://localhost:8000
- **Results:** http://localhost:4000

After the `seed` service has finished, the results page should show about **67% Cats / 33% Dogs** (2000 votes for A, 1000 for B).

To see the load balancing working, refresh the voting page several times: the "Processed by container ID …" line at the bottom changes between the 3 `vote` replicas.

## 7. Useful commands

```bash
# Follow the logs of all services (or of one, e.g. worker)
docker compose logs -f
docker compose logs -f worker

# Run the seed again to send 3000 more votes
docker compose run --rm seed

# Rebuild a single service after changing its code
docker compose up --build -d vote

# Look at the votes stored in PostgreSQL
docker compose exec db psql -U postgres -c "SELECT vote, COUNT(*) FROM votes GROUP BY vote;"
```

## 8. Stop and clean up

```bash
# Stop and remove the containers and networks (votes are kept in the db-data volume)
docker compose down

# Also delete the db-data volume (all votes are lost)
docker compose down -v
```

## 9. Troubleshooting

| Problem                                   | Cause / fix                                                                                      |
|-------------------------------------------|--------------------------------------------------------------------------------------------------|
| `redis` or `db` stays `unhealthy`         | The `.sh` files probably have Windows (CRLF) line endings. Re-clone the repo or convert them to LF. |
| Port 8000 or 4000 already in use          | Change the host port in `docker-compose.yml`, e.g. `"8080:8000"`.                                |
| Results page shows 0 votes                | Check the worker: `docker compose logs worker`. It must print `Processing vote for ...`.         |
| `nginx` returns 502 Bad Gateway           | The `vote` containers are not running: `docker compose ps vote`, then `docker compose logs vote`.|
