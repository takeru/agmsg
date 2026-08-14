#!/usr/bin/env bats

# compat_get_comm must not word-split the path it reads from ps.
#
# `ps -o comm=` prints the executable's FULL PATH on macOS (the bare name on
# Linux), and the previous `| xargs basename` pipeline split that path on
# whitespace: basename then received two arguments and read the second as a
# SUFFIX. For an executable under ".../Application Support/..." it printed
# "Application", so agmsg_pid_is_agent recognized nothing, agmsg_agent_pid
# returned empty, and every instance id degraded to the bare session_id —
# which in turn stops cc-instance.<pid> from being written and makes
# agmsg_instance_alive read every actas lock owner as dead.

load test_helper

setup() {
  setup_test_env
  # shellcheck disable=SC1090
  source "$SCRIPTS/lib/compat.sh"
}

teardown() {
  kill "${_SPACED_PID:-}" 2>/dev/null || true
  wait "${_SPACED_PID:-}" 2>/dev/null || true
  teardown_test_env
}

# ── the helper itself: deterministic on every platform ───────────────────

@test "_compat_basename_line keeps the last segment of a path with spaces" {
  result=$(_compat_basename_line "/Users/u/Library/Application Support/Claude/claude-code/2.1.227/claude.app/Contents/MacOS/claude")
  [ "$result" = "claude" ]
}

@test "_compat_basename_line passes a bare name through" {
  result=$(_compat_basename_line "claude")
  [ "$result" = "claude" ]
}

@test "_compat_basename_line reports empty input as a failure" {
  run _compat_basename_line ""
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

# ── end to end against a real process whose path contains a space ────────

@test "compat_get_comm resolves a live process under a spaced path" {
  # A real binary, not a #! script: on Linux `comm` reports the interpreter
  # for a script, which would never exercise the path at all. Symlink rather
  # than copy — a copied system binary loses its signature and macOS kills it.
  spaced="$TEST_SKILL_DIR/Application Support/bin"
  mkdir -p "$spaced"
  ln -s "$(command -v sleep)" "$spaced/agmsg-sleeper"

  "$spaced/agmsg-sleeper" 30 3>&- &
  _SPACED_PID=$!
  sleep 1

  result=$(compat_get_comm "$_SPACED_PID")
  [ "$result" = "agmsg-sleeper" ]
}
