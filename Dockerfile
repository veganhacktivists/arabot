FROM node:24.22-trixie-slim AS base
ENV PNPM_HOME="/pnpm"
ENV PATH="$PNPM_HOME:$PATH"
RUN corepack enable
WORKDIR /app
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc ./

FROM base AS prod-deps
RUN --mount=type=cache,id=pnpm,target=/pnpm/store pnpm install --prod --frozen-lockfile

FROM base AS build
RUN --mount=type=cache,id=pnpm,target=/pnpm/store pnpm install --frozen-lockfile
COPY . .
RUN pnpm exec prisma generate
RUN pnpm run build

FROM node:24.22-trixie-slim
# openssl lets Prisma detect the OpenSSL version for its engines.
# tini forwards SIGTERM to node, which ignores it when it runs as PID 1.
RUN apt-get update \
  && apt-get install -y --no-install-recommends openssl tini curl ca-certificates \
  && rm -rf /var/lib/apt/lists/*

ENV NODE_ENV=production
ENV PATH="/app/node_modules/.bin:$PATH"
WORKDIR /app

COPY --from=prod-deps /app/node_modules ./node_modules
COPY --from=build /app/node_modules/.prisma ./node_modules/.prisma
COPY --from=build /app/dist ./dist
COPY package.json ./
COPY prisma ./prisma

USER node
ENTRYPOINT ["tini", "--"]
CMD ["sh", "-c", "prisma migrate deploy && exec node dist/index.js"]
