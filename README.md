# 🐳 Docker Learning Repository

> Learn Docker by building and understanding a production-like full-stack application.

This repository is a **hands-on Docker learning project** that demonstrates Docker concepts using a real-world application instead of isolated examples.

The application itself is intentionally simple. The focus of this repository is understanding how Docker works in development and production environments.

---

# 📚 What You'll Learn

By going through this repository, you'll understand:

- Docker Images
- Docker Containers
- Dockerfile
- Multi-stage Builds
- Docker Compose
- Docker Networks
- Named Volumes
- Bind Mounts
- Environment Variables
- Health Checks
- Service Dependencies
- Reverse Proxy (Nginx)
- PostgreSQL Persistence
- MinIO Object Storage
- Hashicorp Vault
- Development vs Production Docker Setup

---

# 🏗 Architecture

```
                    Browser
                        │
                        ▼
                  Frontend (Nginx)
                        │
            ┌───────────┼────────────┐
            ▼           ▼            ▼
       Backend API    MinIO       Vault
            │
            ▼
      PostgreSQL Database
```

---

# 📦 Services

| Service    | Description                              |
| ---------- | ---------------------------------------- |
| Frontend   | React + Vite application served by Nginx |
| Backend    | Express REST API                         |
| PostgreSQL | Stores uploaded file metadata            |
| MinIO      | S3-compatible object storage             |
| Vault      | Secret management                        |
| Vault Init | Initializes Vault automatically          |

---

# 🎯 Learning Roadmap

Follow this order while exploring the repository.

```
Dockerfile
      │
      ▼
Docker Images
      │
      ▼
Containers
      │
      ▼
Docker Compose
      │
      ▼
Networks
      │
      ▼
Volumes
      │
      ▼
Environment Variables
      │
      ▼
Health Checks
      │
      ▼
Reverse Proxy
      │
      ▼
Production Deployment
```

---

# 📂 Repository Structure

```
volumes-network/
│
├── backend/
│     Express API
│
├── frontend/
│     React Application
│
├── vault/
│     Vault initialization
│
├── docker-compose.yml
│     Production deployment
│
├── docker-compose.dev.yml
│     Development deployment
│
├── build-and-push.sh
│     Build & Push Images
│
└── README.md
```

---

# 🚀 Prerequisites

Install

- Docker
- Docker Compose

Verify installation

```bash
docker --version
docker compose version
```

---

# ⚙ Environment Variables

Create a `.env` file in the project root.

```env
PORT=3000

DB_HOST=db
DB_USER=demo_user
DB_NAME=demo_db
DB_PASSWORD=super_secret_demo_password
DB_PORT=5432

S3_ACCESS_KEY=admin_user
S3_SECRET_KEY=super_secret_key
S3_BUCKET=uploads
S3_ENDPOINT=http://minio:9000

VAULT_ADDR=http://vault:8200
VAULT_TOKEN=root
```

Never commit your `.env` file.

---

# 💻 Running the Project

## Development Environment

Uses:

- Bind Mounts
- Live Reload
- Vite Development Server
- Exposed Database Port

Run

```bash
docker compose -f docker-compose.dev.yml up --build
```

Application

| Service    | URL                   |
| ---------- | --------------------- |
| Frontend   | http://localhost:5173 |
| Backend    | http://localhost:3000 |
| PostgreSQL | localhost:5432        |

---

## Production Environment

Uses

- Multi-stage Builds
- Nginx Reverse Proxy
- Internal Docker Network
- Hidden Backend
- Hidden Database

Run

```bash
docker compose up --build
```

Application

| Service    | URL              |
| ---------- | ---------------- |
| Frontend   | http://localhost |
| Backend    | Internal Only    |
| PostgreSQL | Internal Only    |

---

# 📘 Docker Concepts Explained

---

## 1. Docker Images

An Image is a blueprint used to create containers.

In this repository

```
backend/Dockerfile

frontend/Dockerfile
```

You'll learn

- Base Images
- COPY
- RUN
- CMD
- Layer Caching
- Multi-stage Builds

---

## 2. Containers

Containers are running instances of Docker Images.

Useful commands

```bash
docker ps

docker logs <container>

docker exec -it <container> sh

docker inspect <container>
```

---

## 3. Docker Networks

Containers communicate using Docker's internal DNS.

Instead of

```
localhost
```

Containers use

```
db
backend
frontend
minio
vault
```

Example

```
DB_HOST=db
```

Docker automatically resolves `db` to the PostgreSQL container.

---

## 4. Docker Volumes

Containers are temporary.

Deleting a container removes everything stored inside it.

Volumes keep data safe.

Example

```
Without Volume

Delete Container
        │
        ▼
Data Lost
```

```
With Named Volume

Delete Container
        │
        ▼
Data Still Exists
```

Examples

- PostgreSQL Data
- MinIO Data
- Vault Data
- Upload Directory

Useful commands

```bash
docker volume ls

docker volume inspect <volume>

docker volume rm <volume>
```

---

## 5. Bind Mounts

Development uses Bind Mounts.

```
./backend:/app

./frontend:/app
```

Advantages

- Live Reload
- Instant Code Changes
- No Image Rebuild

Production does not use Bind Mounts.

---

## 6. Environment Variables

Configuration is injected using

```
.env
```

Compose automatically passes these values into containers.

---

## 7. Health Checks

Health Checks ensure services are actually ready.

Example

```
healthcheck:
    test: pg_isready
```

Without Health Checks

```
Backend Starts
      │
      ▼
Database Not Ready
      │
      ▼
Application Crash
```

With Health Checks

```
Database Ready
      │
      ▼
Backend Starts
```

---

## 8. depends_on

Controls service startup order.

Instead of

```
depends_on:
    db
```

Use

```
depends_on:
    db:
        condition: service_healthy
```

This ensures Backend starts only after PostgreSQL is healthy.

---

## 9. Reverse Proxy (Nginx)

Production traffic

```
Browser

    │

    ▼

Nginx

    │

    ▼

Backend
```

Advantages

- Single Entry Point
- Static File Serving
- Reverse Proxy
- Better Performance

---

# 📄 Docker Compose Explained

## services

Defines containers.

---

## build

Builds Docker Images locally.

Example

```yaml
build:
  context: ./backend
```

---

## image

Uses an existing Docker image.

---

## ports

Maps Host Port to Container Port.

Example

```
3000:3000

Host → Container
```

---

## environment

Injects Environment Variables.

---

## volumes

Creates persistent storage.

---

## depends_on

Controls startup order.

---

## networks

Allows containers to communicate.

---

## healthcheck

Checks service readiness.

---

## restart

Automatically restarts containers after failure.

---

# ⚖ Development vs Production

| Feature               | Development | Production |
| --------------------- | ----------- | ---------- |
| Live Reload           | ✅          | ❌         |
| Bind Mounts           | ✅          | ❌         |
| Vite Server           | ✅          | ❌         |
| Nginx                 | ❌          | ✅         |
| Backend Port Exposed  | ✅          | ❌         |
| Database Port Exposed | ✅          | ❌         |
| Optimized Images      | ❌          | ✅         |
| Multi-stage Build     | ❌          | ✅         |

---

# 🧪 Hands-on Experiments

## Experiment 1

Delete containers.

```bash
docker compose down
```

Start again.

Observe

- Database persists
- Uploads disappear (without volume)

---

## Experiment 2

Delete volumes.

```bash
docker compose down -v
```

Observe

Everything is lost.

---

## Experiment 3

Inspect Docker Networks.

```bash
docker network ls

docker network inspect <network>
```

---

## Experiment 4

Inspect Volumes.

```bash
docker volume ls

docker volume inspect <volume>
```

---

## Experiment 5

View Logs.

```bash
docker compose logs

docker compose logs backend

docker compose logs db
```

---

## Experiment 6

Enter Running Container.

```bash
docker compose exec backend sh
```

Explore

```
/app

/app/uploads
```

---

# 🛠 Useful Docker Commands

Build Images

```bash
docker compose build
```

Start Containers

```bash
docker compose up
```

Detached Mode

```bash
docker compose up -d
```

Stop Containers

```bash
docker compose stop
```

Restart Containers

```bash
docker compose restart
```

Remove Containers

```bash
docker compose down
```

Remove Containers + Volumes

```bash
docker compose down -v
```

View Logs

```bash
docker compose logs
```

Execute Shell

```bash
docker compose exec backend sh
```

List Containers

```bash
docker ps
```

List Images

```bash
docker images
```

List Networks

```bash
docker network ls
```

List Volumes

```bash
docker volume ls
```

Remove Unused Resources

```bash
docker system prune
```

Monitor Resource Usage

```bash
docker stats
```

---

# 💡 Common Interview Questions

- What is the difference between an Image and a Container?
- Why use Docker Compose?
- What is the difference between a Bind Mount and a Named Volume?
- Why shouldn't containers store persistent data?
- How do containers communicate with each other?
- Why use Health Checks?
- What is a Multi-stage Build?
- Why is Nginx used in Production?
- Why should databases not expose ports in Production?
- What happens when `docker compose down -v` is executed?

---

# 📚 References

- Docker Documentation
- Docker Compose Documentation
- PostgreSQL Docker Image
- Nginx Docker Image
- MinIO Documentation
- Hashicorp Vault Documentation

---

# ⭐ Purpose of this Repository

This project is designed as a **Docker learning guide**.

Instead of demonstrating isolated Docker commands, it shows how Docker concepts come together in a real-world full-stack application. The goal is to help developers understand **why** each Docker feature exists, **when** it should be used, and **how** it works in practice.
