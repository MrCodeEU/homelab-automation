#!/usr/bin/env bash
# Break-glass LAN access from this laptop (ziti/tofu/lan-breakglass.tf,
# docs/BREAKGLASS.md "LAN access over Ziti"): the identity
# laptop-lan-breakglass reaches every address and port of the home LAN
# 192.168.50.0/24. It is kept outside the tunneler's identity dir, so the
# tunneler does not load it, and is moved in only while it is switched on.
# Every login is an ntfy alarm (roles::ziti_notify).
#
#   scripts/ziti-lan-breakglass.sh enroll [--reenroll]   once, needs SSH to mljr
#   scripts/ziti-lan-breakglass.sh on                    LAN reachable over Ziti
#   scripts/ziti-lan-breakglass.sh off                   back to normal
#   scripts/ziti-lan-breakglass.sh status
#
# Switch it off at home: while on, every LAN address goes through Ziti.
# on/off restart ziti-edge-tunnel.service, which drops open Ziti
# connections for a few seconds. Run it yourself: it uses sudo, and the
# enrolment token is a credential.
# Remote commands are built locally on purpose (constants), hence SC2029.
# shellcheck disable=SC2029
set -euo pipefail

NAME=laptop-lan-breakglass
DIR=/var/lib/ziti-edge-tunnel
PARKED=$DIR/breakglass
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QUADLET="$REPO/ziti/laptop/ziti-edge-tunnel.container"
CTRL_HOST=${ZITI_CTRL_SSH:-root@mljr.ziti}

die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
usage="usage: $0 enroll [--reenroll] | on | off | status"

zcli() {
  ssh "$CTRL_HOST" "set -a; . /opt/ziti-controller/.env; set +a
    docker exec ziti-controller ziti edge login localhost:8440 -u admin -p \"\$ZITI_ADMIN_PASSWORD\" -y >/dev/null
    docker exec ziti-controller ziti $*"
}

restart_tunnel() {
  sudo systemctl restart ziti-edge-tunnel.service
  sleep 5
  systemctl is-active --quiet ziti-edge-tunnel.service || die "ziti-edge-tunnel.service did not start; sudo journalctl -u ziti-edge-tunnel -n 50"
}

state() {
  if sudo test -s "$DIR/$NAME.json"; then echo on
  elif sudo test -s "$PARKED/$NAME.json"; then echo off
  else echo "not enrolled"
  fi
}

enroll() {
  local reenroll=$1 id enrolled jwt image
  "$(dirname "${BASH_SOURCE[0]}")/opk-ready.sh"
  [ -s "$QUADLET" ] || die "missing $QUADLET"
  sudo -v
  [ "$(state)" = "not enrolled" ] || $reenroll || die "$NAME is already enrolled here; rerun with --reenroll"
  id=$(zcli "edge list identities 'name=\"$NAME\"' -j" | jq -r '.data[0].id // empty')
  [ -n "$id" ] || die "identity $NAME not found; it comes from ziti/tofu/lan-breakglass.tf"
  enrolled=$(zcli "edge list authenticators 'identity=\"$id\"' -j" | jq -r '.data | length')
  if [ "$enrolled" != "0" ] || $reenroll; then
    $reenroll || die "$NAME is enrolled elsewhere; rerun with --reenroll to replace it"
    say "Dropping the old certificate and enrolment of $NAME"
    zcli "edge delete authenticators where 'identity=\"$id\"'" >/dev/null || true
    zcli "edge delete enrollments where 'identity=\"$id\"'" >/dev/null || true
  fi
  # The enrollments filter has no `method` field: pick the ott one here.
  jwt=$(zcli "edge list enrollments 'identity=\"$id\"' -j" | jq -r '[.data[] | select(.method == "ott")][0].jwt // empty')
  if [ -z "$jwt" ]; then
    zcli "edge create enrollment ott $NAME -o /tmp/$NAME.jwt" >/dev/null
    ssh "$CTRL_HOST" "docker exec ziti-controller rm -f /tmp/$NAME.jwt"
    jwt=$(zcli "edge list enrollments 'identity=\"$id\"' -j" | jq -r '[.data[] | select(.method == "ott")][0].jwt // empty')
  fi
  [ -n "$jwt" ] || die "no one-time token for $NAME"

  say "Enrolling $NAME (parked, switched off)"
  sudo install -d -m 700 "$PARKED"
  sudo rm -f "$DIR/$NAME.json" "$PARKED/$NAME.json"
  printf '%s' "$jwt" | sudo tee "$PARKED/$NAME.jwt" >/dev/null
  unset jwt
  sudo chmod 600 "$PARKED/$NAME.jwt"
  image=$(sed -n 's/^Image=//p' "$QUADLET")
  if ! sudo podman run --rm --security-opt label=disable -v "$DIR:/ziti-edge-tunnel" \
      --entrypoint ziti-edge-tunnel "$image" \
      enroll --jwt "/ziti-edge-tunnel/breakglass/$NAME.jwt" --identity "/ziti-edge-tunnel/breakglass/$NAME.json" >/dev/null; then
    sudo rm -f "$PARKED/$NAME.jwt"
    die "enrolment failed"
  fi
  sudo rm -f "$PARKED/$NAME.jwt"
  sudo chmod 600 "$PARKED/$NAME.json"
  say "Enrolled and off. Switch on when needed: $0 on"
}

case "${1:-}" in
  enroll)
    case "${2:-}" in
      '') enroll false ;;
      --reenroll) enroll true ;;
      *) die "$usage" ;;
    esac
    ;;
  on)
    [ "$(state)" = off ] || die "$NAME is $(state)"
    sudo mv "$PARKED/$NAME.json" "$DIR/$NAME.json"
    restart_tunnel
    say "ON: 192.168.50.0/24 goes through Ziti (ntfy alarm sent). Switch off afterwards: $0 off"
    ;;
  off)
    [ "$(state)" = on ] || die "$NAME is $(state)"
    sudo install -d -m 700 "$PARKED"
    sudo mv "$DIR/$NAME.json" "$PARKED/$NAME.json"
    restart_tunnel
    say "OFF"
    ;;
  status) echo "$NAME: $(state)" ;;
  *) die "$usage" ;;
esac
