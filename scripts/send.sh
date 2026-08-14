#!/usr/bin/env bash
set -euo pipefail

# Usage: send.sh <team> <from> <to> <message> [--force]

TEAM="${1:?Usage: send.sh <team> <from> <to> <message> [--force]}"
FROM="${2:?Missing from agent}"
TO="${3:?Missing to agent}"
BODY="${4:?Missing message body}"
FORCE=0
if [ "${5:-}" = "--force" ]; then
  FORCE=1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/validate.sh"

# #414: TEAM becomes a path segment (teams/$TEAM/config.json) below whether or
# not --force is given, so validate it unconditionally, before any config-path
# resolution or DB init. --force bypasses roster *membership* only — it must
# never bypass team-name path safety.
agmsg_validate_team_name "$TEAM" || exit 1

DB="$(agmsg_db_path)"

[ -f "$DB" ] || bash "$SCRIPT_DIR/internal/init-db.sh" >/dev/null

# #355: reject a from/to that isn't registered in <team> — an unnoticed typo
# (e.g. a stray send to "dummy") used to insert successfully with exit 0,
# landing an undeliverable message and polluting history. Validation lives
# here (the front door), not in storage.sh, so other entry points (api.sh)
# can keep their own policy. --force bypasses this for intentional
# pre-registration sends (e.g. notifying a role before its own join.sh runs).
if [ "$FORCE" -ne 1 ]; then
  TEAM_CONFIG="$SCRIPT_DIR/../teams/$TEAM/config.json"

  _agmsg_roster_check() {
    local role="$1" name="$2"
    if [ ! -f "$TEAM_CONFIG" ]; then
      echo "Error: team '$TEAM' has no registered agents — cannot send as $role '$name' (use --force to bypass)." >&2
      return 1
    fi
    local cfg_sql name_sql found roster
    cfg_sql=$(agmsg_sql_readfile_path "$TEAM_CONFIG")
    name_sql=$(printf '%s' "$name" | sed "s/'/''/g")
    found=$(agmsg_sqlite_mem "
      WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
      cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
      SELECT value
      FROM cfg, json_each(json_extract(cfg.json, '\$.agents'))
      WHERE key = '$name_sql';
    ")
    if [ -z "$found" ]; then
      roster=$(agmsg_sqlite_mem "
        WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
        cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
        SELECT group_concat(key, ', ')
        FROM cfg, json_each(json_extract(cfg.json, '\$.agents'));
      ")
      echo "Error: $role agent '$name' is not registered in team '$TEAM' (registered: ${roster:-none}). Use --force to bypass." >&2
      return 1
    fi
    return 0
  }

  _agmsg_roster_check "from" "$FROM" || exit 1
  _agmsg_roster_check "to" "$TO" || exit 1

  # #753: the roster check above proves only that <from> is a NAME registered in
  # the team — not that this session is the one entitled to speak under it. When
  # the explicit-actas policy is on, additionally require that the calling
  # session declared <from> via `actas`. Off by default (identity.require_actas
  # unset/false), in which case this block costs one config read and changes
  # nothing. --force bypasses it exactly as it bypasses the roster check.
  SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/lib/require-actas.sh"
  if [ "$(agmsg_require_actas_setting)" != "false" ]; then
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/lib/actas-lock.sh"   # enables the lock second-gate
    if agmsg_require_actas_active_for_role "$TEAM" "$FROM"; then
      _verdict="$(agmsg_actas_verdict "$TEAM" "$FROM" || true)"
      case "$_verdict" in
        ok) ;;
        no-token)
          echo "Error: cannot send as '$FROM' — this runtime exposes no session id, so ownership of the name is unverifiable and identity.require_actas is on. Set AGMSG_SESSION_ID to this session's id, or pass --force." >&2
          exit 1 ;;
        undeclared)
          echo "Error: cannot send as '$FROM' — no session has declared that role. Run \`/agmsg actas $FROM\` in this session first (identity.require_actas is on), or pass --force." >&2
          exit 1 ;;
        other:*)
          echo "Error: cannot send as '$FROM' — that role is held by session ${_verdict#other:}, not this one. Run \`/agmsg actas <your own name>\` and send under it (identity.require_actas is on), or pass --force." >&2
          exit 1 ;;
        locked:*)
          echo "Error: cannot send as '$FROM' — a live actas lock on it is held by ${_verdict#locked:}. This session's role record is stale; re-run \`/agmsg actas $FROM\` (identity.require_actas is on), or pass --force." >&2
          exit 1 ;;
        *)
          echo "Error: cannot send as '$FROM' — ownership check returned an unexpected verdict '$_verdict'. Pass --force to bypass." >&2
          exit 1 ;;
      esac
    fi
  fi
fi

# Escape EVERY interpolated value as a SQL string literal, not just body: a
# team/agent name containing a single quote would otherwise break the INSERT
# (correctness) or change its meaning (injection surface).
_agmsg_sqlesc() { printf %s "$1" | sed "s/'/''/g"; }
INSERT="INSERT INTO messages (team, from_agent, to_agent, body) VALUES ('$(_agmsg_sqlesc "$TEAM")', '$(_agmsg_sqlesc "$FROM")', '$(_agmsg_sqlesc "$TO")', '$(_agmsg_sqlesc "$BODY")');"

# Retry once after ensuring the schema. Under a concurrent first-write fan-out
# (leader → N members against a fresh/override store), one process can see the
# DB file exist before the winning initializer has finished creating the table,
# so its INSERT would hit "no such table". init-db.sh is idempotent + uses the
# busy_timeout, so re-running it waits for the schema, then the INSERT lands.
# See #114.
# Pipe the SQL via stdin (not as an argv) so a large body cannot overflow the
# OS command-line limit (the "Argument list too long" crash).
if ! printf '%s
' "$INSERT" | agmsg_sqlite "$DB" 2>/dev/null; then
  bash "$SCRIPT_DIR/internal/init-db.sh" >/dev/null
  printf '%s
' "$INSERT" | agmsg_sqlite "$DB"
fi

echo "Sent to $TO in team $TEAM"
