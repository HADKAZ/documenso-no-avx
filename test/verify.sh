#!/usr/bin/env bash
# Runs the image's Node.js under QEMU user-mode emulation with CPU models that lack AVX,
# so you can prove the image works on such hardware from any (AVX-capable) build machine.
#
#   ./test/verify.sh [image] [cpu models...]
#   ./test/verify.sh documenso-noavx:v2.23.1                 # qemu64 + Westmere
#   ./test/verify.sh documenso/documenso:v2.23.1             # shows the upstream image failing
#
# CPU models: qemu64 = x86-64-v1 (no SSE4.2/POPCNT/AVX, like Proxmox "kvm64"),
#             Westmere = x86-64-v2 (SSE4.2, no AVX).
set -uo pipefail

IMAGE="${1:-documenso-noavx:v2.23.1}"
shift || true
CPUS=("${@:-qemu64}")
[ $# -eq 0 ] && CPUS=(qemu64 Westmere)

HERE="$(cd "$(dirname "$0")" && pwd)"
QEMU_DIR="${QEMU_DIR:-$HERE/.qemu}"
QEMU="$QEMU_DIR/qemu-x86_64-static"

if [ ! -x "$QEMU" ]; then
  echo ">> fetching a static qemu-x86_64 (from Debian's qemu-user-static) into $QEMU_DIR"
  mkdir -p "$QEMU_DIR"
  docker run --rm -v "$QEMU_DIR:/out" debian:trixie-slim sh -c \
    'apt-get update -qq && apt-get install -y -qq qemu-user-static >/dev/null && cp /usr/bin/qemu-x86_64-static /out/ && chown '"$(id -u):$(id -g)"' /out/qemu-x86_64-static' \
    || { echo "could not fetch qemu"; exit 2; }
fi

rc=0
for cpu in "${CPUS[@]}"; do
  echo
  echo "================ $IMAGE on emulated CPU: $cpu ================"

  echo "--- native module smoke test"
  docker run --rm --init -u 1001 -v "$QEMU_DIR:/qemu:ro" -v "$HERE:/test:ro" -w /app/apps/remix \
    --entrypoint /qemu/qemu-x86_64-static "$IMAGE" -cpu "$cpu" /usr/local/bin/node /test/smoke.mjs
  r=$?; [ $r -ne 0 ] && { echo "!! smoke test failed (exit $r$([ $r -eq 132 ] && echo ' = SIGILL, illegal instruction'))"; rc=1; }

  echo "--- server boot (no database: only checks that the process starts and answers HTTP)"
  docker run --rm --init -u 1001 -v "$QEMU_DIR:/qemu:ro" -w /app/apps/remix \
    -e NEXTAUTH_SECRET=x -e NEXT_PRIVATE_ENCRYPTION_KEY=0123456789abcdef0123456789abcdef \
    -e NEXT_PRIVATE_ENCRYPTION_SECONDARY_KEY=fedcba9876543210fedcba9876543210 \
    -e NEXT_PUBLIC_WEBAPP_URL=http://localhost:3000 \
    -e NEXT_PRIVATE_DATABASE_URL=postgres://x:x@127.0.0.1:1/x -e PORT=3000 -e HOSTNAME=0.0.0.0 \
    --entrypoint sh "$IMAGE" -c '
      /qemu/qemu-x86_64-static -cpu '"$cpu"' /usr/local/bin/node build/server/main.js > /tmp/server.log 2>&1 &
      pid=$!
      for i in $(seq 1 180); do
        if ! kill -0 $pid 2>/dev/null; then wait $pid; echo "!! server exited with code $?"; tail -20 /tmp/server.log; exit 1; fi
        code=$(wget -T 5 -S -O /dev/null http://127.0.0.1:3000/api/health 2>&1 | grep -o "HTTP/1.[01] [0-9]*" | tail -1 | cut -d" " -f2)
        if [ -n "$code" ]; then echo "server up after ~${i}s, /api/health -> HTTP $code"; kill $pid; exit 0; fi
        sleep 1
      done
      echo "!! server did not answer in time"; tail -20 /tmp/server.log; kill $pid; exit 1'
  [ $? -ne 0 ] && rc=1
done

echo
[ $rc -eq 0 ] && echo "ALL CHECKS PASSED for $IMAGE" || echo "SOME CHECKS FAILED for $IMAGE"
exit $rc
