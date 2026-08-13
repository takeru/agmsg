#!/usr/bin/env bats

# The explicit-actas policy (identity.require_actas):
#   - setting resolution (default / config / env override)
#   - `auto` gating on how many identities share a (project, type)
#   - send.sh refusing a <from> this session never declared
#   - watch.sh refusing to start an unnamed (wide) subscription
#   - session-start.sh emitting a declare-first directive instead of a Monitor
#
# Default is `false`, so every assertion that the policy is OFF is also a
# regression guard on the historical behaviour.

load test_helper

setup() {
  setup_test_env
  # Bare instance-id keying, as in test_actas_integration.bats: owner tokens
  # stay keyed on the raw session ids these tests pass, whether or not the
  # suite runs under a real agent process.
  export AGMSG_AGENT_PID=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export RUN_DIR="$SKILL_DIR/run"
  mkdir -p "$RUN_DIR"
  export PROJ=/tmp/p-require-actas
  # A session token the policy can verify. The lib reads AGMSG_SESSION_ID
  # first, so this stands in for CLAUDE_CODE_SESSION_ID / CODEX_THREAD_ID.
  export AGMSG_SESSION_ID="sid-me"
  export AGMSG_CALLER_TYPE="claude-code"
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/require-actas.sh"
}

teardown() { teardown_test_env; }

fake_register() {
  bash "$SKILL_DIR/scripts/join.sh" "$1" "$2" "${3:-claude-code}" "${4:-$PROJ}"
}

declare_role() {   # (team, agent, sid) — what actas-claim.sh records on success
  agmsg_role_session_record "$1" "$2" "$3" "$PROJ" claude-code
}

set_policy() { bash "$SKILL_DIR/scripts/config.sh" set identity.require_actas "$1" >/dev/null; }

# ── setting resolution ───────────────────────────────────────────────────

@test "require_actas: defaults to false with no config and no env" {
  unset AGMSG_REQUIRE_ACTAS
  [ "$(agmsg_require_actas_setting)" = "false" ]
}

@test "require_actas: reads true/auto from config" {
  unset AGMSG_REQUIRE_ACTAS
  set_policy true
  [ "$(agmsg_require_actas_setting)" = "true" ]
  set_policy auto
  [ "$(agmsg_require_actas_setting)" = "auto" ]
}

@test "require_actas: env overrides config in both directions" {
  set_policy true
  AGMSG_REQUIRE_ACTAS=0 [ "$(AGMSG_REQUIRE_ACTAS=0 agmsg_require_actas_setting)" = "false" ]
  set_policy false
  [ "$(AGMSG_REQUIRE_ACTAS=1 agmsg_require_actas_setting)" = "true" ]
}

@test "require_actas: an unrecognized value is read as false, not as on" {
  [ "$(AGMSG_REQUIRE_ACTAS=maybe agmsg_require_actas_setting)" = "false" ]
}

# ── auto: only where the (project, type) is ambiguous ────────────────────

@test "require_actas auto: off for a single registered identity" {
  fake_register T alice
  set_policy auto
  run agmsg_require_actas_active "$PROJ" claude-code
  [ "$status" -ne 0 ]
}

@test "require_actas auto: on once a second identity shares (project, type)" {
  fake_register T alice
  fake_register T bob
  set_policy auto
  run agmsg_require_actas_active "$PROJ" claude-code
  [ "$status" -eq 0 ]
}

@test "require_actas true: on even for a single identity" {
  fake_register T alice
  set_policy true
  run agmsg_require_actas_active "$PROJ" claude-code
  [ "$status" -eq 0 ]
}

@test "require_actas auto: a second identity of a DIFFERENT type does not trigger it" {
  fake_register T alice claude-code
  fake_register T codey codex
  set_policy auto
  run agmsg_require_actas_active "$PROJ" claude-code
  [ "$status" -ne 0 ]
}

# ── verdicts ─────────────────────────────────────────────────────────────

@test "verdict: ok when this session's own record names the role" {
  fake_register T alice
  declare_role T alice sid-me
  [ "$(agmsg_actas_verdict T alice)" = "ok" ]
}

@test "verdict: undeclared when no session has claimed the role" {
  fake_register T alice
  [ "$(agmsg_actas_verdict T alice)" = "undeclared" ]
}

@test "verdict: other:<sid> when another session's record names the role" {
  fake_register T alice
  declare_role T alice sid-peer
  [ "$(agmsg_actas_verdict T alice)" = "other:sid-peer" ]
}

@test "verdict: locked when a live lock contradicts our own record" {
  skip_on_windows "actas live-session liveness under Git Bash (#182)"
  fake_register T alice
  declare_role T alice sid-me
  # A live owner other than us: cc-instance.<our pid> makes the token live.
  echo "sid-peer" > "$RUN_DIR/cc-instance.$$"
  printf 'sid-peer\n' > "$(actas_lock_path T alice)"
  [ "$(agmsg_actas_verdict T alice)" = "locked:sid-peer" ]
}

@test "verdict: no-token when the runtime exposes no session id" {
  fake_register T alice
  declare_role T alice sid-me
  run env -u AGMSG_SESSION_ID -u CLAUDE_CODE_SESSION_ID -u CODEX_THREAD_ID bash -c "
    SKILL_DIR='$SKILL_DIR'
    source '$SKILL_DIR/scripts/lib/require-actas.sh'
    agmsg_actas_verdict T alice
  "
  [ "$output" = "no-token" ]
}

# ── send.sh ──────────────────────────────────────────────────────────────

@test "send: refuses a from this session never declared" {
  fake_register T alice
  fake_register T bob
  set_policy auto

  run bash "$SKILL_DIR/scripts/send.sh" T alice bob "misattributed-body-marker"
  [ "$status" -eq 1 ]
  [[ "$output" =~ "cannot send as 'alice'" ]]
  # The refusal must land before the INSERT — a rejected send leaves no row.
  run bash "$SKILL_DIR/scripts/history.sh" T bob
  [[ ! "$output" =~ "misattributed-body-marker" ]]
}

@test "send: allows a from this session declared" {
  fake_register T alice
  fake_register T bob
  declare_role T alice sid-me
  set_policy auto

  run bash "$SKILL_DIR/scripts/send.sh" T alice bob "hi"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to bob" ]]
}

@test "send: --force bypasses the policy" {
  fake_register T alice
  fake_register T bob
  set_policy true

  run bash "$SKILL_DIR/scripts/send.sh" T alice bob "hi" --force
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to bob" ]]
}

@test "send: policy off leaves the historical behaviour untouched" {
  fake_register T alice
  fake_register T bob

  run bash "$SKILL_DIR/scripts/send.sh" T alice bob "hi"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to bob" ]]
}

@test "send: the roster check still runs first under the policy" {
  fake_register T alice
  set_policy true

  run bash "$SKILL_DIR/scripts/send.sh" T ghost alice "hi"
  [ "$status" -eq 1 ]
  [[ "$output" =~ "not registered" ]]
}

# ── watch.sh ─────────────────────────────────────────────────────────────

@test "watch: refuses an unnamed watcher under the policy" {
  fake_register T alice
  fake_register T bob
  set_policy auto

  run bash "$SKILL_DIR/scripts/watch.sh" sid-me "$PROJ" claude-code
  [ "$status" -eq 0 ]
  [[ "$output" =~ "refusing to start an unnamed watcher" ]]
  [[ "$output" =~ "alice" ]]
  [[ "$output" =~ "bob" ]]
}

@test "watch: a named watcher is unaffected by the policy" {
  fake_register T alice
  fake_register T bob
  set_policy true

  # 'nobody' is registered nowhere, so the watcher exits on the pre-existing
  # "nothing to do" path rather than blocking on the poll loop — enough to
  # show the policy gate did not fire for a NAMED launch.
  run bash "$SKILL_DIR/scripts/watch.sh" sid-me "$PROJ" claude-code nobody
  [ "$status" -eq 0 ]
  [[ "$output" =~ "no registration for agent 'nobody'" ]]
  [[ ! "$output" =~ "refusing to start" ]]
}

# ── session-start.sh ─────────────────────────────────────────────────────

@test "session-start: emits a declare-first directive instead of a Monitor command" {
  fake_register T alice
  fake_register T bob
  set_policy auto

  run bash "$SKILL_DIR/scripts/session-start.sh" claude-code "$PROJ"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "NO declared agmsg identity" ]]
  [[ "$output" =~ "alice,bob" ]]
  [[ ! "$output" =~ "invoke the Monitor tool now" ]]
}

@test "session-start: a session already recorded as a role keeps its role directive" {
  fake_register T alice
  fake_register T bob
  declare_role T alice sid-me
  set_policy auto

  # SessionStart reads its session id from the hook's stdin JSON.
  run bash -c "printf '%s' '{\"session_id\":\"sid-me\"}' | bash '$SKILL_DIR/scripts/session-start.sh' claude-code '$PROJ'"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "resumed role" ]]
  [[ ! "$output" =~ "NO declared agmsg identity" ]]
}

@test "session-start: policy off still emits the wide Monitor directive" {
  fake_register T alice
  fake_register T bob

  run bash "$SKILL_DIR/scripts/session-start.sh" claude-code "$PROJ"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "invoke the Monitor tool now" ]]
}
