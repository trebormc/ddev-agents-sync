#!/usr/bin/env bats

# Bats is a testing framework for Bash
# Documentation https://bats-core.readthedocs.io/en/stable/
# Bats libraries documentation https://github.com/ztombol/bats-docs

# For local tests, install bats-core, bats-assert, bats-file, bats-support
# And run this in the add-on root directory:
#   bats ./tests/test.bats
# To exclude release tests:
#   bats ./tests/test.bats --filter-tags '!release'
# For debugging:
#   bats ./tests/test.bats --show-output-of-passing-tests --verbose-run --print-output-on-failure

setup() {
  set -eu -o pipefail

  export GITHUB_REPO=trebormc/ddev-agents-sync

  TEST_BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
  export BATS_LIB_PATH="${BATS_LIB_PATH}:${TEST_BREW_PREFIX}/lib:/usr/lib/bats"
  bats_load_library bats-assert
  bats_load_library bats-file
  bats_load_library bats-support

  export DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." >/dev/null 2>&1 && pwd)"
  export PROJNAME="test-$(basename "${GITHUB_REPO}")"
  mkdir -p "${HOME}/tmp"
  export TESTDIR="$(mktemp -d "${HOME}/tmp/${PROJNAME}.XXXXXX")"
  export DDEV_NONINTERACTIVE=true
  export DDEV_NO_INSTRUMENTATION=true
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  cd "${TESTDIR}"
  run ddev config --project-name="${PROJNAME}" --project-tld=ddev.site
  assert_success
  run ddev start -y
  assert_success
}

health_checks() {
  sleep 10
  # Verify agents-sync container is running
  run ddev exec -s agents-sync bash -c "echo ok"
  assert_success
  # Verify sync script is available
  run ddev exec -s agents-sync test -x /usr/local/bin/sync.sh
  assert_success
}

teardown() {
  set -eu -o pipefail
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -e "${GITHUB_ENV:-}" ] && echo "TESTDIR=${HOME}/tmp/${PROJNAME}" >> "${GITHUB_ENV}"
  else
    [ "${TESTDIR}" != "" ] && rm -rf "${TESTDIR}"
  fi
}

@test "install from directory" {
  set -eu -o pipefail
  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
}

@test "sync removes what no repo provides, unless a repo could not be read" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks

  local plant='mkdir -p /agents-claude/skills/gone && touch /agents-claude/skills/gone/SKILL.md /agents-opencode/rules/gone.md'

  # A repo that cannot be read: the merge is incomplete, so nothing goes.
  run ddev exec -s agents-sync bash -c "${plant}; AGENTS_REPOS=\"\${AGENTS_REPOS},/nonexistent/repo\" /usr/local/bin/sync.sh"
  assert_success
  assert_output --partial "Incomplete merge"
  run ddev exec -s agents-sync test -f /agents-claude/skills/gone/SKILL.md
  assert_success
  run ddev exec -s agents-sync test -f /agents-opencode/rules/gone.md
  assert_success

  # A complete merge removes both, and leaves the real content in place.
  run ddev exec -s agents-sync /usr/local/bin/sync.sh
  assert_success
  assert_output --partial "Removed skills/gone from /agents-claude"
  run ddev exec -s agents-sync test ! -e /agents-claude/skills/gone
  assert_success
  run ddev exec -s agents-sync test ! -e /agents-opencode/rules/gone.md
  assert_success
  run ddev exec -s agents-sync test -f /agents-claude/skills/arena-protocol/SKILL.md
  assert_success
}

@test "delegation settings and ai-delegate reach both data volumes" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks

  # Defaults: every role is "self", and the script refuses to delegate.
  run ddev exec -s agents-sync grep -x 'AI_REVIEW_HARNESS=self' /agents-claude/delegation.env
  assert_success
  run ddev exec -s agents-sync test -x /agents-opencode/bin/ai-delegate
  assert_success
  run ddev exec -s agents-sync bash -c 'echo brief | AI_DELEGATE_ENV=/agents-claude/delegation.env /agents-claude/bin/ai-delegate --role review'
  assert_failure 3
  # The timeout must be whole seconds: it is passed to `timeout` in the target too.
  run ddev exec -s agents-sync bash -c 'echo brief | AI_DELEGATE_ENV=/agents-claude/delegation.env /agents-claude/bin/ai-delegate --role review --harness opencode --timeout 5m'
  assert_failure 2
  assert_output --partial "whole number of seconds"

  # Codex gets its own translated set: AGENTS.md with the rules, TOML agent
  # roles, and a git hook that blocks with exit 2 and the reason on stderr.
  run ddev exec -s agents-sync grep -q '<!-- rule: git-workflow -->' /agents-codex/AGENTS.md
  assert_success
  run ddev exec -s agents-sync bash -c 'ls /agents-codex/agents/*.toml | wc -l'
  refute_output "0"
  run ddev exec -s agents-sync grep -q '^developer_instructions = ' /agents-codex/agents/code-review.toml
  assert_success
  run ddev exec -s agents-sync bash -c 'jq -r ".hooks.PreToolUse[0].hooks[0].command" /agents-codex/hooks.generated.json > /tmp/h.sh && printf "%s" "{\"tool_input\":{\"command\":\"git tag v1\"}}" | bash /tmp/h.sh'
  assert_failure 2

  # An unknown harness falls back to self instead of sending work anywhere.
  run ddev exec -s agents-sync bash -c 'AI_DELEGATE_HARNESS=bogus /usr/local/bin/sync.sh'
  assert_output --partial "is not self, opencode, claude or codex"
  run ddev exec -s agents-sync grep -x 'AI_DELEGATE_HARNESS=self' /agents-opencode/delegation.env
  assert_success
}

# bats test_tags=release
@test "install from release" {
  set -eu -o pipefail
  echo "# ddev add-on get ${GITHUB_REPO} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${GITHUB_REPO}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
}
