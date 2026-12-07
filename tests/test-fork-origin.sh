#!/bin/bash
# Runs the action's run block in a job clone whose origin is a fork. The fork holds a record of the
# pull request's patch-id and a main branch at the pull request's head. The base repository holds no
# record at first. The check must read the base branch and the records of the base repository.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@invalid \
  GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@invalid
FAIL=0
# The path comes from mktemp and can hold characters that a grep pattern reads as syntax, such as [ and ].
WORK_RE="$(printf %s "$WORK" | sed 's/[][\\.*^$]/\\&/g')"
expect() {  # expect <pattern> <file> <label>
  if grep -q -- "$1" "$2"; then echo "ok: $3"; else echo "FAIL: $3"; FAIL=1; fi
}
reject() {  # reject <pattern> <file> <label>
  if grep -q -- "$1" "$2"; then echo "FAIL: $3"; FAIL=1; else echo "ok: $3"; fi
}
same() {  # same <expected> <actual> <label>
  if [ "$1" = "$2" ]; then echo "ok: $3"; else echo "FAIL: $3 (expected $1, got $2)"; FAIL=1; fi
}

# The run block of the action, without its indent.
awk '/run: \|/{on=1; next} on && /^        /{sub(/^        /, ""); print; next} on{exit}' \
  "$ROOT/action.yml" > "$WORK/run.sh"

git init --quiet --bare --initial-branch=main "$WORK/base.git"
git clone --quiet "$WORK/base.git" "$WORK/dev" 2>/dev/null
cd "$WORK/dev" || exit 1
printf 'def first():\n    return 1\n' > app.py
git add app.py && git commit --quiet -m "Add app" && git push --quiet origin main
git clone --quiet --bare "$WORK/base.git" "$WORK/fork.git"
git checkout --quiet -b feat
printf 'def first():\n    return 2\n' > app.py
git commit --quiet -am "Change app"
HEAD_SHA="$(git rev-parse HEAD)"
# The fork's main is the pull request's head: a check that compares against the fork's main finds no change.
git push --quiet "$WORK/fork.git" feat "feat:main"

# The job clone checks out the fork as origin.
git clone --quiet "$WORK/fork.git" "$WORK/job" 2>/dev/null
FORK_MAIN="$(git -C "$WORK/job" rev-parse refs/remotes/origin/main)"
run_action() {  # run_action <out> [base repository URL]: the run block in the job clone, without a token
  # WRAP names a folder whose git script runs instead of git. JOB and JOB_HEAD name another clone and head.
  local job="${JOB:-$WORK/job}" head="${JOB_HEAD:-$HEAD_SHA}"
  (cd "$job" && git checkout --quiet "$head" && mkdir -p "$WORK/runner" && \
    PATH="${WRAP:+$WRAP:}$PATH" BASE_REF=main HEAD_SHA="$head" BASE_REPO_URL="${2-$WORK/base.git}" PR_NUMBER=1 GH_TOKEN= \
    MISSING_CONCLUSION=neutral REPOSITORY=ShovelsAI/fixture RUN_URL=https://example.invalid/run \
    RUNNER_TEMP="$WORK/runner" GITHUB_ACTION_PATH="$ROOT" bash -e "$WORK/run.sh" > "$1" 2>&1)
}
push_record() {  # push_record <remote> <patch-id>: a record of the patch-id with outcome converged
  local commit
  commit="$(printf 'swiss-review record\n\n{"outcome": "converged", "patch_id": "%s"}\n' "$2" \
    | git commit-tree "$(git mktree < /dev/null)")"
  git push --quiet "$1" "+$commit:refs/swiss-review/6/$2"
}

run_action "$WORK/first.txt"
same 1 "$?" "a pull request without a record fails the job of a tokenless run"
PATCH_ID="$(sed -n 's/^The pull request.s patch-id is \([0-9a-f]\{40\}\)\.$/\1/p' "$WORK/first.txt")"
if [ -z "$PATCH_ID" ]; then
  echo "FAIL: the check compares the head with the base repository's main, not the fork's main"
  cat "$WORK/first.txt"; exit 1
fi
same "$FORK_MAIN" "$(git -C "$WORK/job" rev-parse refs/remotes/origin/main)" \
  "the check leaves the remote-tracking ref of the fork's main unchanged"
same "" "$(git -C "$WORK/job" for-each-ref refs/swiss-review-check-base/)" \
  "the check deletes the ref that held the fetched base branch"

# git scripts that run a step before the real git reads the fetched base commit.
REAL_GIT="$(command -v git)"
wrap() {  # wrap <folder> <step>: a git script in <folder> that runs <step> before git rev-parse --verify
  mkdir -p "$1"
  printf '#!/bin/bash\nif [ "$1" = rev-parse ] && [ "$2" = --verify ]; then %s; fi\nexec %s "$@"\n' \
    "$2" "$REAL_GIT" > "$1/git"
  chmod +x "$1/git"
}
# Another fetch in the checkout replaces FETCH_HEAD with the fork's main, which is the pull request's head.
wrap "$WORK/race" "$REAL_GIT fetch --quiet --no-tags origin refs/heads/main"
WRAP="$WORK/race" run_action "$WORK/race.txt"
same 1 "$?" "a fetch between the base fetch and its read does not change the result"
expect "^No record: $WORK_RE/base.git has no record of patch-id $PATCH_ID" "$WORK/race.txt" \
  "a fetch between the base fetch and its read does not change the base commit"
# A cancelled step gets TERM after the base fetch. The name of the ref of the run ends in the PID of the step.
wrap "$WORK/cancel" 'p="${4#refs/swiss-review-check-base/}"; kill -TERM "${p%%^*}"'
WRAP="$WORK/cancel" run_action "$WORK/cancel.txt"
same 143 "$?" "a TERM after the base fetch stops the step"
same "" "$(git -C "$WORK/job" for-each-ref refs/swiss-review-check-base/)" \
  "a cancelled step deletes the ref that held the fetched base branch"

# A caller can pass a remote URL with a token in it. No message prints the token.
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://x-access-token:secret-token-1@127.0.0.1:9/base.git" > "$WORK/token.txt" 2>&1)
same 2 "$?" "a remote that cannot be reached stops the check with an error"
reject "secret-token-1" "$WORK/token.txt" "no message prints the token of the remote URL"
expect "https://127.0.0.1:9/base.git" "$WORK/token.txt" "the message names the remote without its token"
# A password can hold an @ sign. The user and password part ends at the last @ sign.
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:secret@token-7@127.0.0.1:9/base.git" > "$WORK/at-password.txt" 2>&1)
reject "token-7" "$WORK/at-password.txt" "no message prints the part of a password after an @ sign"
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:secret token-9@127.0.0.1:9/base.git" > "$WORK/space-password.txt" 2>&1)
same 2 "$?" "a remote URL with whitespace stops the check with an error"
reject "token-9" "$WORK/space-password.txt" "no message prints a password with whitespace"
# A password can hold a ? or # sign. A ? or # before the last @ sign leaves only the scheme of the URL.
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:start-8?token-8@127.0.0.1:9/base.git" > "$WORK/question-password.txt" 2>&1)
reject "start-8" "$WORK/question-password.txt" "no message prints the part of a password before a ? sign"
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:start-10#token-10@127.0.0.1:9/base.git" > "$WORK/hash-password.txt" 2>&1)
reject "start-10" "$WORK/hash-password.txt" "no message prints the part of a password before a # sign"
# A password can hold a / sign. An @ sign after the first / leaves only the scheme of the URL.
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:start-11/token-11@127.0.0.1:9/base.git" > "$WORK/slash-password.txt" 2>&1)
reject "start-11\|token-11" "$WORK/slash-password.txt" "no message prints a password with a / sign"
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:start-12/middle-12?token-12@127.0.0.1:9/base.git" > "$WORK/slash-question.txt" 2>&1)
reject "start-12\|middle-12" "$WORK/slash-question.txt" "no message prints a password with a / sign before a ? sign"
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://reader:start-13/middle-13#token-13@127.0.0.1:9/base.git" > "$WORK/slash-hash.txt" 2>&1)
reject "start-13\|middle-13" "$WORK/slash-hash.txt" "no message prints a password with a / sign before a # sign"
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" \
  --remote "https://127.0.0.1:9/base.git?access_token=secret-token-2" > "$WORK/query-token.txt" 2>&1)
same 2 "$?" "a remote with a query token that cannot be reached stops the check with an error"
reject "secret-token-2" "$WORK/query-token.txt" "no error message prints the query token of the remote URL"
# The same URL reaches the base repository through insteadOf. The no-record message names the remote.
QUERY_URL="https://review.invalid/base.git?access_token=secret-token-3"
(cd "$WORK/job" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$WORK/base.git.insteadOf" \
  GIT_CONFIG_VALUE_0="$QUERY_URL" python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" --remote "$QUERY_URL" > "$WORK/query-record.txt" 2>&1)
same 3 "$?" "a pull request without a record on a remote with a query token gives no-record"
reject "secret-token-3" "$WORK/query-record.txt" "no no-record message prints the query token of the remote URL"
expect "^No record: https://review.invalid/base.git has no record" "$WORK/query-record.txt" \
  "the no-record message names the remote without its query"
# An @ sign in the query of a URL with no path. The ? before it could be part of a password, so only the scheme stays.
AT_URL="https://review.invalid?login=user@example.invalid&access_token=secret-token-4"
(cd "$WORK/job" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$WORK/base.git.insteadOf" \
  GIT_CONFIG_VALUE_0="$AT_URL" python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" --remote "$AT_URL" > "$WORK/at-query.txt" 2>&1)
same 3 "$?" "a pull request without a record on a remote with an @ sign in its query gives no-record"
reject "secret-token-4" "$WORK/at-query.txt" "no message prints the token after an @ sign in the query"
expect "^No record: https:// has no record" "$WORK/at-query.txt" \
  "the no-record message keeps only the scheme of a URL with a ? before an @ sign"
# git config rewrites the base repository URL to an unreachable one with a token.
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.https://127.0.0.1:9/base.git?access_token=secret-token-5.insteadOf" \
  GIT_CONFIG_VALUE_0="https://review.invalid/base.git" run_action "$WORK/fetch-token.txt" "https://review.invalid/base.git"
same 1 "$?" "a failed base fetch fails the job of a tokenless run"
reject "secret-token-5" "$WORK/fetch-token.txt" "the failed base fetch prints no token of the rewritten URL"
expect "^The fetch of the base branch main from https://review.invalid/base.git failed with git exit code [0-9]" \
  "$WORK/fetch-token.txt" "the failed base fetch names the event's URL and git's exit code"
# git's error text ends the rewritten URL at a space, so a token after the space would print.
GIT_CONFIG_COUNT=1 \
  GIT_CONFIG_KEY_0="url.https://127.0.0.1:9/base.git?label=two words&access_token=secret-token-10.insteadOf" \
  GIT_CONFIG_VALUE_0="https://review.invalid/base.git" run_action "$WORK/fetch-space-token.txt" "https://review.invalid/base.git"
same 1 "$?" "a failed base fetch through a URL with a space fails the job"
reject "secret-token-10" "$WORK/fetch-space-token.txt" "the failed base fetch prints no token after a space in the URL"
# git config rewrites the record repository URL to an unreachable one with a token after a space.
(cd "$WORK/job" && GIT_CONFIG_COUNT=1 \
  GIT_CONFIG_KEY_0="url.https://127.0.0.1:9/base.git?label=two words&access_token=secret-token-11.insteadOf" \
  GIT_CONFIG_VALUE_0="https://review.invalid/base.git" python3 -I "$ROOT/swiss_review_check.py" --base-ref main \
  --head "$HEAD_SHA" --base-commit "$(git -C "$WORK/base.git" rev-parse main)" --remote https://review.invalid/base.git \
  > "$WORK/lookup-space-token.txt" 2>&1)
same 2 "$?" "a failed record lookup stops the check with an error"
reject "secret-token-11" "$WORK/lookup-space-token.txt" "the failed record lookup prints no token after a space in the URL"
expect "^swiss-review check: The lookup of the records on https://review.invalid/base.git failed\.$" \
  "$WORK/lookup-space-token.txt" "the failed record lookup names the remote"
# A remote other than origin needs the base commit: origin is the fork, whose main is the pull request's head.
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" \
  --remote "$WORK/base.git" > "$WORK/remote-no-base.txt" 2>&1)
same 2 "$?" "the check stops with an error on a remote other than origin without the base commit"
expect "needs --base-commit" "$WORK/remote-no-base.txt" "the error names the missing base commit"
# A configured remote whose name starts with a hyphen.
git -C "$WORK/job" remote add -- -upstream "$WORK/base.git"
(cd "$WORK/job" && python3 -I "$ROOT/swiss_review_check.py" --base-ref main --head "$HEAD_SHA" --remote=-upstream \
  --base-commit "$(git -C "$WORK/base.git" rev-parse main)" > "$WORK/hyphen-remote.txt" 2>&1)
same 3 "$?" "a pull request without a record on a remote whose name starts with a hyphen gives no-record"

push_record "$WORK/fork.git" "$PATCH_ID"
run_action "$WORK/fork-record.txt"
same 1 "$?" "a record on the fork fails the job of a tokenless run"
reject "^Pass:" "$WORK/fork-record.txt" "a record on the fork does not pass the check"
expect "^No record: $WORK_RE/base.git has no record of patch-id $PATCH_ID" "$WORK/fork-record.txt" \
  "the check reads the records of the base repository and names it"

push_record "$WORK/base.git" "$PATCH_ID"
run_action "$WORK/base-record.txt"
same 0 "$?" "a record on the base repository passes the job"
expect "^Pass: refs/swiss-review/6/$PATCH_ID" "$WORK/base-record.txt" \
  "a record on the base repository passes the check"
git -C "$WORK/job" config i18n.logOutputEncoding UTF-16LE
run_action "$WORK/utf16-record.txt"
same 0 "$?" "a record passes in a checkout whose log output encoding is UTF-16"
git -C "$WORK/job" config --unset i18n.logOutputEncoding
# A record that its writer signed, read in a checkout that shows signatures in log output.
ssh-keygen -q -t ed25519 -N '' -C test@invalid -f "$WORK/signing-key"
printf 'test@invalid %s\n' "$(cat "$WORK/signing-key.pub")" > "$WORK/allowed-signers"
UNSIGNED="$(git -C "$WORK/base.git" rev-parse "refs/swiss-review/6/$PATCH_ID")"
SIGNED="$(git -C "$WORK/base.git" show -s --format=%B "$UNSIGNED" | git -C "$WORK/base.git" -c gpg.format=ssh \
  -c user.signingKey="$WORK/signing-key" commit-tree -S "$(git -C "$WORK/base.git" mktree < /dev/null)")"
git -C "$WORK/base.git" update-ref "refs/swiss-review/6/$PATCH_ID" "$SIGNED"
git -C "$WORK/job" config log.showSignature true
git -C "$WORK/job" config gpg.ssh.allowedSignersFile "$WORK/allowed-signers"
run_action "$WORK/signed-record.txt"
same 0 "$?" "a signed record passes in a checkout that shows signatures in log output"
git -C "$WORK/job" config --unset log.showSignature
git -C "$WORK/job" config --unset gpg.ssh.allowedSignersFile
git -C "$WORK/base.git" update-ref "refs/swiss-review/6/$PATCH_ID" "$UNSIGNED"

run_action "$WORK/no-base.txt" ""
same 1 "$?" "an event without a pull request base repository fails the job"
expect "has no pull request base repository" "$WORK/no-base.txt" \
  "an event without a pull request base repository stops with an error"
reject "^Pass:" "$WORK/no-base.txt" "an event without a pull request base repository never passes"

# The base branch moves a submodule pointer after the checkout, and the runner cannot reach the submodule.
git init --quiet --bare --initial-branch=main "$WORK/lib.git"
git clone --quiet "$WORK/lib.git" "$WORK/lib-dev" 2>/dev/null
git -C "$WORK/lib-dev" commit --quiet --allow-empty -m "Add lib" && git -C "$WORK/lib-dev" push --quiet origin main
git -C "$WORK/dev" checkout --quiet main
git -C "$WORK/dev" -c protocol.file.allow=always submodule --quiet add "$WORK/lib.git" lib 2>/dev/null
git -C "$WORK/dev" commit --quiet -m "Add lib" && git -C "$WORK/dev" push --quiet origin main
git -c protocol.file.allow=always clone --quiet --recurse-submodules "$WORK/base.git" "$WORK/job-sub" 2>/dev/null
git -C "$WORK/job-sub" checkout --quiet -b feat-sub
printf 'note\n' > "$WORK/job-sub/note.txt"
git -C "$WORK/job-sub" add note.txt && git -C "$WORK/job-sub" commit --quiet -m "Add a note"
git -C "$WORK/lib-dev" commit --quiet --allow-empty -m "Move lib" && git -C "$WORK/lib-dev" push --quiet origin main
git -C "$WORK/dev/lib" fetch --quiet origin && git -C "$WORK/dev/lib" checkout --quiet origin/main
git -C "$WORK/dev" commit --quiet -am "Move lib" && git -C "$WORK/dev" push --quiet origin main
mv "$WORK/lib.git" "$WORK/lib-gone.git"
JOB="$WORK/job-sub" JOB_HEAD="$(git -C "$WORK/job-sub" rev-parse HEAD)" run_action "$WORK/submodule.txt"
same 1 "$?" "a pull request without a record beside an unreachable submodule fails the job of a tokenless run"
expect "^No record: $WORK_RE/base.git has no record of patch-id" "$WORK/submodule.txt" \
  "the base fetch does not fetch a submodule whose pointer the base branch moved"

exit "$FAIL"
