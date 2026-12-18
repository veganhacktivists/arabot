#!/usr/bin/env bash
# Builds the production image and starts the bot against throwaway Postgres
# and Redis containers. Without a real Discord token the bot cannot log in, so
# the test passes when migrations apply and the bot gets as far as Discord
# rejecting the dummy token.
set -euo pipefail

IMAGE="${IMAGE:-arabot:smoke-test}"
EXPECTED_NODE_VERSION="v24.22."
NETWORK="arabot-smoke-test"
POSTGRES_CONTAINER="arabot-smoke-postgres"
REDIS_CONTAINER="arabot-smoke-redis"
BOT_CONTAINER="arabot-smoke-bot"

cleanup() {
  docker rm -f "$BOT_CONTAINER" "$POSTGRES_CONTAINER" "$REDIS_CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

cd "$(dirname "$0")/.."
cleanup

docker build -t "$IMAGE" .

node_version="$(docker run --rm --entrypoint node "$IMAGE" --version)"
if [[ "$node_version" != "$EXPECTED_NODE_VERSION"* ]]; then
  fail "expected Node ${EXPECTED_NODE_VERSION}x, got ${node_version}"
fi
echo "OK: Node ${node_version}"

if ! docker run --rm --entrypoint sh "$IMAGE" -c 'test -f dist/index.js && grep -q "model User" node_modules/.prisma/client/schema.prisma'; then
  fail "compiled bot or generated Prisma client missing from the image"
fi
echo "OK: dist/index.js and generated Prisma client present"

docker network create "$NETWORK" >/dev/null
docker run -d --name "$POSTGRES_CONTAINER" --network "$NETWORK" \
  -e POSTGRES_USER=arabot -e POSTGRES_PASSWORD=arabot -e POSTGRES_DB=arabot \
  postgres:16 >/dev/null
docker run -d --name "$REDIS_CONTAINER" --network "$NETWORK" redis:7 >/dev/null

for attempt in $(seq 1 30); do
  if docker exec "$POSTGRES_CONTAINER" pg_isready -U arabot -d arabot >/dev/null 2>&1; then
    break
  fi
  if [[ "$attempt" == 30 ]]; then
    fail "Postgres did not become ready"
  fi
  sleep 1
done

docker run -d --name "$BOT_CONTAINER" --network "$NETWORK" \
  -e DATABASE_URL="postgresql://arabot:arabot@${POSTGRES_CONTAINER}:5432/arabot" \
  -e REDIS_HOST="$REDIS_CONTAINER" -e REDIS_PORT=6379 \
  -e DEFAULT_PREFIX='?' -e DISCORD_TOKEN=not-a-real-token \
  "$IMAGE" >/dev/null

for attempt in $(seq 1 120); do
  if [[ "$(docker inspect -f '{{.State.Running}}' "$BOT_CONTAINER")" == "false" ]]; then
    break
  fi
  if [[ "$attempt" == 120 ]]; then
    docker logs "$BOT_CONTAINER" || true
    fail "bot did not exit within 120 seconds"
  fi
  sleep 1
done
exit_code="$(docker inspect -f '{{.State.ExitCode}}' "$BOT_CONTAINER")"
logs="$(docker logs "$BOT_CONTAINER" 2>&1)"
echo "$logs"

if [[ "$logs" != *"All migrations have been successfully applied"* ]]; then
  fail "Prisma migrations did not apply"
fi
echo "OK: Prisma migrations applied"

if [[ "$logs" == *"Cannot find module"* ]]; then
  fail "a module is missing from the image"
fi

# Sapphire loads every command and listener before it sends the token to Discord.
if [[ "$logs" != *"An invalid token was provided"* ]]; then
  fail "bot did not reach the Discord login (exit code ${exit_code})"
fi
echo "OK: bot started and Discord rejected the dummy token (exit code ${exit_code})"
