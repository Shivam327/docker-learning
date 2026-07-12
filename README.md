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

```text
                           Browser
                               │
                               ▼
                    ┌────────────────────┐
                    │   Nginx Gateway    │
                    │ Reverse Proxy      │
                    └────────────────────┘
                               │
          ┌────────────────────┼────────────────────┐
          ▼                    ▼                    ▼
┌────────────────┐    ┌────────────────┐    ┌────────────────┐
│ Frontend       │    │ Backend API    │    │ MinIO          │
│ Nginx          │    │ Express.js     │    │ Object Storage │
│ React Build    │    └────────────────┘    └────────────────┘
└────────────────┘             │
          │                    │
          ▼                    ▼
     React SPA           PostgreSQL
                               │
                               ▼
                      HashiCorp Vault
                      (Secrets Manager)
```

---

# 📦 Services

| Service           | Description                                                                                                                           |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| **Nginx Gateway** | Public-facing reverse proxy that routes requests to the frontend, backend, and MinIO. It is the only service exposed to the internet. |
| **Frontend**      | React application built with Vite and served as static files using Nginx.                                                             |
| **Backend**       | Express.js REST API responsible for business logic, file uploads, and communication with PostgreSQL, MinIO, and Vault.                |
| **PostgreSQL**    | Relational database used to store application data and uploaded file metadata.                                                        |
| **MinIO**         | S3-compatible object storage used for storing uploaded files and other binary assets.                                                 |
| **Vault**         | HashiCorp Vault used for securely storing and managing application secrets.                                                           |
| **Vault Init**    | One-time initialization container that configures Vault with the required secrets during startup.                                     |

---

## 🔗 Service Communication

```text
              Browser
                 │
                 ▼
            Nginx Gateway
                 │
   ┌─────────────┼───────────┐
   ▼             ▼           ▼
Frontend      Backend      MinIO
                 │
          ┌──────┴──────┐
          ▼             ▼
     PostgreSQL      Vault
```

### Responsibilities

- **Nginx Gateway**
  - Reverse proxy
  - Routes incoming requests
  - Single public entry point
  - Forwards requests to internal services

- **Frontend**
  - Serves the React production build
  - Handles Single Page Application (SPA) routing
  - Delivers static assets (HTML, CSS, JavaScript)

- **Backend**
  - Exposes REST APIs
  - Uploads files to MinIO
  - Reads secrets from Vault
  - Stores metadata in PostgreSQL

- **PostgreSQL**
  - Stores structured application data
  - Persists file metadata

- **MinIO**
  - Stores uploaded files
  - Provides S3-compatible APIs

- **Vault**
  - Securely stores sensitive credentials
  - Prevents hardcoding secrets in the application

- **Vault Init**
  - Automatically seeds Vault with the required secrets on startup
  - Runs once and exits successfully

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

```text
volumes-network/
│
├── backend/
│   ├── config/
│   ├── controllers/
│   ├── middleware/
│   ├── routes/
│   ├── services/
│   ├── uploads/
│   ├── Dockerfile
│   └── Dockerfile.dev
│
├── frontend/
│   ├── src/
│   ├── Dockerfile
│   ├── Dockerfile.dev
│   └── nginx.conf
│
├── gateway/
│   ├── Dockerfile
│   └── nginx.conf
│
├── vault/
│   └── init-vault.sh
│
├── .env
├── docker-compose.yml
├── docker-compose.dev.yml
├── build-and-push.sh
└── README.md
```

## 📖 Folder Overview

| Folder / File              | Purpose                                                                                                                                                                      |
| -------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **backend/**               | Express.js backend application containing APIs, business logic, database access, file upload functionality, and integrations with MinIO and Vault.                           |
| **frontend/**              | React application built with Vite. Uses a multi-stage Docker build to generate a production build served by Nginx.                                                           |
| **nginx/**                 | Public-facing Nginx reverse proxy responsible for routing requests to the frontend, backend, and MinIO. This is the only service exposed to the outside world in production. |
| **vault/**                 | Contains the initialization script that automatically configures HashiCorp Vault with the required secrets during startup.                                                   |
| **docker-compose.yml**     | Production Docker Compose configuration that uses optimized images, Gateway Nginx, internal networking, and production-ready settings.                                       |
| **docker-compose.dev.yml** | Development Docker Compose configuration with bind mounts, Vite development server, exposed services, and hot reloading for local development.                               |
| **build-and-push.sh**      | Helper script that builds Docker images and pushes them to Docker Hub.                                                                                                       |
| **.env**                   | Stores environment variables used by Docker Compose and the application.                                                                                                     |
| **README.md**              | Project documentation and Docker learning guide.                                                                                                                             |

> **Note**
>
> This repository intentionally includes separate Dockerfiles and Docker Compose configurations for **Development** and **Production** to demonstrate how containerized applications are typically deployed in real-world environments.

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

---

# 🧑‍💻 Development Environment (`docker-compose.dev.yml`)

The development Compose file is optimized for **developer productivity** rather than performance.

Instead of using pre-built production images, it builds the application from source and mounts your local code into the containers.

This enables features such as:

- ✅ Hot Reloading
- ✅ Live Code Changes
- ✅ Easier Debugging
- ✅ Direct Access to Services
- ✅ Faster Development Cycle

---

## Development Architecture

```text
                     Browser
                         │
                         ▼
                React Vite Dev Server
                    (Port 5173)
                         │
                API Requests (/api)
                         │
                         ▼
                 Express Backend
                    (Port 3000)
                  ┌──────┼──────┐
                  ▼      ▼      ▼
             PostgreSQL MinIO  Vault
```

Unlike production, there is **no Gateway Nginx** or **Frontend Nginx**.

The React application runs using Vite's development server, which provides hot module replacement (HMR) for an improved development experience.

---

## Development Features

| Feature           | Purpose                                                         |
| ----------------- | --------------------------------------------------------------- |
| `Dockerfile.dev`  | Uses development dependencies and starts the development server |
| Bind Mounts       | Synchronizes local source code with the container               |
| Vite Dev Server   | Enables Hot Module Replacement (HMR)                            |
| Exposed Ports     | Allows direct access to Backend, Database, MinIO, and Vault     |
| Local Image Build | Builds images directly from your source code                    |

---

## Running the Development Environment

Build and start all containers:

```bash
docker compose -f docker-compose.dev.yml up --build
```

Run in detached mode:

```bash
docker compose -f docker-compose.dev.yml up -d --build
```

Stop all containers:

```bash
docker compose -f docker-compose.dev.yml down
```

Stop and remove volumes:

```bash
docker compose -f docker-compose.dev.yml down -v
```

View logs:

```bash
docker compose -f docker-compose.dev.yml logs
```

Follow logs:

```bash
docker compose -f docker-compose.dev.yml logs -f backend
```

Restart a service:

```bash
docker compose -f docker-compose.dev.yml restart backend
```

Open a shell inside the backend container:

```bash
docker compose -f docker-compose.dev.yml exec backend sh
```

---

## Development Ports

| Service         | Port |
| --------------- | ---- |
| Frontend (Vite) | 5173 |
| Backend API     | 3000 |
| PostgreSQL      | 5432 |
| MinIO API       | 9000 |
| MinIO Console   | 9001 |
| Vault           | 8200 |

These ports are intentionally exposed to simplify local development and debugging.

---

## Why Use Bind Mounts?

Development uses bind mounts to synchronize your local files with the running container.

```yaml
volumes:
  - ./backend:/app
  - /app/node_modules
```

Whenever you modify your source code:

```text
Save File
     │
     ▼
Local Directory
     │
     ▼
Container Filesystem
     │
     ▼
Application Reloads
```

This avoids rebuilding the Docker image after every code change.

---

## Why Use `Dockerfile.dev`?

The development Dockerfiles differ from the production Dockerfiles.

Development images:

- Install development dependencies
- Start the Vite development server
- Support hot reloading
- Prioritize developer productivity

Production images:

- Use multi-stage builds
- Contain only production dependencies
- Serve optimized static assets
- Produce smaller and more secure images

---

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

This repository is designed to teach Docker using a real-world full-stack application. The following concepts are demonstrated throughout the project.

---

## 1. Docker Images

A **Docker Image** is a read-only blueprint used to create containers. It contains everything required to run an application, including the operating system, runtime, dependencies, source code, and startup commands.

### In this repository

```
backend/Dockerfile
frontend/Dockerfile
frontend/Dockerfile.dev
gateway/Dockerfile
```

### Concepts you'll learn

- Base Images
- Layer Caching
- Multi-stage Builds
- COPY
- RUN
- WORKDIR
- CMD
- EXPOSE

### Build an Image

```bash
docker build -t backend ./backend
```

---

## 2. Containers

A **Container** is a running instance of a Docker Image.

Unlike Virtual Machines, containers share the host operating system kernel, making them lightweight and fast to start.

### Useful Commands

```bash
docker ps

docker ps -a

docker logs <container>

docker exec -it <container> sh

docker inspect <container>

docker stats
```

### In this project

Running the application starts multiple containers:

- Gateway Nginx
- Frontend
- Backend
- PostgreSQL
- MinIO
- Vault
- Vault Init

---

## 3. Dockerfiles

A **Dockerfile** contains the instructions required to build a Docker Image.

Example instructions used in this project:

```dockerfile
FROM
WORKDIR
COPY
RUN
EXPOSE
CMD
```

Development and Production use different Dockerfiles to optimize the developer experience and final image size.

---

## 4. Multi-stage Builds

The Frontend uses a **Multi-stage Docker Build**.

```text
Node Image
     │
     ▼
Build React Application
     │
     ▼
Copy Build Files
     │
     ▼
Nginx Image
```

### Benefits

- Smaller images
- Faster deployments
- No development dependencies in production
- Improved security

---

## 5. Docker Networks

Docker Compose automatically creates a private bridge network.

Every container can communicate with every other container using its **service name**.

Instead of using

```text
localhost
```

containers communicate using

```text
backend
frontend
db
minio
vault
nginx-gateway
```

Example

```env
DB_HOST=db
```

Docker automatically resolves **db** to the PostgreSQL container using its internal DNS.

---

## 6. Docker Volumes

Containers are ephemeral.

Deleting a container removes everything stored inside the container filesystem.

Named Volumes allow data to survive container deletion.

### Without Volume

```text
Delete Container
        │
        ▼
Data Lost
```

### With Named Volume

```text
Delete Container
        │
        ▼
Data Persists
```

### Volumes used

- PostgreSQL Data
- MinIO Data
- Vault Data

### Useful Commands

```bash
docker volume ls

docker volume inspect <volume>

docker volume rm <volume>
```

---

## 7. Bind Mounts

Development uses **Bind Mounts** to synchronize your local source code with the running container.

```yaml
volumes:
  - ./backend:/app
  - ./frontend:/app
```

### Benefits

- Live Reload
- Instant Code Changes
- Faster Development
- No Image Rebuild Required

Production images do **not** use Bind Mounts.

---

## 8. Environment Variables

Configuration is injected using the `.env` file.

Examples:

```text
DB_HOST

DB_PORT

S3_ENDPOINT

VAULT_ADDR

VAULT_TOKEN
```

Docker Compose automatically passes these values into the appropriate containers.

This avoids hardcoding configuration inside the application.

---

## 9. Health Checks

Health Checks allow Docker to determine whether a container is actually ready to serve requests.

Example

```yaml
healthcheck:
  test: ["CMD-SHELL", "pg_isready -U postgres"]
```

### Without Health Checks

```text
Backend Starts
      │
      ▼
Database Not Ready
      │
      ▼
Application Crash
```

### With Health Checks

```text
Database Starts
      │
      ▼
Database Becomes Healthy
      │
      ▼
Backend Starts
```

---

## 10. depends_on

`depends_on` controls the startup order of services.

Basic example

```yaml
depends_on:
  - db
```

Recommended approach

```yaml
depends_on:
  db:
    condition: service_healthy
```

This ensures the Backend starts only after PostgreSQL has passed its health check.

---

## 11. Reverse Proxy (Nginx)

This project demonstrates a production-style architecture using **two Nginx servers**.

### Nginx Gateway

Responsible for:

- Reverse Proxy
- Request Routing
- Single Public Entry Point
- Forwarding Requests

### Frontend Nginx

Responsible for:

- Serving the React Build
- SPA Routing
- Static Assets
- Browser Caching

### Request Flow

```text
Browser
    │
    ▼
Nginx Gateway
    │
 ┌──┼─────────────┐
 ▼  ▼             ▼
Frontend      Backend      MinIO
```

---

## 12. EXPOSE vs Ports

One of the most common Docker interview questions.

### EXPOSE

```dockerfile
EXPOSE 3000
```

- Documentation for the image
- Indicates the application listens on this port
- Does **not** publish the port to the host

### ports

```yaml
ports:
  - "3000:3000"
```

- Publishes the container port to the host
- Allows external access

In production, only the **Gateway Nginx** publishes ports to the host.

---

## 13. CMD vs ENTRYPOINT

### CMD

Defines the default command to execute when the container starts.

Example

```dockerfile
CMD ["npm", "start"]
```

### ENTRYPOINT

Defines the executable that always runs.

In this repository, `vault-init` uses an entrypoint script to initialize Vault before the backend starts.

---

## 14. Development vs Production

Development focuses on productivity.

- Bind Mounts
- Live Reload
- Exposed Services
- Vite Development Server

Production focuses on reliability and security.

- Multi-stage Builds
- Internal Networking
- Reverse Proxy
- Optimized Images
- No Source Code Mounted
- Only Gateway Nginx Exposed

---

---

# 📄 Docker Compose Explained

Docker Compose allows you to define and manage a multi-container application using a single YAML file.

Instead of starting each container manually, Docker Compose creates the network, volumes, and containers automatically.

This project uses two Compose files:

- **docker-compose.dev.yml** → Development environment
- **docker-compose.yml** → Production environment

---

## services

The `services` section defines all the containers that make up the application.

Example

```yaml
services:
  frontend:
  backend:
  db:
  minio:
  vault:
```

Each service runs in its own isolated container but can communicate with other services through Docker's internal network.

---

## build

The `build` property tells Docker Compose to build an image from a Dockerfile.

Example

```yaml
build:
  context: ./backend
```

or

```yaml
build:
  context: ./frontend
  dockerfile: Dockerfile.dev
```

### Used In

Development environment where images are rebuilt from local source code.

---

## image

The `image` property tells Docker Compose to use an existing Docker image instead of building one locally.

Example

```yaml
image: shivamthaker369/docker-volume-backend:latest
```

### Used In

Production environment where pre-built images are pulled from Docker Hub.

---

## ports

Maps a host port to a container port.

```yaml
ports:
  - "3000:3000"
```

```
Host:3000
     │
     ▼
Container:3000
```

### Development

Backend, PostgreSQL, MinIO, and Vault expose ports for debugging.

### Production

Only the **Gateway Nginx** exposes a port to the host.

All other services remain internal.

---

## expose

`expose` makes a port available **only to other containers** on the Docker network.

```yaml
expose:
  - "3000"
```

Unlike `ports`, it does **not** publish the port to the host machine.

> **Note:** This project relies on Docker's internal networking and does not require `expose`, as containers can already communicate using their service names.

---

## environment

Passes environment variables into a container.

Example

```yaml
environment:
  - DB_HOST=db
  - PORT=3000
```

Environment variables allow configuration without changing application code.

---

## env_file

Loads environment variables from a file.

Example

```yaml
env_file:
  - .env
```

This keeps sensitive configuration separate from the Compose file.

---

## volumes

Mounts persistent storage or local directories.

### Named Volume

```yaml
volumes:
  - pgdata:/var/lib/postgresql/data
```

Used to persist database files.

### Bind Mount

```yaml
volumes:
  - ./backend:/app
```

Used during development for live code synchronization.

---

## depends_on

Controls container startup order.

Basic example

```yaml
depends_on:
  - db
```

Recommended approach

```yaml
depends_on:
  db:
    condition: service_healthy
```

This ensures the Backend starts only after PostgreSQL has passed its health check.

---

## healthcheck

Checks whether a service is actually ready.

Example

```yaml
healthcheck:
  test: ["CMD-SHELL", "pg_isready -U postgres"]
  interval: 5s
  timeout: 5s
  retries: 5
```

Without health checks, dependent services may start before required services are available.

---

## restart

Defines what Docker should do if a container exits unexpectedly.

Example

```yaml
restart: always
```

Common options

| Policy           | Description                                          |
| ---------------- | ---------------------------------------------------- |
| `no`             | Never restart the container.                         |
| `always`         | Always restart the container.                        |
| `on-failure`     | Restart only when the container exits with an error. |
| `unless-stopped` | Restart unless the container is manually stopped.    |

---

## pull_policy

Controls when Docker pulls an image.

Example

```yaml
pull_policy: always
```

Useful for ensuring the latest image is used in production.

---

## deploy

Defines resource limits and reservations.

Example

```yaml
deploy:
  resources:
    limits:
      cpus: "1.00"
      memory: 512M
```

This prevents containers from consuming excessive CPU or memory.

> **Note:** Resource limits under `deploy` are fully supported by Docker Swarm. In standalone Docker Compose, support depends on the Compose implementation and version.

---

## networks

Docker Compose automatically creates a bridge network for all services.

Every service can communicate using its service name.

Example

```
backend → db

backend → minio

gateway → frontend

gateway → backend
```

No manual IP configuration is required.

---

# ⚖ Development vs Production

| Feature               | Development              | Production                           |
| --------------------- | ------------------------ | ------------------------------------ |
| Compose File          | `docker-compose.dev.yml` | `docker-compose.yml`                 |
| Dockerfile            | `Dockerfile.dev`         | `Dockerfile`                         |
| Frontend              | Vite Dev Server          | Nginx                                |
| Gateway Nginx         | ❌                       | ✅                                   |
| Frontend Nginx        | ❌                       | ✅                                   |
| Build Source          | Local Source Code        | Docker Hub Images / Production Build |
| Hot Reload            | ✅                       | ❌                                   |
| Bind Mounts           | ✅                       | ❌                                   |
| Live Reload           | ✅                       | ❌                                   |
| Backend Port Exposed  | ✅                       | ❌                                   |
| Database Port Exposed | ✅                       | ❌                                   |
| MinIO Console         | ✅                       | ❌                                   |
| Vault UI              | ✅                       | ❌                                   |
| Multi-stage Builds    | ❌                       | ✅                                   |
| Optimized Images      | ❌                       | ✅                                   |

---

# 🧪 Hands-on Experiments

These exercises will help you understand Docker concepts by observing container behavior.

## Experiment 1 – Container Persistence

Stop and remove all containers.

```bash
docker compose down
```

Start the application again.

```bash
docker compose up
```

### Observe

- Containers are recreated.
- PostgreSQL data persists because it uses a named volume.
- Application state survives container recreation.

---

## Experiment 2 – Volume Persistence

Remove containers **and** volumes.

```bash
docker compose down -v
```

### Observe

- PostgreSQL database is recreated.
- MinIO storage is emptied.
- Vault data is lost.
- Named volumes are deleted.

---

## Experiment 3 – Inspect Docker Network

```bash
docker network ls

docker network inspect <network-name>
```

Observe:

- Connected containers
- Internal DNS names
- Automatically assigned IP addresses

---

## Experiment 4 – Inspect Volumes

```bash
docker volume ls

docker volume inspect <volume-name>
```

Observe where Docker stores persistent data on the host.

---

## Experiment 5 – View Logs

```bash
docker compose logs

docker compose logs backend

docker compose logs gateway

docker compose logs db
```

Observe how logs from different containers help diagnose issues.

---

## Experiment 6 – Enter a Running Container

```bash
docker compose exec backend sh
```

Explore the filesystem.

```text
/app

/app/uploads

node_modules
```

Repeat the same for the database and frontend containers.

---

# 🛠 Useful Docker Commands

## Docker Compose

```bash
docker compose up
docker compose up -d
docker compose down
docker compose down -v
docker compose stop
docker compose restart
docker compose build
docker compose pull
docker compose logs
docker compose logs -f
docker compose exec backend sh
```

## Development

```bash
docker compose -f docker-compose.dev.yml up --build

docker compose -f docker-compose.dev.yml down

docker compose -f docker-compose.dev.yml logs

docker compose -f docker-compose.dev.yml exec backend sh
```

## Images

```bash
docker images

docker image ls

docker image rm <image>

docker image prune
```

## Containers

```bash
docker ps

docker ps -a

docker stop <container>

docker start <container>

docker restart <container>

docker rm <container>
```

## Volumes

```bash
docker volume ls

docker volume inspect <volume>

docker volume rm <volume>
```

## Networks

```bash
docker network ls

docker network inspect <network>

docker network prune
```

## Monitoring

```bash
docker stats

docker system df
```

## Cleanup

```bash
docker system prune

docker system prune -a
```

> **Tip:** Avoid using `docker system prune -a` on a machine that contains important Docker images or containers, as it removes all unused resources.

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
