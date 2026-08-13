# ADR 0005: Require an explicit `actas` before a session can receive or send

**Status:** proposed
**Date:** 2026-08-13
**Deciders:** @fujibee

## Context

Identity resolves on `(project, type)` alone. `identities.sh` returns every agent
registered for that pair, and two entry points consume the whole set:

- `watch.sh` with no 4th `<agent>` argument subscribes to all of them, so a message
  addressed to one role is delivered into a session acting as another — or as none
  (#300).
- `send.sh` accepts `<from>` as an argument and only checks that the name is on the
  team roster. Nothing ties the name to the session invoking it, so a transposed
  `<from>`/`<to>` writes a message that reads as if another agent sent it (#753).

`actas` already answers both — it narrows the subscription and fixes the from line —
but it is opt-in, and the default is the wide behaviour. Reporters on #300 describe
the failure mode the default produces: two windows answering under one name thirteen
seconds apart, one retracting the other, with no way for the recipient to tell which
was right. The remedy exists; what is missing is the ability to make it mandatory.

Two constraints shape the design.

**Codex holds no lock.** `docs/actas.md` records that Codex `actas` is send-side only:
a Codex session has no id it can present as a lock owner (#656). Gating sends on lock
ownership would therefore make every Codex role unable to send at all.

**Most projects are not ambiguous.** A project with one registered identity per type
has nothing to disambiguate; forcing a declaration there is friction with no defect
behind it.

## Decision

Add `identity.require_actas` (`db/config.yaml`, per-process override
`AGMSG_REQUIRE_ACTAS`), with three values:

- `false` (default) — today's behaviour, unchanged.
- `auto` — enforce only where more than one identity shares a `(project, type)`.
- `true` — always enforce.

When it applies, three entry points change: `session-start.sh` emits a declare-first
directive instead of a Monitor command, `watch.sh` refuses to start an unnamed
subscription, and `send.sh` refuses a `<from>` the calling session has not declared
(`--force` bypasses, as it already does for the roster check).

Ownership is proven by the **role→session record** (`run/role-session.<team>__<agent>`),
compared against the caller's own session token (`CLAUDE_CODE_SESSION_ID`,
`CODEX_THREAD_ID`, or an explicit `AGMSG_SESSION_ID`). Both `actas-claim.sh` and
`codex-record-session.sh` write that record, so it is the one proof available across
types. The actas lock is consulted as a second gate where it exists: a live lock held
by another instance rejects the send even when our own record matches, since the
record is advisory and outlives its session.

`send.sh` evaluates `auto` against the **role's own registrations**, not the caller's
cwd. It takes no project argument, and a send issued from outside the registered tree
would otherwise resolve to a project with no identities and silently skip the policy —
precisely where a misattributed send is most likely.

## Alternatives considered

- **Do nothing; document `actas` harder.** Rejected: #300 has three independent
  reporters, and one of them worked through the docs, adopted `actas`, and still hit
  the defect. The default being wide is the problem, not awareness of the remedy.
- **Make exclusive-role-by-default unconditional (the design sketched in #300).**
  Rejected as the first step: it changes behaviour for every existing user at once,
  including single-identity projects where nothing is ambiguous, and it auto-joins
  ephemeral `<base>-<4hex>` roles when all names are held — new registration
  lifecycle to get wrong. `auto` reaches the same end state for the projects that
  actually fan out, and can become the default later once it has run in the field.
- **Gate sends on the actas lock instead of the role record.** Rejected because of
  #656: Codex sessions never claim locks, so this would leave every Codex role unable
  to send. The lock is kept as a secondary gate for the types that do have one.
- **Store a session id on each message row and audit after the fact** (the
  lower-effort complement suggested in #753). Rejected as a substitute — it detects
  misattribution rather than preventing it — but it remains compatible with this
  decision and worth doing separately.
- **Resolve `send.sh`'s project from the caller's cwd.** Rejected: see above, it
  fails open in the case that matters.

## Consequences

- Positive: the two halves of the identity gap (#300 receive, #753 send) close under
  one switch, with the same proof of ownership on Claude Code and Codex.
- Positive: `auto` is a no-op for single-identity projects, so the switch can be
  turned on machine-wide without disturbing them.
- Negative: under the policy a session must run `actas` before agmsg does anything.
  For a spawned agent that is already the boot prompt; for a hand-started session it
  is a new step, surfaced by the SessionStart directive.
- Negative: a runtime that exposes no session id cannot be verified. Such a caller is
  refused with a message naming `AGMSG_SESSION_ID` and `--force`, which is a behaviour
  change for anything scripting `send.sh` outside an agent shell.
- Neutral: `watch.sh` still resolves its subscription only at startup (#556), so a
  wide watcher already running when the policy is enabled keeps running wide until it
  restarts.
- Neutral: only the `claude-code` and `codex` templates gained the identity note, the
  two types that can produce the ownership proof. The SessionStart directive is
  type-agnostic and covers the rest; per-type guidance for a runtime that exposes no
  session id should come with whatever gives it one.

## References

- #300 — Monitor delivers a role's messages to every claude-code session in the project
- #753 — `send.sh` does not verify sender session ownership of `from`
- #656 — Codex has no identity the actas lock protocol can use
- #556 — `watch.sh` does not re-evaluate lock ownership after startup
- [`docs/actas.md`](../actas.md)
