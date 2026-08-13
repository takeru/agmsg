#!/usr/bin/env bash
# require-actas.sh — "an identity must be declared explicitly" policy.
#
# Background: identity resolves on (project, type) alone, so every agent name
# registered for that pair is a candidate for any session opened there. The
# consequences are two halves of one gap:
#
#   receive — a watcher started without a 4th <agent> arg subscribes to EVERY
#             registered role, so a message addressed to one role is injected
#             into unrelated sessions (upstream #300).
#   send    — send.sh takes <from> as an argument and only roster-checks it, so
#             a session can speak under a name it never claimed, by mistake
#             (a from/to transposition) or otherwise (upstream #753).
#
# `actas` already fixes both — it narrows the subscription and fixes the from
# line — but it is opt-in, and the DEFAULT is the wide behaviour. This file
# turns "actas first" into an enforceable precondition.
#
# Setting (env wins over config; unset → the historical behaviour):
#   AGMSG_REQUIRE_ACTAS=1|true|auto|0|false     per-process override
#   identity.require_actas: true|auto|false     db/config.yaml, machine-wide
#
#   false (default) — unchanged behaviour.
#   auto            — enforce only for a (project, type) that carries MORE THAN
#                     ONE registered identity, i.e. exactly the case where an
#                     undeclared session is ambiguous. A single-identity project
#                     keeps working with no actas.
#   true            — always enforce, single identity included.
#
# Ownership proof is the role→session record (role-session.sh), NOT the actas
# lock. The lock is a claude-code-only mechanism — a Codex session has no id it
# can present as a lock owner (upstream #656), so keying the send gate on the
# lock would leave every Codex role unable to send at all. Both types DO write
# a role→session record when they actas (actas-claim.sh / codex-record-session.sh),
# so the record is the one proof available across types. The lock is still
# consulted as a second gate where it exists.
#
# Required caller-set variable:
#   SKILL_DIR — agmsg skill root.

# Guard against double-source (send.sh and watch.sh both pull this in behind
# other libs that may already have sourced it).
[ -n "${_AGMSG_REQUIRE_ACTAS_SH:-}" ] && return 0
_AGMSG_REQUIRE_ACTAS_SH=1

: "${SKILL_DIR:?require-actas.sh requires SKILL_DIR}"

# shellcheck disable=SC1091
. "$SKILL_DIR/scripts/lib/role-session.sh"
# Needed by the per-role registration lookup below. Guarded because the entry
# points that source this file (send.sh) already have it.
if ! command -v agmsg_sqlite_mem >/dev/null 2>&1; then
  # shellcheck disable=SC1091
  . "$SKILL_DIR/scripts/lib/storage.sh"
fi

# Echo the resolved setting: true | auto | false. Never fails — an unreadable
# config yields the default (false), so a broken config can never lock a user
# out of sending.
agmsg_require_actas_setting() {
  local v
  if [ -n "${AGMSG_REQUIRE_ACTAS+set}" ]; then
    v="$AGMSG_REQUIRE_ACTAS"
  else
    v="$(bash "$SKILL_DIR/scripts/config.sh" get identity.require_actas false 2>/dev/null || printf 'false')"
  fi
  case "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on)  printf 'true' ;;
    auto)           printf 'auto' ;;
    *)              printf 'false' ;;
  esac
}

# Return 0 when the policy applies to (project, type).
agmsg_require_actas_active() {
  local project="$1" type="$2" n
  case "$(agmsg_require_actas_setting)" in
    true)  return 0 ;;
    false) return 1 ;;
  esac
  # auto — count the identities registered for this exact (project, type).
  # identities.sh prints one "<team>\t<agent>" line per pair; more than one
  # means an undeclared session would have to guess.
  n=$("$SKILL_DIR/scripts/identities.sh" "$project" "$type" 2>/dev/null | grep -c . || true)
  [ "${n:-0}" -gt 1 ]
}

# Echo "<type>\t<project>" for every registration of <agent> in <team>, read
# from the team config (tolerating both the legacy flat shape and the
# registrations array, as identities.sh does).
_agmsg_role_registrations() {
  local team="$1" agent="$2" cfg cfg_sql agent_sql
  cfg="$SKILL_DIR/teams/$team/config.json"
  [ -f "$cfg" ] || return 0
  cfg_sql=$(agmsg_sql_readfile_path "$cfg")
  agent_sql=$(printf '%s' "$agent" | sed "s/'/''/g")
  agmsg_sqlite_mem "
    WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
    cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw),
    a(value) AS (
      SELECT value FROM cfg, json_each(json_extract(cfg.json, '\$.agents'))
      WHERE key = '$agent_sql'
    ),
    regs(r) AS (
      SELECT CASE
        WHEN json_type(json_extract(value, '\$.registrations')) = 'array'
          THEN json_extract(value, '\$.registrations')
        ELSE json_array(json_object('type', json_extract(value, '\$.type'),
                                    'project', json_extract(value, '\$.project')))
      END
      FROM a
    )
    SELECT json_extract(x.value, '\$.type') || char(9) || json_extract(x.value, '\$.project')
    FROM regs, json_each(regs.r) AS x;
  "
}

# Return 0 when the policy applies to the role (team, agent) itself.
#
# send.sh takes no project argument, and the caller's cwd is not a reliable
# stand-in: a send issued from outside the registered tree would resolve to a
# project with no identities and `auto` would silently not apply — exactly
# where a misattributed send is most likely. Ask about the role's OWN
# registrations instead, which is also the question `auto` means to ask: is
# this name one of several sharing a (project, type)?
agmsg_require_actas_active_for_role() {
  local team="$1" agent="$2" t p n
  case "$(agmsg_require_actas_setting)" in
    true)  return 0 ;;
    false) return 1 ;;
  esac
  while IFS=$'\t' read -r t p; do
    [ -n "$t" ] && [ -n "$p" ] || continue
    n=$("$SKILL_DIR/scripts/identities.sh" "$p" "$t" 2>/dev/null | grep -c . || true)
    [ "${n:-0}" -gt 1 ] && return 0
  done <<EOF
$(_agmsg_role_registrations "$team" "$agent")
EOF
  return 1
}

# Echo the calling session's own identity token, or return 1 when this runtime
# exposes none. This is the BARE session id — the same form role-session.sh
# records — not the composite instance id the actas lock keys on.
#
#   AGMSG_SESSION_ID       explicit override (tests, wrappers, unusual hosts)
#   CLAUDE_CODE_SESSION_ID claude-code, exported into every tool shell
#   CODEX_THREAD_ID        codex, exported on the interactive/--remote path
agmsg_caller_session_token() {
  local v
  for v in "${AGMSG_SESSION_ID:-}" "${CLAUDE_CODE_SESSION_ID:-}" "${CODEX_THREAD_ID:-}"; do
    if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  done
  return 1
}

# Detect the calling runtime's type from its own env. Only the runtimes that
# expose a session token can be verified, so only those need a mapping here;
# anything else echoes nothing and the caller treats it as unverifiable.
agmsg_caller_type() {
  if [ -n "${AGMSG_CALLER_TYPE:-}" ]; then printf '%s' "$AGMSG_CALLER_TYPE"; return 0; fi
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then printf 'claude-code'; return 0; fi
  if [ -n "${CODEX_THREAD_ID:-}" ] || [ -n "${CODEX_SANDBOX:-}" ]; then printf 'codex'; return 0; fi
  return 1
}

# Judge whether the calling session may speak as (team, agent).
# Echoes one of:
#   ok                 this session declared the role (record matches)
#   no-token           this runtime exposes no session id — unverifiable
#   undeclared         the role has no record at all: nobody has actas'd it
#   other:<sid>        the role's record names a different session
#   locked:<owner>     a live actas lock on the role is held by another instance
# Returns 0 only for "ok".
agmsg_actas_verdict() {
  local team="$1" agent="$2" caller sid owner
  caller="$(agmsg_caller_session_token)" || { printf 'no-token'; return 1; }
  sid="$(agmsg_role_session_uuid "$team" "$agent" 2>/dev/null || true)"
  if [ -z "$sid" ]; then printf 'undeclared'; return 1; fi
  if [ "$sid" != "$caller" ]; then printf 'other:%s' "$sid"; return 1; fi

  # The record matches, but it is advisory and survives its session: a stale
  # record plus a live lock held by someone else means the role has moved on.
  # Only claude-code produces locks, so this gate is a no-op for codex.
  if command -v actas_lock_owner >/dev/null 2>&1; then
    owner="$(actas_lock_owner "$team" "$agent" 2>/dev/null || true)"
    if [ -n "$owner" ] \
       && [ "$(agmsg_instance_bare_sid "$owner")" != "$caller" ] \
       && actas_lock_sid_alive "$owner"; then
      printf 'locked:%s' "$owner"
      return 1
    fi
  fi
  printf 'ok'
  return 0
}
