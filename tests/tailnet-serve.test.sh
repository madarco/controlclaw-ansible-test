#!/bin/bash
# Tests the Caddyfiles for Remote access with Tailscale on a self-hosted console (controlclaw
# apps/saas/docs/features/tailscale.md): the Tailscale Serve site, on a Unix socket, and the
# forwarded-header trust on that socket are rendered only on the box container image when the console
# set cc_tailnet_serve. A VM renders exactly main's files whatever the var says, and so does a
# container box without the var (the cloud, and any box the console did not ask for it). The Serve
# site has the pages a person opens and none of the control plane's routes. Every file rendered is
# checked with `caddy validate` (the role's Caddy version).
#
#   bash tests/tailnet-serve.test.sh          runs itself in throwaway containers (needs docker)
#   bash tests/tailnet-serve.test.sh --here   renders on this machine, as root. ONLY in that container.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
CADDY_VERSION="$(sed -n 's/^caddy_version: "\(.*\)"$/\1/p' "$REPO/roles/controlclaw/defaults/main.yml")"
if [ "${1:-}" != "--here" ]; then
  docker build --platform linux/amd64 -q -t cc-rust-runtime-test "$HERE/rust-runtime" >/dev/null || exit 1
  MAIN="$(mktemp -d)"; OUT="$(mktemp -d)"; trap 'rm -rf "$MAIN" "$OUT"' EXIT
  git -C "$REPO" archive origin/main roles/controlclaw/templates | tar -x -C "$MAIN"
  docker run --platform linux/amd64 --rm -v "$REPO:/repo:ro" -v "$MAIN:/main:ro" -v "$OUT:/out" cc-rust-runtime-test bash /repo/tests/tailnet-serve.test.sh --here || exit 1
  # Every rendered file, through the role's Caddy. The image runs as root; the folder of the socket
  # need not exist: validate loads the config and listens on nothing.
  fails=0
  for f in "$OUT"/*/Caddyfile*; do
    if docker run --rm -v "$f:/etc/caddy/Caddyfile:ro" "caddy:$CADDY_VERSION" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>"$OUT/validate.log"; then
      echo "ok    caddy validate ${f#"$OUT"/}"
    else
      echo "FAIL  caddy validate ${f#"$OUT"/}"; sed 's/^/      /' "$OUT/validate.log" | tail -5; fails=$((fails + 1))
    fi
  done
  exit $((fails > 0))
fi
[ -f /.dockerenv ] || { echo "run without --here: this writes /etc/controlclaw"; exit 2; }

fails=0
pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); grep -q 'failed=0' /tmp/play.log || tail -25 /tmp/play.log | sed 's/^/      /'; }
getent group caddy >/dev/null || groupadd caddy
D=/repo/tests/console-private
render() { # name, then -e args: the three Caddyfiles into /out/<name>
  local name=$1; shift
  (cd $D && ansible-playbook -i localhost, play.yml "$@" > /tmp/play.log 2>&1) || return 1
  mkdir -p "/out/$name" && cp /tmp/Caddyfile /tmp/Caddyfile-mitm /tmp/Caddyfile-gbrain "/out/$name/"
}
vm() { rm -rf /etc/controlclaw; mkdir -p /etc/controlclaw; }
container() { vm; printf 'ANSIBLE_COMMIT=abc\nRELEASE=1.59.0\nIMAGE=container\n' > /etc/controlclaw/base-image; }
serve_bits() { grep -lE 'pages\.sock|trusted_proxies_unix' "/out/$1"/Caddyfile* 2>/dev/null; }

vm
if render main -e templates_from=/main/roles/controlclaw/templates -e '{"box_role":"openclaw"}'; then pass "main's templates render"; else fail "main's templates render"; fi

# A VM: the var changes nothing, byte for byte.
vm
if render vm-on -e '{"box_role":"openclaw","cc_tailnet_serve":true}' && [ -z "$(serve_bits vm-on)" ] \
  && cmp -s /out/main/Caddyfile /out/vm-on/Caddyfile && cmp -s /out/main/Caddyfile-mitm /out/vm-on/Caddyfile-mitm; then
  pass "a VM with cc_tailnet_serve: main's Caddyfiles, byte for byte"
else fail "a VM with cc_tailnet_serve: main's Caddyfiles, byte for byte"; diff /out/main/Caddyfile /out/vm-on/Caddyfile | head -20; diff /out/main/Caddyfile-mitm /out/vm-on/Caddyfile-mitm | head -20; fi

# A container box the console did not ask: no Serve site, no forwarded-header trust, main's files.
container
render main-container -e templates_from=/main/roles/controlclaw/templates -e '{"box_role":"openclaw"}'
if render container-off -e '{"box_role":"openclaw"}' && [ -z "$(serve_bits container-off)" ] \
  && cmp -s /out/main-container/Caddyfile /out/container-off/Caddyfile && cmp -s /out/main-container/Caddyfile-mitm /out/container-off/Caddyfile-mitm; then
  pass "a container box without cc_tailnet_serve: no Serve site, no trust"
else fail "a container box without cc_tailnet_serve: no Serve site, no trust"; serve_bits container-off; fi

# A container box the console asked: the Serve site on the socket, in both Caddyfiles; the trust on
# Unix sockets only, in the agent's only.
container
if render container-on -e '{"box_role":"openclaw","cc_tailnet_serve":true}' \
  && grep -q 'bind unix//run/controlclaw-serve/pages.sock|0600' /out/container-on/Caddyfile \
  && grep -q 'bind unix//run/controlclaw-serve/pages.sock|0600' /out/container-on/Caddyfile-mitm \
  && grep -q 'trusted_proxies_unix' /out/container-on/Caddyfile \
  && ! grep -q 'trusted_proxies_unix' /out/container-on/Caddyfile-mitm \
  && ! grep -qE 'trusted_proxies (static|private)' /out/container-on/Caddyfile /out/container-on/Caddyfile-mitm \
  && [ "$(grep -c 'request_header Host {http.request.header.X-Forwarded-Host}' /out/container-on/Caddyfile)" = 1 ] \
  && [ "$(grep -c 'request_header Host {http.request.header.X-Forwarded-Host}' /out/container-on/Caddyfile-mitm)" = 1 ] \
  && ! grep -qE ':8445|127\.0\.0\.1:8445' /out/container-on/Caddyfile*; then
  pass "a container box with cc_tailnet_serve: the Serve site on its socket, trust on Unix sockets only"
else fail "a container box with cc_tailnet_serve: the Serve site on its socket, trust on Unix sockets only"; fi

# The Serve site: pages only. Everything after its `bind` line is that site (it is the last one
# before the widget sandbox, if any): no control-plane route, no disk unlock, no webhook, no phone.
site() { awk '/bind unix\/\/run\/controlclaw-serve/{on=1} on' "$1" | awk '/^# The OpenClaw widget sandbox/{exit} {print}'; }
if site /out/container-on/Caddyfile | grep -q '/__cc/\*' \
  && ! site /out/container-on/Caddyfile | grep -qE 'handle /__cc/agent/|handle /__cc/disk/' \
  && ! site /out/container-on/Caddyfile-mitm | grep -qE '/hook|/phone-stream|/__cc/disk'; then
  pass "the Serve site has the pages and none of the control plane's routes"
else fail "the Serve site has the pages and none of the control plane's routes"; fi

exit $((fails > 0))
