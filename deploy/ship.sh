#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Puts built bundles on prod-zephyreader and restarts what runs there. Never touches
# /etc/zephyreader/*.env: the pipeline owns those.
#
# Launched (operator, 2026-11-24: "Launch all the zephyrex domains publicly, with the only sign in
# option as zephyrex authentik for now"). Per part: place the bundle, keeping what was there as
# <dir>.previous; try-restart the units, which starts nothing that is stopped (the pipeline owns
# enabling them, framework_app_enabled); check every enabled unit comes up, the client's /healthz
# answers, the server offers the `authentik` sign-in and starting one reaches the IdP; mark the
# parts that passed; on a failure, put both parts back from
# .previous, restart, and fail the deploy (SOP: Zephyrex Framework SaaS Launch; the same shape as
# Practice Interview's 6714f39).
#
# The restart is also what loads a changed server.env: the pipeline does not restart the units
# when it writes one (2026-12-03: the server started two seconds before its OIDC keys were written
# on 2026-11-25, and offered no sign-in until a restart).
#
# Usage: deploy/ship.sh <server bundle> <client bundle>
# Environment: ZEPHYREADER_DEPLOY_HOST, ZEPHYREADER_DEPLOY_USER, ZEPHYREADER_DEPLOY_KEY
#              (private key), ZEPHYREADER_DEPLOY_KNOWN_HOSTS (the pinned host key line).
set -euo pipefail

server=$(realpath "$1")
client=$(realpath "$2")
: "${ZEPHYREADER_DEPLOY_HOST:?}" "${ZEPHYREADER_DEPLOY_USER:?}" "${ZEPHYREADER_DEPLOY_KEY:?}" "${ZEPHYREADER_DEPLOY_KNOWN_HOSTS:?}"

secrets=$(mktemp -d)
trap 'rm -rf "$secrets"' EXIT
umask 077
printf '%s\n' "$ZEPHYREADER_DEPLOY_KEY" > "$secrets/key"
printf '%s\n' "$ZEPHYREADER_DEPLOY_KNOWN_HOSTS" > "$secrets/known_hosts"
# ServerAlive: a link that goes quiet fails the deploy in a minute instead of holding the runner
# to its deadline.
ssh_opts=(-i "$secrets/key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes
  -o "UserKnownHostsFile=$secrets/known_hosts" -o ConnectTimeout=15
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
target="$ZEPHYREADER_DEPLOY_USER@$ZEPHYREADER_DEPLOY_HOST"
units=(zephyreader-server zephyreader-client)
root=/srv/zephyreader

say() { echo "$(date -u +%H:%M:%SZ) $*"; }

# Fail fast, before anything changes, if prod-zephyreader cannot be reached at all.
if ! ssh "${ssh_opts[@]}" "$target" true; then
  echo "cannot reach $target over ssh; prod is unchanged" >&2
  exit 1
fi
remote() { ssh "${ssh_opts[@]}" "$target" "$@"; }
# --timeout: rsync gives up on a transfer that stalls; --info=stats1 says how much it moved.
sync() { rsync -a --delete --timeout=120 --info=stats1 -e "ssh ${ssh_opts[*]}" "$1/" "$target:$2/"; }

# Place one part. What was there is kept as <dir>.previous by hard links (cp -al: metadata only,
# quick on the guest's pool), which rsync's write-then-rename leaves untouched. Only a tree that
# passed a deploy (marked <dir>/.deployed) replaces a .previous that did: a half-placed tree left
# by a failed run never becomes the rollback (SOP 22071 step 7; Practice Interview lost its last
# good server bundle that way). An unmarked .previous (from before the marker) may be replaced.
place() {
  local bundle=$1 dir=$2
  if remote "[ -d $dir ] && { [ -f $dir/.deployed ] || [ ! -f $dir.previous/.deployed ]; }"; then
    say "$dir: keeping the current bundle as $dir.previous"
    remote "rm -rf $dir.previous && cp -al $dir $dir.previous"
  else
    say "$dir: the current bundle never passed a deploy; $dir.previous stays as it is"
  fi
  say "$dir: placing"
  sync "$bundle" "$dir"
  say "$dir: placed"
}

restart() {
  # The deploy user's sudoers rule allows exactly try-restart for these two units, one unit per
  # command, by full path; -n fails at once instead of asking for a terminal.
  for unit in "${units[@]}"; do
    remote "sudo -n /usr/bin/systemctl try-restart $unit"
  done
}

# Every enabled unit must be running, and the server must offer the Zephyrex sign-in (the only way
# in at launch). A unit not yet enabled is only placed, never checked.
healthy() {
  local unit state
  for unit in "${units[@]}"; do
    if ! remote "systemctl is-enabled --quiet $unit"; then
      say "$unit: not enabled; placed only"
      continue
    fi
    state=unknown
    for _ in $(seq 1 60); do
      state=$(remote "systemctl is-active $unit" || true)
      [ "$state" = active ] && break
      sleep 2
    done
    if [ "$state" != active ]; then
      say "$unit is enabled but $state after the restart" >&2
      return 1
    fi
    say "$unit: running"
  done
  if remote "systemctl is-enabled --quiet zephyreader-client"; then
    # Through the client on the guest's own address, as the edge reaches it. The client's /healthz
    # answers long before the server does, so it proves nothing about the API: the server gets up
    # to 8 minutes to serve the providers list (a framework server on backup took about 3 minutes
    # from unit start, migrations and seeding; SOP 22071 step 7).
    # The client listens on client.env's PORT (6969 here, the edge's member port), not :80:
    # runs 67 and 98 (2026-12-09) probed :80, were refused every time and rolled back good builds.
    # A unit is active before its process listens, so /healthz still gets 2 minutes.
    local port origin providers='' authorize='' up=no
    port=$(remote "sed -n 's/^PORT=//p' /etc/zephyreader/client.env" 2>/dev/null || true)
    case $port in ''|*[!0-9]*) port=6969 ;; esac
    origin="http://$ZEPHYREADER_DEPLOY_HOST:$port"
    for _ in $(seq 1 60); do
      if remote "curl -fsS -o /dev/null --max-time 5 $origin/healthz" 2>/dev/null; then up=yes; break; fi
      sleep 2
    done
    if [ "$up" != yes ]; then
      say "the client's /healthz does not answer" >&2
      return 1
    fi
    for _ in $(seq 1 96); do
      providers=$(remote "curl -fsS --max-time 5 $origin/api/v1/auth/oauth/providers" || true)
      case $providers in *'"authentik"'*) break ;; esac
      sleep 5
    done
    case $providers in
      *'"authentik"'*) say "sign-in: the server offers authentik" ;;
      *) say "sign-in: the server does not offer authentik (providers: ${providers:-no answer})" >&2; return 1 ;;
    esac
    # Only starting a sign-in reaches the IdP: the providers list names authentik even when the
    # server's SSRF guard refuses auth.zephyrex.ca (EGRESS_ALLOWED_HOSTS; SOP 22071 step 3).
    authorize=$(remote "curl -sS --max-time 15 -H 'Content-Type: application/json' -d '{\"provider\":\"authentik\"}' $origin/api/v1/auth/oauth/authorize" || true)
    case $authorize in
      *'"authorize_url"'*'"https://'*) say "sign-in: authorize answers with the IdP's https URL" ;;
      *) say "sign-in: authorize does not reach the IdP (${authorize:-no answer})" >&2; return 1 ;;
    esac
  fi
}

# A part that passed every check is marked, so it may become the next .previous.
mark() {
  remote "touch $root/server/.deployed $root/client/.deployed"
}

place "$server" "$root/server"
place "$client" "$root/client"
say "restarting"
restart
if healthy; then
  mark
  say "deployed"
  exit 0
fi

say "the new bundles did not come up; putting back the previous ones" >&2
for part in server client; do
  remote "if [ -d $root/$part.previous ]; then rsync -a --delete $root/$part.previous/ $root/$part/; fi"
done
restart
if healthy; then
  say "rolled back to the previous bundles; this deploy failed" >&2
else
  say "rolled back, and the previous bundles do not come up either" >&2
fi
exit 1
