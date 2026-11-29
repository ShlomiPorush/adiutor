# syntax=docker/dockerfile:1
# Adiutor: API, MCP and (later) the built UI in one bundle. Build context: repository root.

FROM node:26.13.1-bookworm-slim AS build
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0
# Node 25 and later no longer ship corepack; it reads the pnpm version from "packageManager".
RUN npm install --global corepack@0.36.0 && corepack enable
WORKDIR /src
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile
COPY tsconfig.json ./
COPY config config
COPY src src
RUN pnpm run build

# The bundle needs no node_modules. Runs as node on a read-only root file system; every piece of state lives in
# PostgreSQL, and only the drain marker is written, to /tmp.
FROM node:26.13.1-bookworm-slim
ARG VERSION=dev
ENV NODE_ENV=production \
    ADIUTOR_VERSION=${VERSION} \
    PORT=8080 \
    MIGRATIONS_DIR=drizzle
WORKDIR /app
COPY --from=build /src/dist ./dist
COPY drizzle ./drizzle
# The agent skill, served at /agents/skill/ with the public URL and its version filled in (oauth/skill.ts).
COPY skill/adiutor ./skill/adiutor
USER node
EXPOSE 8080
# docker rollout runs this in the old container before it stops it: the health check then fails (src/server/health.ts),
# so Traefik stops routing to it while it finishes its open requests. Three failed checks 10 s apart take about 36 s;
# scripts/lib/common.sh (check_image_contract) holds these values together.
LABEL docker-rollout.pre-stop-hook="touch /tmp/drain && sleep 45"
HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=3 CMD ["node", "dist/server/healthcheck.js"]
CMD ["node", "dist/server/index.js"]
