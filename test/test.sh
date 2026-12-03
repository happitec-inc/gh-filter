#!/bin/bash
# test.sh: gh-filter test harness. Exercises allow + block paths without
# spamming Pushover or touching real GitHub state (where possible).
#
# Run from the repo root:
#   ./test/test.sh

set -uo pipefail

FILTER="$(cd "$(dirname "$0")/.." && pwd)/gh-filter"
export GH_FILTER_NOTIFY=/usr/bin/true

# The default allowlist is empty (gh-filter loads it from a config file).
# Write a temp config so the allow-path tests have something to allow against.
TEST_CONFIG=$(/usr/bin/mktemp -t gh-filter-test-config)
/bin/echo "ALLOWED_OWNERS=test-allowed-org" > "$TEST_CONFIG"
export GH_FILTER_CONFIG="$TEST_CONFIG"

# Pin the real-gh side of every call to a stub, for the whole suite.
#
# This closes a class, not a case. A BLOCK assertion execs the real binary in
# exactly the world it exists to detect — the one where the filter fails to
# block — and eight of them name mutating operations (`issue create`,
# `pr create`, `repo fork`, `project delete|item-add|item-delete`,
# `api -X POST .../issues`, `extension install`). Measured: in the pre-PR world
# all three `project` write verbs came back exit 0, i.e. reached the binary,
# before the assertion was evaluated. Under CI that is the real `gh`.
#
# What saved them until now is that `disallowed-test-owner` and
# `test-allowed-org` do not exist on GitHub (both 404). That is a real control
# but an implicit one, and "it did not land because the target was fictional"
# is the same standard as "it deleted nothing because the token had no user" —
# luck wearing a control's clothes. The stub makes the class unreachable.
STUB_REAL_GH=$(/usr/bin/mktemp -t gh-filter-test-stub)
/bin/cat > "$STUB_REAL_GH" <<'STUB'
#!/bin/sh
# Stands in for the real `gh`. Exits 0: allow-path assertions check "not 77",
# and the `--version`/`--help` pass-through cases assert exit 0 specifically.
# Nothing this suite runs can reach GitHub.
exit 0
STUB
/bin/chmod +x "$STUB_REAL_GH"
trap '/bin/rm -f "$TEST_CONFIG" "$STUB_REAL_GH"' EXIT
export GH_FILTER_REAL_GH="$STUB_REAL_GH"

if [ ! -x "$FILTER" ]; then
  echo "test.sh: ERROR — $FILTER missing or not executable" >&2
  exit 1
fi

PASS=0
FAIL=0

assert_exit() {
  local label="$1"; shift
  local expected="$1"; shift
  "$FILTER" "$@" >/dev/null 2>&1
  local actual=$?
  if [ "$actual" = "$expected" ]; then
    PASS=$((PASS+1))
    echo "PASS: $label"
  else
    FAIL=$((FAIL+1))
    echo "FAIL: $label  (expected exit $expected, got $actual)"
    echo "       cmd: gh $*"
  fi
}

# Run one call from inside a throwaway checkout whose remote is an ALLOWLISTED
# owner, and assert the verdict. This fixture is the point, not a detail: the
# cwd-remote fallback only *launders* a foreign target when the local checkout
# is allowlisted, which is the normal agent state. Assertions run from the
# suite's own directory block for the wrong reason (its remote is not in the
# test allowlist) and so stay green through the very regression they name.
assert_in_allowlisted_checkout() {
  local label="$1"; shift
  local expected="$1"; shift
  local tmp; tmp=$(/usr/bin/mktemp -d)
  (
    cd "$tmp"
    /usr/bin/git init -q
    /usr/bin/git remote add origin git@github.com:test-allowed-org/test-repo.git
    "$FILTER" "$@" >/dev/null 2>&1
  )
  local ec=$?
  /bin/rm -rf "$tmp"
  if [ "$expected" = "block" ] && [ "$ec" = "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (blocked from allowlisted checkout)"
  elif [ "$expected" = "allow" ] && [ "$ec" != "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (passed through, gh exit $ec)"
  else
    FAIL=$((FAIL+1)); echo "FAIL: $label  (expected $expected, exit $ec)"
    echo "       cmd: gh $*"
  fi
}

# The mirror of the helper above, from a checkout whose remote is NOT
# allowlisted. This dimension did not exist until now, and its absence is what
# let a fail-open ship: extra owners were folded into the target, which
# suppressed the cwd fallback, so `issue develop --branch-repo <allowed>/x`
# went ALLOW from a foreign checkout — while all 43 allowlisted-checkout
# assertions stayed green. Reintroducing that defect surgically left the suite
# at 127/127.
#
# The distinction these assertions exist to hold: naming an ALLOWLISTED owner
# in a flag must not license the call when the repo it would also act on is
# foreign. Both must pass.
assert_in_foreign_checkout() {
  local label="$1"; shift
  local expected="$1"; shift
  local tmp; tmp=$(/usr/bin/mktemp -d)
  (
    cd "$tmp"
    /usr/bin/git init -q
    /usr/bin/git remote add origin git@github.com:disallowed-test-owner/test-repo.git
    "$FILTER" "$@" >/dev/null 2>&1
  )
  local ec=$?
  /bin/rm -rf "$tmp"
  if [ "$expected" = "block" ] && [ "$ec" = "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (blocked from foreign checkout)"
  elif [ "$expected" = "allow" ] && [ "$ec" != "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (passed through, gh exit $ec)"
  else
    FAIL=$((FAIL+1)); echo "FAIL: $label  (expected $expected, exit $ec)"
    echo "       cmd: gh $*"
  fi
}

assert_block() {
  local label="$1"; shift
  assert_exit "$label" 77 "$@"
}

assert_allow() {
  # "Allow" means NOT blocked (exit ≠ 77). The real gh may exit 0 (success),
  # 1 (rate-limited / not-found / etc.), but never 77 if our filter passed
  # the call through.
  local label="$1"; shift
  "$FILTER" "$@" >/dev/null 2>&1
  local actual=$?
  if [ "$actual" != "77" ]; then
    PASS=$((PASS+1))
    echo "PASS: $label (passed through, gh exit $actual)"
  else
    FAIL=$((FAIL+1))
    echo "FAIL: $label  (was blocked unexpectedly)"
    echo "       cmd: gh $*"
  fi
}

echo "=== Pass-through subcommands ==="
assert_exit "--version" 0 --version
assert_exit "--help" 0 --help
# `auth status` and `extension list` are pass-through tests — the filter should
# exec real gh without inspecting. The point is "filter doesn't block" (exit ≠ 77),
# not "real gh succeeds" (exit 0). On CI the runner is unauthenticated and the gh
# extensions list is empty, so the real exit codes are 1 and 4 respectively. Use
# assert_allow which checks "not blocked" rather than asserting a specific exit.
assert_allow "auth status"     auth status
assert_allow "auth token"      auth token
assert_allow "extension list"  extension list

echo ""
echo "=== Block: third-party --repo flag ==="
assert_block "issue list --repo disallowed/X"    issue list --repo disallowed-test-owner/test-repo --limit 1
assert_block "issue create --repo disallowed/X"  issue create --repo disallowed-test-owner/test-repo --title t --body b
assert_block "issue list -R disallowed/X"        issue list -R disallowed-test-owner/test-repo
assert_block "issue list --repo=disallowed/X"    issue list --repo=disallowed-test-owner/test-repo
assert_block "pr create --repo disallowed/X"     pr create --repo disallowed-test-owner/test-repo --title t --body b

echo ""
echo "=== Block: third-party via api path ==="
# --- org-targeted subcommands (--org OWNER, no repo to parse) ---------------
# `gh secret set --org X`, `gh variable set --org X`, `gh ruleset ... --org X`
# have no OWNER/NAME anywhere in argv. Before these were recognised, every such
# call fell through to the generic "could not determine target" deny — a false
# block on a legal call against an allowlisted owner.
assert_allow "secret list --org allowed"         secret list --org test-allowed-org
assert_allow "secret list --org=allowed"         secret list --org=test-allowed-org
assert_allow "variable list --org allowed"       variable list --org test-allowed-org
# --org only names the TARGET for org-operating subcommands. `gh repo fork --org X`
# names the fork DESTINATION while the write lands on the foreign upstream, and
# `gh repo read-file -o` is --output. Scoping is what keeps both honest.
assert_block "repo fork foreign/x --org allowed"  repo fork disallowed-test-owner/repo --org test-allowed-org
assert_allow "repo read-file -o out.txt -R allowed/x" repo read-file -o out.txt -R test-allowed-org/x README.md

# Attached shorthand. gh accepts `-oORG` and `-o=ORG` and routes them to the
# org; recognising only `-o ORG` left the target unset, so the cwd-remote
# fallback decided the verdict and a foreign org passed through from any
# allowlisted checkout. Same gap existed for `-R`.
assert_allow "secret list -oallowed (attached)"   secret list -otest-allowed-org
assert_allow "secret list -o=allowed"             secret list -o=test-allowed-org
assert_block "secret list -odisallowed (attached)" secret list -odisallowed-test-owner
assert_block "secret list -o=disallowed"          secret list -o=disallowed-test-owner
assert_block "issue list -Rdisallowed (attached)"  issue list -Rdisallowed-test-owner/test-repo

# --repo and --org are not mutually exclusive for secret/variable: gh ignores
# --repo and hits the org. The org must therefore decide the verdict, or an
# allowlisted repo launders a foreign org's call.
assert_block "secret list -R allowed/x -o disallowed" secret list -R test-allowed-org/x -o disallowed-test-owner
assert_allow "secret list -R disallowed/x -o allowed" secret list -R disallowed-test-owner/x -o test-allowed-org

assert_block "secret list --org disallowed"      secret list --org disallowed-test-owner
assert_block "secret list --org=disallowed"      secret list --org=disallowed-test-owner
assert_block "variable list --org disallowed"    variable list --org disallowed-test-owner

# --- `--owner`, the long form of -o on org-targeting subcommands ------------
# Receipt: `gh attestation verify --help` documents
#   `-o, --owner string   GitHub organization to scope attestation lookup by`
# so --owner names the TARGET here exactly as -o does. Before the parser
# recognised it, TARGET_ORG stayed empty and detection fell through to the
# cwd-remote fallback: `attestation verify --owner <foreign>` was ALLOWED from
# any allowlisted checkout while `-o <foreign>` blocked.
assert_allow "attestation verify --owner allowed"    attestation verify --owner test-allowed-org /nonexistent-subject
assert_allow "attestation verify --owner=allowed"    attestation verify --owner=test-allowed-org /nonexistent-subject
assert_block "attestation verify --owner disallowed" attestation verify --owner disallowed-test-owner /nonexistent-subject
assert_block "attestation verify --owner=disallowed" attestation verify --owner=disallowed-test-owner /nonexistent-subject

# --- `gh project`: --owner on 19 subcommands, 15 of them writes -------------
# Receipt: `gh project item-add --help` documents
#   `--owner string   Login of the owner. Use "@me" for the current user.`
# `project` was absent from ORG_SUBCMD, so --owner went unparsed and the
# cwd-remote fallback gated these on the local checkout. The write verbs are
# the ones that matter: item-add/item-delete/delete mutate a project owned by
# whatever org --owner names.
assert_allow "project list --owner allowed"       project list --owner test-allowed-org
# These MUST run from an allowlisted checkout to mean anything. Measured: run
# from the suite's own directory they pass even with `project` absent from
# ORG_SUBCMD and the fail-closed guard removed — the pre-PR world — because the
# suite's remote is not in the test allowlist, so the fallback blocks for an
# unrelated reason. From an allowlisted checkout they go red in that world,
# which is what makes them a guard on the write verbs.
assert_in_allowlisted_checkout "project delete --owner disallowed"   block project delete 1 --owner disallowed-test-owner
assert_in_allowlisted_checkout "project item-add --owner=disallowed" block project item-add 1 --owner=disallowed-test-owner --url https://example.invalid/x
assert_in_allowlisted_checkout "project item-delete -odisallowed"    block project item-delete 1 -odisallowed-test-owner --id X

# `--owner @me` names the authenticated identity, not a third party. It will
# never appear in an allowlist, so it must be allowed explicitly rather than
# gated or inferred — otherwise this is the third false-block of this PR.
assert_allow "project list --owner @me"           project list --owner @me

# `gh project copy` takes NO `--owner`. Receipt: `gh project copy --help` gives
# `--source-owner` (what is read) and `--target-owner` (where the copy lands).
# Neither was parsed, so a project copy INTO a foreign org was decided by the
# cwd remote. Both are real targets; every named owner must pass. These run
# from an allowlisted checkout because that is the only configuration in which
# the laundering reproduces.
#
# Negative control for this block, so the claim is reproducible: strip the
# `--source-owner|--target-owner` arms from the parse loop AND their entries in
# the guard's flag list, and the four BLOCK cases go red at exit 0 (they reach
# the binary). Strip the parse arms ALONE and the two ALLOW cases go red at 77
# instead — those are the assertions that isolate the parse arms from the
# guard, which is why both halves are kept.
assert_in_allowlisted_checkout "project copy --target-owner disallowed"  block project copy 1 --target-owner disallowed-test-owner
assert_in_allowlisted_checkout "project copy --source-owner disallowed"  block project copy 1 --source-owner disallowed-test-owner
assert_in_allowlisted_checkout "project copy --target-owner=disallowed"  block project copy 1 --target-owner=disallowed-test-owner
assert_in_allowlisted_checkout "project copy allowed->disallowed"        block project copy 1 --source-owner test-allowed-org --target-owner disallowed-test-owner
assert_in_allowlisted_checkout "project copy allowed->allowed"           allow project copy 1 --source-owner test-allowed-org --target-owner test-allowed-org
assert_in_allowlisted_checkout "project copy --target-owner @me"         allow project copy 1 --target-owner @me

# `gh project link|unlink` take `-T, --team [HOST/]OWNER/TEAM`, and the team's
# OWNER sets the project owner. Unparsed, every spelling reached the binary
# from an allowlisted checkout while `--repo` on the same subcommand blocked —
# which is what proved it was the flag and not the fallback. The owner is the
# component before the last, in both the OWNER/TEAM and HOST/OWNER/TEAM forms.
assert_in_allowlisted_checkout "project link --team disallowed/x"    block project link 1 --team disallowed-test-owner/eng
assert_in_allowlisted_checkout "project link -T disallowed/x"        block project link 1 -T disallowed-test-owner/eng
assert_in_allowlisted_checkout "project link --team=disallowed/x"    block project link 1 --team=disallowed-test-owner/eng
assert_in_allowlisted_checkout "project link -Tdisallowed/x"         block project link 1 -Tdisallowed-test-owner/eng
assert_in_allowlisted_checkout "project unlink --team disallowed/x"  block project unlink 1 --team disallowed-test-owner/eng
assert_in_allowlisted_checkout "project link --team HOST/disallowed/x" block project link 1 --team github.com/disallowed-test-owner/eng
# Every named owner is gated, so an allowlisted --owner cannot shield a foreign
# team — this is the case a per-flag "first target wins" parser would miss.
assert_in_allowlisted_checkout "project link --owner allowed --team disallowed/x" block project link 1 --owner test-allowed-org --team disallowed-test-owner/eng
assert_in_allowlisted_checkout "project link --team allowed/x"       allow project link 1 --team test-allowed-org/eng
assert_in_allowlisted_checkout "project link --team HOST/allowed/x"  allow project link 1 --team github.com/test-allowed-org/eng
# `@me` is documented for --owner, NOT for --team, whose value is
# `[HOST/]OWNER/TEAM`. `--team @me` is not a form gh accepts, so the filter
# refusing it is the correct fail-closed answer — this assertion previously
# said `allow` because it was written before the no-slash rule, and the
# no-slash rule is what makes it wrong.
assert_in_allowlisted_checkout "project link --team @me (not a valid form)" block project link 1 --team @me

# `-T` is `--template` on issue/pr create. Guarding it CLI-wide false-blocked
# those — a regression this branch introduced and this pair now guards.
assert_in_allowlisted_checkout "issue create -T template"    allow issue create -T bug.md --title x --body y
assert_in_allowlisted_checkout "pr create -T template"       allow pr create -T pr.md --title x --body y
assert_in_allowlisted_checkout "issue create -Ttemplate"     allow issue create -Tbug.md --title x --body y

# gh reads an owner out of --team only when the value contains a slash
# (link.go). `--team my_team` is gh's own documented example and names no
# owner; the owner comes from --owner.
assert_in_allowlisted_checkout "project link --team NAME (no slash)" allow project link 1 --owner test-allowed-org --team my_team

# `codespace --repo-owner` targets an owner on 11 subcommands. It contains
# "owner", so a name-based flag sweep would have caught it — the earlier miss
# was that the sweep never left the `project` tree.
assert_in_allowlisted_checkout "codespace --repo-owner disallowed"  block codespace delete --repo-owner disallowed-test-owner --all
assert_in_allowlisted_checkout "codespace --repo-owner=disallowed"  block codespace ssh --repo-owner=disallowed-test-owner
assert_in_allowlisted_checkout "codespace --repo-owner allowed"     allow codespace delete --repo-owner test-allowed-org --all

# `gh search issues|prs --project owner/number` names an owner. Only under
# `search` — `--project` elsewhere is a project NAME, and gating it there would
# be the third false-block class of this branch.
assert_in_allowlisted_checkout "search --project disallowed/N"      block search issues --project disallowed-test-owner/5
assert_in_allowlisted_checkout "search --project=disallowed/N"      block search prs --project=disallowed-test-owner/5
assert_in_allowlisted_checkout "search --project allowed/N"         allow search issues --project test-allowed-org/5

# `gh issue develop --branch-repo <Name|OWNER/NAME|URL>` creates the branch in
# THAT repo. All three value shapes reach the same field.
assert_in_allowlisted_checkout "issue develop --branch-repo disallowed/x"  block issue develop 1 --branch-repo disallowed-test-owner/x
assert_in_allowlisted_checkout "issue develop --branch-repo=disallowed/x"  block issue develop 1 --branch-repo=disallowed-test-owner/x
assert_in_allowlisted_checkout "issue develop --branch-repo URL"           block issue develop 1 --branch-repo https://github.com/disallowed-test-owner/x
assert_in_allowlisted_checkout "issue develop --branch-repo allowed/x"     allow issue develop 1 --branch-repo test-allowed-org/x
# A BARE name resolves under the current owner and names no owner of its own.
# Guarding a flag we already parse turned this into a block; that is why
# --branch-repo is deliberately absent from the guard's flag list.
assert_in_allowlisted_checkout "issue develop --branch-repo bare-name"     allow issue develop 1 --branch-repo just-a-name

# `gh search --team-mentions OWNER/TEAM` names an owner exactly as --team does.
assert_in_allowlisted_checkout "search --team-mentions disallowed/x"       block search issues --team-mentions disallowed-test-owner/eng
assert_in_allowlisted_checkout "search --team-mentions allowed/x"          allow search issues --team-mentions test-allowed-org/eng

# `gh repo fork <upstream> --org X` WRITES the fork into X. Both ends are
# gated: an allowlisted upstream does not license a foreign destination, and
# round 2's closure (foreign upstream, allowlisted destination) must survive.
assert_in_allowlisted_checkout "repo fork allowed/x --org disallowed"      block repo fork test-allowed-org/x --org disallowed-test-owner
# NOTE: `gh repo fork` has no `-o` shorthand — receipt: `--org string`, no
# shorthand listed. This asserted on argv gh rejects, which is a test of
# nothing. The long form above is the real case.
assert_in_allowlisted_checkout "repo fork disallowed/x --org allowed"      block repo fork disallowed-test-owner/x --org test-allowed-org
assert_in_allowlisted_checkout "repo fork allowed/x --org allowed"         allow repo fork test-allowed-org/x --org test-allowed-org

# --- Foreign checkout: an allowlisted FLAG owner must not license a foreign
# --- cwd repo. These are the assertions that can see a fifth fail-open on the
# --- extra-owner path; without them the suite reported 127/127 with the
# --- round-12 Critical surgically reintroduced.
assert_in_foreign_checkout "branch-repo allowed, cwd foreign"   block issue develop 1 --branch-repo test-allowed-org/x
assert_in_foreign_checkout "branch-repo foreign, cwd foreign"   block issue develop 1 --branch-repo disallowed-test-owner/x
assert_in_foreign_checkout "fork --org allowed, cwd foreign"    block repo fork --org test-allowed-org
assert_in_foreign_checkout "fork allowed/x --org allowed, cwd foreign" allow repo fork test-allowed-org/x --org test-allowed-org
assert_in_foreign_checkout "issue list, cwd foreign"            block issue list
assert_in_foreign_checkout "secret list --org allowed, cwd foreign" allow secret list --org test-allowed-org
# The previous version of this used --repo, which sets TARGET_REPO and
# short-circuits the guard — so it passed with the guard scoped OR un-scoped.
# Measured: un-scoping the guard CLI-wide left the suite at 117/117. Running it
# from an allowlisted checkout with no --repo is what makes it discriminate.
assert_in_allowlisted_checkout "issue list --project NAME (not an owner)" allow issue list --project "Some Board"

# --- `search` / `skill search`: --owner is a `strings` (list) flag ----------
# Receipt: `gh search repos --help` gives `--owner strings   Filter on owner`,
# and none of the six has an `-o` shorthand. `search issues --owner <org>` is
# the routine pre-file duplicate scan, so a false block here is expensive.
assert_allow "search issues --owner allowed"      search issues --owner test-allowed-org is:open
assert_allow "search repos --owner=allowed"       search repos --owner=test-allowed-org
assert_allow "skill search --owner allowed"       skill search --owner test-allowed-org
assert_block "search repos --owner disallowed"    search repos --owner disallowed-test-owner
assert_block "search code --owner disallowed"     search code --owner disallowed-test-owner foo

# A comma-separated list is legal for a `strings` flag. Every element is gated,
# so a list mixing an allowlisted owner with a foreign one is blocked and names
# the offending element — comparing the raw string would have false-blocked the
# all-allowed case and told you nothing about the mixed one.
assert_allow "search repos --owner allowed,allowed"    search repos --owner test-allowed-org,test-allowed-org
assert_block "search repos --owner allowed,disallowed" search repos --owner test-allowed-org,disallowed-test-owner

# --repo is the same `strings` list on the same commands. This block case is
# the discriminating one of the pair: with the raw string compared, `%%/*`
# yields the FIRST element's owner, so `<allowed>/x,<foreign>/y` was ALLOWED
# while the same call without a comma blocked. (The --owner block case above
# cannot discriminate — a raw comma-joined string matches no allowlist entry,
# so it blocks either way. Only its allow twin proves the split runs.)
assert_block "search --repo allowed/x,disallowed/y" search code --repo test-allowed-org/x,disallowed-test-owner/y foo
# Twin of the case above, and NOT a discriminator: raw comparison takes the
# first element's owner, which is allowlisted here, so this passes with or
# without the split. Kept as the blast-radius half of the pair — it is what
# would go red if the split ever over-refused an all-allowed list.
assert_allow "search --repo allowed/x,allowed/y"    search code --repo test-allowed-org/x,test-allowed-org/y foo
assert_allow "--owner allowed, (trailing comma)"    search repos --owner test-allowed-org,

# A value that yields NO elements must deny, not fall through. The first
# version of the split put `deny` inside the loop and `exec` after it, so an
# empty loop reached the exec: measured ALLOW. A gate whose safe answer depends
# on its loop body running is not a gate.
assert_block "--org , (separators only)"            secret set FOO --org , -R disallowed-test-owner/x
assert_block "--org ,, (separators only)"           secret list --org ,,

# `-o` is `--output` on `repo read-file`, which is why `repo` stays out of the
# org-subcommand list. Guarding `-o` unconditionally reintroduced that exact
# collision from the other side and false-blocked the canonical use.
# These must run from an allowlisted checkout: `repo read-file` with no `-R`
# targets the repo you are standing in, so from the suite's own directory they
# block on the cwd owner and say nothing about `-o`.
assert_in_allowlisted_checkout "repo read-file -o out.txt" allow repo read-file -o /dev/null README.md
assert_in_allowlisted_checkout "repo read-file -oout.txt"  allow repo read-file -o/dev/null README.md

# LAST occurrence wins, matching gh (`gh browse -R a/x -R b/y -n` targets b/y).
# Breaking on the first match gated these on the harmless value while gh would
# have targeted the foreign one.
assert_block "--owner @me then foreign"           project delete 1 --owner @me --owner disallowed-test-owner
assert_block "--org allowed then foreign"         secret list --org test-allowed-org --org disallowed-test-owner
assert_block "-R allowed then foreign"            issue list -R test-allowed-org/x -R disallowed-test-owner/y
# NOTE: an allow case must never name a mutating verb — `assert_allow` passing
# a call through to `gh` is the whole point of the assertion, and
# `gh project delete` takes no confirmation flag. Read-only verbs only.
#
# The other half of that rule: a BLOCK case execs the binary too, in the world
# where the filter has regressed — which is the world block cases exist for. Two
# invariants keep that safe, and both are required: every fixture owner must be
# one that does not exist on GitHub, and the suite pins GH_FILTER_REAL_GH to a
# stub (see the top of this file).
assert_allow "project view --owner=@me"           project view 1 --owner=@me --format json

assert_block "api /repos/disallowed/X"            api /repos/disallowed-test-owner/test-repo
assert_block "api repos/disallowed/X (no slash)"  api repos/disallowed-test-owner/test-repo/issues
assert_block "api -X POST /repos/disallowed/X"    api -X POST /repos/disallowed-test-owner/test-repo/issues

echo ""
echo "=== Block: positional repo arg ==="
assert_block "repo view disallowed/X"   repo view disallowed-test-owner/test-repo
assert_block "repo clone disallowed/X"  repo clone disallowed-test-owner/test-repo

echo ""
echo "=== Block: structural denies ==="
assert_block "api graphql"                  api graphql -f query="query{}"
assert_block "extension install"            extension install disallowed-test-owner/test-extension
assert_block "auth setup-git"               auth setup-git
assert_block "auth setup-git --hostname"    auth setup-git --hostname github.com
# The "no target detectable" case must run from a directory with no git
# remote, otherwise the filter's fallback would resolve a target and either
# allow or block based on the remote's owner. Run from a tmp non-git dir.
#
# The `cd` is confined to a subshell, but the PASS/FAIL accounting is NOT:
# `PASS=$((PASS+1))` inside `( ... )` mutates a child shell and is discarded,
# so this assertion used to print FAIL while the suite still reported
# `Failed: 0` and exited 0. Measured: forcing the FAIL branch produced
# "FAIL: no target detectable" on stdout alongside a total that counted
# neither it nor the two git-remote assertions (61 PASS lines printed, "Total:
# 59" reported) and exit 0. Keep the subshell around the `cd` only; count in the
# parent.
( cd "$(/usr/bin/mktemp -d)" && "$FILTER" issue list ) >/dev/null 2>&1
ec=$?
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1))
  echo "PASS: no target detectable (in tmp non-git dir) → blocked"
else
  FAIL=$((FAIL+1))
  echo "FAIL: no target detectable — expected exit 77, got $ec"
fi

echo ""
echo "=== Allow: configured owner via --repo ==="
assert_allow "issue list --repo test-allowed-org/X"  issue list --repo test-allowed-org/test-repo --limit 1
assert_allow "api /repos/test-allowed-org/X"          api /repos/test-allowed-org/test-repo
assert_allow "repo view test-allowed-org/X"           repo view test-allowed-org/test-repo

echo ""
echo "=== Allow: meta api paths ==="
assert_allow "api /user"                    api /user
assert_allow "api /orgs/test-allowed-org"   api /orgs/test-allowed-org
# #220: meta/orgs paths must also be accepted WITHOUT a leading slash
# (gh api treats `orgs/OWNER` == `/orgs/OWNER`). The owner allowlist is unchanged.
assert_allow "api user (no slash)"                         api user
assert_allow "api licenses/mit (no slash)"                 api licenses/mit
assert_allow "api orgs/test-allowed-org (no slash)"        api orgs/test-allowed-org
assert_allow "api orgs/test-allowed-org/repos (no slash)"  api orgs/test-allowed-org/repos
# security regression: a disallowed org must still block, slash or no slash
assert_block "api orgs/disallowed (no slash) blocked"      api orgs/disallowed-test-owner/repos
assert_block "api /orgs/disallowed blocked"                api /orgs/disallowed-test-owner/repos

echo ""
echo "=== Git-remote fallback ==="
# Both git-remote fixtures below used to `echo "PASS:"` / `echo "FAIL:"` with no
# counter at all, inside a subshell. They printed a verdict the suite never
# tallied: 61 PASS lines were emitted while the total read 59, and a FAIL here
# left `Failed: 0` and exit 0. That silence covered the two assertions that gate
# the cwd-remote inference path — the same fallback the `--owner` gap abused.
# Confine the `cd` to a subshell; count in the parent.
TMP=$(/usr/bin/mktemp -d)
(
  cd "$TMP"
  /usr/bin/git init -q
  /usr/bin/git remote add origin git@github.com:disallowed-test-owner/test-repo.git
  "$FILTER" issue list >/dev/null 2>&1
)
ec=$?
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1)); echo "PASS: git-remote third-party detected → blocked"
else
  FAIL=$((FAIL+1)); echo "FAIL: git-remote third-party not blocked (exit $ec)"
fi
/bin/rm -rf "$TMP"

TMP=$(/usr/bin/mktemp -d)
(
  cd "$TMP"
  /usr/bin/git init -q
  /usr/bin/git remote add origin git@github.com:test-allowed-org/test-repo.git
  "$FILTER" issue list >/dev/null 2>&1
)
ec=$?
if [ "$ec" != "77" ]; then
  PASS=$((PASS+1)); echo "PASS: git-remote allowed-owner detected → passed through (exit $ec)"
else
  FAIL=$((FAIL+1)); echo "FAIL: git-remote allowed-owner blocked"
fi
/bin/rm -rf "$TMP"

# Pathname expansion must not reach the allow decision. The split was unquoted
# with globbing live, so `--org '*'` expanded against the CURRENT DIRECTORY —
# and a directory holding a file named after an allowlisted owner became an
# allow. Filesystem contents are not an input to this gate.
TMP=$(/usr/bin/mktemp -d)
: > "$TMP/test-allowed-org"
(
  cd "$TMP"
  "$FILTER" secret list --org '*' >/dev/null 2>&1
)
ec=$?
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1)); echo "PASS: --org '*' in a dir holding an allowlisted-owner filename → blocked"
else
  FAIL=$((FAIL+1)); echo "FAIL: --org '*' expanded against the cwd (exit $ec)"
fi
/bin/rm -rf "$TMP"

# --- Fail closed when argv names a target this parser did not consume -------
# The discriminating fixture is an ALLOWLISTED checkout: that is the normal
# agent state, and it is what made every previous parse miss fail OPEN. `issue`
# is not an ORG_SUBCMD, so `--owner` is not parsed; before the guard, detection
# found nothing, the cwd-remote fallback resolved the allowlisted local owner,
# and the call was allowed while argv was visibly naming a different one.
TMP=$(/usr/bin/mktemp -d)
(
  cd "$TMP"
  /usr/bin/git init -q
  /usr/bin/git remote add origin git@github.com:test-allowed-org/test-repo.git
  "$FILTER" issue list --owner disallowed-test-owner >/dev/null 2>&1
)
ec=$?
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1)); echo "PASS: unparsed target flag in allowlisted checkout → blocked, not inferred"
else
  FAIL=$((FAIL+1)); echo "FAIL: unparsed target flag inferred from cwd instead of blocking (exit $ec)"
fi
/bin/rm -rf "$TMP"

# Control on the guard's blast radius: ordinary argv in the same fixture must
# still pass through. A guard that blocks everything would satisfy the
# assertion above while breaking every real call. One row of bare argv is not
# enough — it cannot tell "does not fire on ordinary argv" from "fires on any
# argv carrying a guarded shape", which is what happened when `-o` was guarded
# unconditionally. The allow cases for `search --owner <allowed>` and
# `repo read-file -o` above are the rest of this control.
TMP=$(/usr/bin/mktemp -d)
(
  cd "$TMP"
  /usr/bin/git init -q
  /usr/bin/git remote add origin git@github.com:test-allowed-org/test-repo.git
  "$FILTER" issue list >/dev/null 2>&1
)
ec=$?
if [ "$ec" != "77" ]; then
  PASS=$((PASS+1)); echo "PASS: guard does not fire on ordinary argv (exit $ec)"
else
  FAIL=$((FAIL+1)); echo "FAIL: guard blocked ordinary argv"
fi
/bin/rm -rf "$TMP"

echo ""
echo "=== gh stack (github/gh-stack extension) ==="
# Receipt: `gh stack <sub> --help` (v0.3.0) lists NO --repo/-R flag on any
# subcommand; the repo comes from the checkout's git remote. The subcommands that
# talk to a remote take `--remote <name>`. So the target is the cwd remote, and
# only help/version output is target-free.
#
# Run from a git dir with NO remote: nothing can be determined, so only the
# help shapes may pass, and everything else must stay blocked.
assert_in_remoteless_dir() {
  local label="$1"; shift
  local expected="$1"; shift
  local tmp; tmp=$(/usr/bin/mktemp -d)
  (
    cd "$tmp"
    /usr/bin/git init -q
    "$FILTER" "$@" >/dev/null 2>&1
  )
  local ec=$?
  /bin/rm -rf "$tmp"
  if [ "$expected" = "block" ] && [ "$ec" = "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (blocked, no remote)"
  elif [ "$expected" = "allow" ] && [ "$ec" != "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (passed through, gh exit $ec)"
  else
    FAIL=$((FAIL+1)); echo "FAIL: $label  (expected $expected, exit $ec)"
    echo "       cmd: gh $*"
  fi
}
assert_in_remoteless_dir "stack --help, no remote"            allow stack --help
assert_in_remoteless_dir "stack -h, no remote"                allow stack -h
assert_in_remoteless_dir "stack (bare), no remote"            allow stack
assert_in_remoteless_dir "stack --version, no remote"         allow stack --version
assert_in_remoteless_dir "stack submit --help, no remote"     allow stack submit --help
assert_in_remoteless_dir "stack help submit, no remote"       allow stack help submit
assert_in_foreign_checkout "stack --help, foreign checkout"   allow stack --help
# Negative controls: a value flag swallows the next word, so these are NOT help.
assert_in_remoteless_dir "stack add -m --help is not help"    block stack add -m --help
assert_in_remoteless_dir "stack init -b --help is not help"   block stack init -b --help
assert_in_remoteless_dir "stack -m --help is not help"        block stack -m --help
assert_in_remoteless_dir "stack --help extra is not help"     block stack --help extra
# Undeterminable target stays blocked.
assert_in_remoteless_dir "stack view, no remote"              block stack view
assert_in_remoteless_dir "stack submit, no remote"            block stack submit
# Target from the cwd remote, same as every other repo-scoped command.
assert_in_allowlisted_checkout "stack view, allowlisted checkout"   allow stack view
assert_in_allowlisted_checkout "stack submit, allowlisted checkout" allow stack submit --auto
assert_in_foreign_checkout "stack view, foreign checkout"           block stack view
assert_in_foreign_checkout "stack submit, foreign checkout"         block stack submit
# --repo is not a gh stack flag, but if given it is gated like everywhere else.
assert_block "stack view --repo foreign owner"   stack view --repo github/x
# --remote must be origin: the gate reads remote.origin.url only.
assert_in_allowlisted_checkout "stack push --remote origin"   allow stack push --remote origin
assert_in_allowlisted_checkout "stack push --remote=origin"   allow stack push --remote=origin
assert_in_allowlisted_checkout "stack push --remote upstream" block stack push --remote upstream
assert_in_allowlisted_checkout "stack sync --remote=upstream" block stack sync --remote=upstream
assert_in_allowlisted_checkout "stack push --remote (no value)" block stack push --remote

# ---- gh stack: the remote is auto-detected, so gate every remote ------------
# Receipt: every `gh stack <sub> --remote` help line reads "defaults to
# auto-detected remote". Fixture: an allowlisted checkout (origin =
# test-allowed-org) with extra setup applied by $setup before the call, so a
# second remote, pushDefault, pushurl, rewrites and GH_REPO are all exercised.
assert_stack_fixture() {
  local label="$1"; shift
  local expected="$1"; shift
  local setup="$1"; shift
  local tmp; tmp=$(/usr/bin/mktemp -d)
  (
    cd "$tmp"
    /usr/bin/git init -q
    /usr/bin/git remote add origin git@github.com:test-allowed-org/test-repo.git
    eval "$setup"
    "$FILTER" "$@" >/dev/null 2>&1
  )
  local ec=$?
  /bin/rm -rf "$tmp"
  if [ "$expected" = "block" ] && [ "$ec" = "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (blocked)"
  elif [ "$expected" = "allow" ] && [ "$ec" != "77" ]; then
    PASS=$((PASS+1)); echo "PASS: $label (passed through, gh exit $ec)"
  else
    FAIL=$((FAIL+1)); echo "FAIL: $label  (expected $expected, exit $ec)"
    echo "       cmd: gh $*"
  fi
}
G=/usr/bin/git
FOREIGN=git@github.com:disallowed-test-owner/x.git
OKURL=git@github.com:test-allowed-org/x.git
assert_stack_fixture "stack push, foreign second remote"            block "$G remote add upstream $FOREIGN" stack push
assert_stack_fixture "stack submit --auto, foreign second remote"   block "$G remote add upstream $FOREIGN" stack submit --auto
assert_stack_fixture "stack push, pushDefault=foreign upstream"     block "$G remote add upstream $FOREIGN; $G config remote.pushDefault upstream" stack push
assert_stack_fixture "stack push --remote origin, foreign pushurl"  block "$G config remote.origin.pushurl $FOREIGN" stack push --remote origin
assert_stack_fixture "stack push, foreign pushurl, no flag"         block "$G config remote.origin.pushurl $FOREIGN" stack push
assert_stack_fixture "stack push, pushInsteadOf rewrites to foreign" block "$G config url.git@github.com:disallowed-test-owner/.pushInsteadOf git@github.com:test-allowed-org/" stack push
assert_stack_fixture "stack push, insteadOf rewrites to foreign"    block "$G config url.git@github.com:disallowed-test-owner/.insteadOf git@github.com:test-allowed-org/" stack push
assert_stack_fixture "stack push, saved gh-stack.remote is a URL"   block "$G config gh-stack.remote $FOREIGN" stack push
assert_stack_fixture "stack push, pushDefault is an unconfigured name" block "$G config remote.pushDefault elsewhere" stack push
assert_stack_fixture "stack push, non-github remote URL"            block "$G remote add local /tmp/somewhere" stack push
assert_stack_fixture "stack view, GH_REPO foreign"                  block "export GH_REPO=disallowed-test-owner/x" stack view
assert_stack_fixture "stack view, GH_REPO with host, foreign"       block "export GH_REPO=github.com/disallowed-test-owner/x" stack view
assert_stack_fixture "stack view, GH_REPO malformed"                block "export GH_REPO=nonsense" stack view
assert_stack_fixture "stack push, second remote allowlisted"        allow "$G remote add upstream $OKURL" stack push
assert_stack_fixture "stack push, pushurl allowlisted"              allow "$G config remote.origin.pushurl $OKURL" stack push
assert_stack_fixture "stack push --remote upstream, both allowlisted" allow "$G remote add upstream $OKURL" stack push --remote upstream
assert_stack_fixture "stack view, GH_REPO allowlisted"              allow "export GH_REPO=test-allowed-org/x" stack view
assert_stack_fixture "stack view, https URL allowlisted"            allow "$G remote set-url origin https://github.com/test-allowed-org/x" stack view
assert_stack_fixture "stack --help, GH_REPO foreign is still help"  allow "export GH_REPO=disallowed-test-owner/x" stack --help

# ---- gh stack link/checkout take PR URLs naming any OWNER/REPO ---------------
# Receipt: `gh stack link --help` "a PR URL (e.g. https://github.com/owner/repo/pull/123)";
# `gh stack checkout --help` "[<stack-number> | <pr-number> | <pr-url> | <branch>]".
# Same class as gh-filter#9. Every form, on both subcommands, from an
# allowlisted checkout (so the cwd/remote gates pass and only the URL decides).
for sub in link checkout; do
  for u in \
    "https://github.com/%s/x/pull/1" \
    "http://github.com/%s/x/pull/1" \
    "github.com/%s/x/pull/1" \
    "ssh://git@github.com/%s/x" \
    "git@github.com:%s/x.git"; do
    bad=$(printf "$u" disallowed-test-owner); good=$(printf "$u" test-allowed-org)
    # Round 4: only the shapes the helps document are read, [http(s)://]github.com/
    # OWNER/REPO[/pull/N]. ssh:// and scp-like forms appear in neither help, so even
    # an allowlisted owner is refused in those spellings.
    want=allow
    case "$u" in ssh://*|git@*) want=block ;; esac
    assert_stack_fixture "stack $sub foreign URL $bad"  block "true" stack "$sub" "$bad"
    assert_stack_fixture "stack $sub URL $good ($want, shape allowlist)" "$want" "true" stack "$sub" "$good"
  done
  assert_stack_fixture "stack $sub foreign URL as second arg"   block "true" stack "$sub" main https://github.com/disallowed-test-owner/x/pull/2
  assert_stack_fixture "stack $sub two allowed URLs"            allow "true" stack "$sub" https://github.com/test-allowed-org/x/pull/1 https://github.com/test-allowed-org/x/pull/2
  assert_stack_fixture "stack $sub allowed then foreign URL"    block "true" stack "$sub" https://github.com/test-allowed-org/x/pull/1 https://github.com/disallowed-test-owner/x/pull/2
  assert_stack_fixture "stack $sub other host URL"              block "true" stack "$sub" https://example.com/test-allowed-org/x/pull/1
  assert_stack_fixture "stack $sub github.com.evil host"        block "true" stack "$sub" https://github.com.evil.example/test-allowed-org/x/pull/1
  assert_stack_fixture "stack $sub userinfo host trick"         block "true" stack "$sub" https://github.com@evil.example/test-allowed-org/x/pull/1
  assert_stack_fixture "stack $sub plain PR number"             allow "true" stack "$sub" 12
  assert_stack_fixture "stack $sub branch name"                 allow "true" stack "$sub" feat/my-branch
done
assert_stack_fixture "stack link --base=<foreign URL>"          block "true" stack link --base=https://github.com/disallowed-test-owner/x 1 2
assert_stack_fixture "extension exec stack checkout foreign URL" block "true" extension exec stack checkout https://github.com/disallowed-test-owner/x/pull/1

# ---- one argv word carrying two references, `..`, or a case-folded host -----
# Round 3: the gate used to read only the FIRST owner in a word.
A=https://github.com/test-allowed-org/r/pull/1
F=https://github.com/disallowed-test-owner/r/pull/2
NL=$'\n'
for sub in link checkout; do
  assert_stack_fixture "stack $sub allowed + #foreign URL"        block "true" stack "$sub" "$A#$F"
  assert_stack_fixture "stack $sub two URLs joined by newline"    block "true" stack "$sub" "$A$NL$F"
  assert_stack_fixture "stack $sub two URLs joined by space"      block "true" stack "$sub" "$A $F"
  assert_stack_fixture "stack $sub allowed/../foreign"            block "true" stack "$sub" https://github.com/test-allowed-org/../disallowed-test-owner/r/pull/1
  assert_stack_fixture "stack $sub deep ../ traversal"            block "true" stack "$sub" https://github.com/test-allowed-org/r/pull/1/../../../../disallowed-test-owner/r/pull/1
  assert_stack_fixture "stack $sub GITHUB.COM foreign"            block "true" stack "$sub" GITHUB.COM/disallowed-test-owner/r/pull/1
  assert_stack_fixture "stack $sub Github.com foreign"            block "true" stack "$sub" Github.com/disallowed-test-owner/r/pull/1
  assert_stack_fixture "stack $sub HTTPS://GITHUB.COM foreign"    block "true" stack "$sub" HTTPS://GITHUB.COM/disallowed-test-owner/r/pull/1
  assert_stack_fixture "stack $sub GITHUB.COM allowed"            allow "true" stack "$sub" GITHUB.COM/test-allowed-org/r/pull/1
  assert_stack_fixture "stack $sub URL with ? query"              block "true" stack "$sub" "$A?x=1"
  assert_stack_fixture "stack $sub URL with percent"              block "true" stack "$sub" https://github.com/%66oreign/r/pull/1
  assert_stack_fixture "stack $sub URL with backslash"            block "true" stack "$sub" 'https://github.com/test-allowed-org\@evil/r'
  assert_stack_fixture "stack $sub github.com twice, no separator" block "true" stack "$sub" github.com/test-allowed-org/github.com/disallowed-test-owner/r
  assert_stack_fixture "stack $sub URL for allowed owner still ok" allow "true" stack "$sub" "$A"
done

# ---- round 4: a second owner/repo hidden in plain path segments --------------
# The shape is anchored end to end, so nothing may follow REPO or /pull/N.
O=test-allowed-org; FO=disallowed-test-owner
for sub in link checkout; do
  assert_stack_fixture "stack $sub allowed/x/y/foreign/r/pull/1"        block "true" stack "$sub" "https://github.com/$O/x/y/$FO/r/pull/1"
  assert_stack_fixture "stack $sub allowed/r/pull/1/foreign/r/pull/2"   block "true" stack "$sub" "https://github.com/$O/r/pull/1/$FO/r/pull/2"
  assert_stack_fixture "stack $sub bare github.com/allowed/x/foreign/…" block "true" stack "$sub" "github.com/$O/x/$FO/r/pull/1"
  assert_stack_fixture "stack $sub allowed/./foreign/r/pull/1"          block "true" stack "$sub" "https://github.com/$O/./$FO/r/pull/1"
  assert_stack_fixture "stack $sub allowed/r/pull/1;other-host URL"     block "true" stack "$sub" "https://github.com/$O/r/pull/1;https://x.example/$FO"
  assert_stack_fixture "stack $sub trailing slash"                      block "true" stack "$sub" "https://github.com/$O/r/"
  assert_stack_fixture "stack $sub /pull/N/files suffix"                block "true" stack "$sub" "https://github.com/$O/r/pull/1/files"
  assert_stack_fixture "stack $sub /pull/abc"                           block "true" stack "$sub" "https://github.com/$O/r/pull/abc"
  assert_stack_fixture "stack $sub repo name .."                        block "true" stack "$sub" "https://github.com/$O/.."
  assert_stack_fixture "stack $sub repo only, allowed"                  allow "true" stack "$sub" "https://github.com/$O/r"
  assert_stack_fixture "stack $sub exact documented shape, allowed"     allow "true" stack "$sub" "https://github.com/$O/r/pull/123"
  assert_stack_fixture "stack $sub exact shape, GITHUB.COM, allowed"    allow "true" stack "$sub" "HTTPS://GITHUB.COM/$O/r/pull/123"
done

# ---- gh extension exec <name> … must meet the checks of gh <name> … ----------
for ext in extension ext extensions; do
  assert_stack_fixture "$ext exec stack push --remote upstream"   block "true" "$ext" exec stack push --remote upstream
  assert_stack_fixture "$ext exec stack push, foreign 2nd remote" block "$G remote add upstream $FOREIGN" "$ext" exec stack push
  assert_stack_fixture "$ext exec stack --help"                   allow "true" "$ext" exec stack --help
  assert_stack_fixture "$ext exec stack view, allowlisted"        allow "true" "$ext" exec stack view
  assert_stack_fixture "$ext exec sub-issue --repo foreign"       block "true" "$ext" exec sub-issue list 1 --repo disallowed-test-owner/x
  assert_stack_fixture "$ext exec -x (flag for name)"             block "true" "$ext" exec -x stack view
done
assert_in_remoteless_dir "extension exec stack push --remote upstream, no repo" block extension exec stack push --remote upstream
assert_in_remoteless_dir "extension exec stack --help, no repo"                 allow extension exec stack --help

echo "=== Unconfigured filter (no allowlist) ==="
# Point GH_FILTER_CONFIG at a path that doesn't exist. The filter should
# block any repo-targeted call with exit 77 and the no-allowlist reason,
# NOT crash with set-u + empty-array errors.
NONEXISTENT=$(/usr/bin/mktemp -t gh-filter-no-config)
/bin/rm -f "$NONEXISTENT"  # ensure absence
GH_FILTER_CONFIG="$NONEXISTENT" "$FILTER" issue list --repo any/repo >/dev/null 2>&1
ec=$?
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1))
  echo "PASS: missing config → exit 77 (fails closed, not crash)"
else
  FAIL=$((FAIL+1))
  echo "FAIL: missing config — expected exit 77, got $ec"
fi

# The unconfigured section used to exercise only `issue list --repo any/repo`
# in all three of its config variants, so it could not see a new path that
# skipped the empty-allowlist deny. `--org @me` is exactly that path: it takes
# neither the TARGET_REPO nor the TARGET_ORG gate, and when it was introduced
# it exec'd unconditionally. "No allowlist" means the shim is not set up, and
# the answer to every call in that state is no — including one targeting the
# caller itself.
for selfarg in "--org @me" "--owner @me" "--owner=@me"; do
  # shellcheck disable=SC2086
  GH_FILTER_CONFIG="$NONEXISTENT" "$FILTER" secret list $selfarg >/dev/null 2>&1
  ec=$?
  if [ "$ec" = "77" ]; then
    PASS=$((PASS+1)); echo "PASS: no allowlist + $selfarg → exit 77 (self-target still gated)"
  else
    FAIL=$((FAIL+1)); echo "FAIL: no allowlist + $selfarg — expected 77, got $ec"
  fi
done

# Empty config file (no ALLOWED_OWNERS line). Same expectation.
EMPTY_CONFIG=$(/usr/bin/mktemp -t gh-filter-empty-config)
: > "$EMPTY_CONFIG"
GH_FILTER_CONFIG="$EMPTY_CONFIG" "$FILTER" issue list --repo any/repo >/dev/null 2>&1
ec=$?
/bin/rm -f "$EMPTY_CONFIG"
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1))
  echo "PASS: empty config → exit 77 (fails closed, not crash)"
else
  FAIL=$((FAIL+1))
  echo "FAIL: empty config — expected exit 77, got $ec"
fi

# Config with ALLOWED_OWNERS= (empty value). Same expectation.
BLANK_CONFIG=$(/usr/bin/mktemp -t gh-filter-blank-config)
/bin/echo "ALLOWED_OWNERS=" > "$BLANK_CONFIG"
GH_FILTER_CONFIG="$BLANK_CONFIG" "$FILTER" issue list --repo any/repo >/dev/null 2>&1
ec=$?
/bin/rm -f "$BLANK_CONFIG"
if [ "$ec" = "77" ]; then
  PASS=$((PASS+1))
  echo "PASS: ALLOWED_OWNERS= (blank) → exit 77 (fails closed, not crash)"
else
  FAIL=$((FAIL+1))
  echo "FAIL: ALLOWED_OWNERS= (blank) — expected exit 77, got $ec"
fi

echo ""
echo "=== Agent-identity injection ==="
# Stub "real gh" that reports the GH_TOKEN it was handed, so injection is
# directly observable. Stub token command that emits a fixed token.
IDENT_DIR=$(/usr/bin/mktemp -d)
STUB_GH="$IDENT_DIR/stub-gh"
TOK_CMD="$IDENT_DIR/tok-cmd"
EMPTY_TOK_CMD="$IDENT_DIR/empty-tok-cmd"
/bin/cat > "$STUB_GH" <<'EOF'
#!/bin/bash
echo "REALGH_TOKEN=${GH_TOKEN:-<none>}"
exit 0
EOF
/bin/cat > "$TOK_CMD" <<'EOF'
#!/bin/bash
echo "injected-token-xyz"
EOF
/bin/cat > "$EMPTY_TOK_CMD" <<'EOF'
#!/bin/bash
exit 0
EOF
/bin/chmod +x "$STUB_GH" "$TOK_CMD" "$EMPTY_TOK_CMD"

# assert_stdout LABEL EXPECTED_SUBSTRING -- <env KEY=VAL ...> -- <gh args...>
# Runs the filter with the given env, captures stdout, checks the substring.
assert_ident() {
  local label="$1" expect="$2"; shift 2
  local out
  out=$("$@" 2>/dev/null)
  if [[ "$out" == *"$expect"* ]]; then
    PASS=$((PASS+1)); echo "PASS: $label"
  else
    FAIL=$((FAIL+1)); echo "FAIL: $label  (wanted substring '$expect', got '$out')"
  fi
}

# 1. Agent context (marker set) → token injected.
assert_ident "agent marker → token injected" "REALGH_TOKEN=injected-token-xyz" \
  env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$TOK_CMD" \
      GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 \
      "$FILTER" api /user

# 2. Caller-set GH_TOKEN is honored (never overridden), even in agent context.
assert_ident "caller GH_TOKEN honored over injection" "REALGH_TOKEN=caller-abc" \
  env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$TOK_CMD" \
      GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 GH_TOKEN=caller-abc \
      "$FILTER" api /user

# 2b. Caller-set GITHUB_TOKEN is also honored (gh reads both).
assert_ident "caller GITHUB_TOKEN honored" "REALGH_TOKEN=<none>" \
  env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$TOK_CMD" \
      GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 GITHUB_TOKEN=gh-abc \
      "$FILTER" api /user
# (GITHUB_TOKEN set → stage returns early, injects nothing → stub sees no GH_TOKEN)

# 3. Non-agent, non-TTY (detached/cron) → FAIL CLOSED to the bot token, never
#    the ambient credential. In this harness stderr is not a TTY, so rule 4 fires.
assert_ident "no marker + no TTY → fail-closed to bot token" "REALGH_TOKEN=injected-token-xyz" \
  env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$TOK_CMD" \
      GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER \
      "$FILTER" api /user

# 4. Feature OFF (no AGENT_TOKEN_COMMAND) → stage is a no-op even if a marker is
#    present; the ambient credential passes through untouched.
assert_ident "feature off → no injection (ambient credential)" "REALGH_TOKEN=<none>" \
  env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 \
      "$FILTER" api /user

# 5. Fail-closed: AGENT_TOKEN_COMMAND missing/not executable → exit 78, no exec.
env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$IDENT_DIR/does-not-exist" \
    GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 \
    "$FILTER" api /user >/dev/null 2>&1
ec=$?
if [ "$ec" = "78" ]; then PASS=$((PASS+1)); echo "PASS: missing token command → exit 78 (fail-closed)"; \
  else FAIL=$((FAIL+1)); echo "FAIL: missing token command — expected 78, got $ec"; fi

# 6. Fail-closed: AGENT_TOKEN_COMMAND runs but emits nothing → exit 78, no exec.
env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$EMPTY_TOK_CMD" \
    GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 \
    "$FILTER" api /user >/dev/null 2>&1
ec=$?
if [ "$ec" = "78" ]; then PASS=$((PASS+1)); echo "PASS: empty token output → exit 78 (fail-closed)"; \
  else FAIL=$((FAIL+1)); echo "FAIL: empty token output — expected 78, got $ec"; fi

# 6b. Re-entry guard: a misconfigured AGENT_TOKEN_COMMAND that itself shells out
#     to `gh` (without providing a token) must fail closed (exit 78), never loop.
RECURSE_CMD="$IDENT_DIR/recurse-cmd"
/bin/cat > "$RECURSE_CMD" <<EOF
#!/bin/bash
# Simulate a token command that (wrongly) invokes gh — recurses through the shim.
env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$RECURSE_CMD" \\
    GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 "$FILTER" api /user
EOF
/bin/chmod +x "$RECURSE_CMD"
env GH_FILTER_REAL_GH="$STUB_GH" GH_FILTER_AGENT_TOKEN_COMMAND="$RECURSE_CMD" \
    GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER TEST_MARKER=1 \
    "$FILTER" api /user >/dev/null 2>&1
ec=$?
if [ "$ec" = "78" ]; then PASS=$((PASS+1)); echo "PASS: token command recursing into gh → exit 78 (guard, no loop)"; \
  else FAIL=$((FAIL+1)); echo "FAIL: re-entry guard — expected 78, got $ec"; fi

# 7. Human interactive (stderr is a TTY) → NO injection; ambient credential kept.
#    Allocate a pty via `script` so `[ -t 2 ]` is true.
#
#    `< /dev/null` is REQUIRED, not tidiness. macOS `script` calls tcgetattr on
#    its OWN stdin to clone terminal settings, so its behaviour depends on what
#    stdin it inherits — measured:
#
#      socket  -> "script: tcgetattr/ioctl: Operation not supported on socket",
#                 exit 1, no output
#      pipe    -> runs, but the capture comes back EMPTY
#      /dev/null or a regular file -> works; 0 failures in 60 consecutive runs
#
#    That is the whole of the ~6% flake this assertion used to carry (issue #6):
#    the verdict depended on how the suite itself had been invoked, not on the
#    filter. Pinning stdin removes the dependency.
#
#    The exit status is checked separately from the substring so an INSTRUMENT
#    failure can never be reported as a filter verdict — the distinction issue
#    #6 asked for.
if command -v script >/dev/null 2>&1; then
  tty_raw=$(script -q /dev/null env GH_FILTER_REAL_GH="$STUB_GH" \
      GH_FILTER_AGENT_TOKEN_COMMAND="$TOK_CMD" GH_FILTER_AGENT_MARKER_ENVS=TEST_MARKER \
      "$FILTER" api /user < /dev/null 2>&1)
  tty_ec=$?
  tty_out=$(printf '%s' "$tty_raw" | /usr/bin/tr -d '\r')
  if [ "$tty_ec" != "0" ] || [ -z "$tty_out" ]; then
    FAIL=$((FAIL+1))
    echo "FAIL: human TTY — INSTRUMENT failure, not a filter verdict (script exit $tty_ec, output '$tty_out')"
  elif [[ "$tty_out" == *"REALGH_TOKEN=<none>"* ]]; then
    PASS=$((PASS+1)); echo "PASS: human TTY (no marker) → no injection, ambient credential"
  else
    FAIL=$((FAIL+1)); echo "FAIL: human TTY passthrough  (got '$tty_out')"
  fi
else
  echo "SKIP: human-TTY test (no 'script' binary to allocate a pty)"
fi

/bin/rm -rf "$IDENT_DIR"

echo ""
echo "================================================================"
echo "Total: $((PASS+FAIL)) | Passed: $PASS | Failed: $FAIL"
echo "================================================================"
[ "$FAIL" = "0" ]
