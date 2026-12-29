#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Check release-status.sh offline, against a fake P3M and CRAN served on 127.0.0.1 and a `gh` stub:
# nothing reaches GitHub, P3M or CRAN.
#
#   1. Without a draft, or with a version P3M does not list yet, the run is green and writes nothing.
#   2. On the default path, a real run checks the target, writes the annotated tag with the NEWS.md section,
#      publishes the draft, merges the default branch into the release branch, commits the development bump,
#      merges the release pull request at that commit, and comments, in that order.
#   3. A dry run writes nothing and says what it would write.
#   4. On the fast path, the bump goes to the default branch and the empty checklist pull request is closed;
#      where the branch refuses the push, the bump is handed over and the pull request stays open.
#   5. A merge of the default branch that conflicts is handed over after the tag and the release, and the run stays green.
#   6. A tag on the target is kept, and a tag elsewhere fails.
#   7. A target that is no SHA or carries another version fails; a later version on P3M still finishes an older draft
#      whose tarball CRAN holds, and stops one CRAN never published or cannot be asked about;
#      a release branch that does not reach the target, one from a fork, or one carrying another version is handed over;
#      the default branch or the open pull requests that cannot be read fail before any write.
#   8. A published release whose checklist pull request is open is finished by the next run, after a kill
#      between publishing and commenting or after a partial finish, and one whose pull request is closed is left alone.
#   9. For a release pull request merged before the acceptance, it tags and publishes, and hands over the bump,
#      with the merge of the released commit where the default branch does not reach it.
#  10. A four-component release such as 1.4.2.1 is tagged `v1.4.2.1` and bumped to 1.4.2.1.9000.
#
# Usage:
#   actions/release-status/release-status-test.sh

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=../cran-lib/test-lib.sh
. "$HERE/../cran-lib/test-lib.sh"
gh_stub

export GH_REPO=owner/fakepkg GITHUB_SERVER_URL=https://github.example GITHUB_REPOSITORY=owner/fakepkg GITHUB_RUN_ID=99
R=repos/owner/fakepkg
SHA=0123456789abcdef0123456789abcdef01234567
HEAD=1111111111111111111111111111111111111111
MAIN=2222222222222222222222222222222222222222
SUMMARY=$SCRATCH/summary.md

# --- the fake P3M and CRAN ----------------------------------------------------

SRV=$SCRATCH/srv
ARCHIVED=$SRV/cran/src/contrib/Archive/fakepkg/fakepkg_1.0.1.tar.gz
mkdir -p "$SRV/p3m/src/contrib" "${ARCHIVED%/*}"
p3m_lists() { # <version>
  printf 'Package: other\nVersion: 1.0\n\nPackage: fakepkg\nVersion: %s\n' "$1" | gzip >"$SRV/p3m/src/contrib/PACKAGES.gz"
}
p3m_lists 1.0.0

python3 -I -u -m http.server --bind 127.0.0.1 --directory "$SRV" 0 >"$SCRATCH/server.log" 2>&1 &
# shellcheck disable=SC2034  # read at exit, through CLEANUP
SERVER_PID=$!
# shellcheck disable=SC2016  # evaluated at exit
CLEANUP+=('kill "$SERVER_PID" 2>/dev/null')
PORT=
for _ in $(seq 100); do
  PORT=$(sed -n 's/.*port \([0-9]*\).*/\1/p' "$SCRATCH/server.log" | head -n 1)
  [ -z "$PORT" ] || break
  sleep 0.1
done
[ -n "$PORT" ] || {
  echo "the fake P3M did not start" >&2
  exit 1
}
export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
export P3M_REPO_URL=http://127.0.0.1:$PORT/p3m CRAN_URL=http://127.0.0.1:$PORT/cran

run() {
  local rc=0 out
  : >"$SUMMARY"
  : >"$SCRATCH/output"
  : >"$SCRATCH/writes"
  out=$(GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY=$SUMMARY GITHUB_OUTPUT=$SCRATCH/output "$HERE/release-status.sh" "$@" 2>&1) || rc=$?
  printf '%s\nexit %s\n' "$out" "$rc"
}
b64() { printf '%s' "$1" | base64 -w0; }
draft() { # <id> <tag>
  printf '{"id": %s, "tag_name": "%s", "draft": true, "target_commitish": "%s", "html_url": "https://github.example/owner/fakepkg/releases/%s", "body": "- Fix.\\n\\n<!-- cran-submission: fakepkg %s -->"}' \
    "$1" "$2" "$SHA" "$1" "${2#v}"
}
# The order of the writes, one method and path per line.
order() { grep -E '^(POST|PATCH|PUT|DELETE) ' "$SCRATCH/writes" | cut -d' ' -f1-2 | paste -s -d '|' -; }

# Runs the handed-over commands, pasted as one block, with a `git` that logs each call and fails at <failing command>.
run_block() { # <failing command> <writes>
  mkdir -p "$SCRATCH/conflict"
  # shellcheck disable=SC2016  # sed addresses, not expansions
  sed -n '/^```sh$/,/^```$/p' <<<"$2" | sed '1d;$d' >"$SCRATCH/block.sh"
  # shellcheck disable=SC2016  # expanded by the stub
  printf '#!/bin/sh\necho "git $*" >>"%s"\n[ "$1" != %s ]\n' "$SCRATCH/git.log" "$1" >"$SCRATCH/conflict/git"
  printf '#!/bin/sh\n' >"$SCRATCH/conflict/curl"
  chmod +x "$SCRATCH/conflict/git" "$SCRATCH/conflict/curl"
  : >"$SCRATCH/git.log"
  PATH="$SCRATCH/conflict:$PATH" bash "$SCRATCH/block.sh" >/dev/null 2>&1 || true
}
# They stop where `git merge` fails: nothing is committed or pushed.
stops_at_conflict() { # <name> <writes>
  run_block merge "$2"
  has "$1 stops the commands at the merge" "$(tail -n 1 "$SCRATCH/git.log")" "git merge --no-edit"
}
# Where the bump is there already, `git diff --quiet` finds no change and `git commit` would fail: they go on to the push.
passes_a_bump() { # <name> <writes> <branch>
  run_block commit "$2"
  is "$1 does not stop the commands before the push" "$(tail -n 1 "$SCRATCH/git.log")" "git push origin $3"
}

NEWS_REL=$'# fakepkg 1.0.1 (2026-11-02)\n\n- Fix.\n\n# fakepkg 1.0.0\n\n- First.\n'
answer "$R/releases?per_page=100" "[{\"id\": 3, \"tag_name\": \"v1.0.0\", \"draft\": false, \"body\": \"<!-- cran-submission: fakepkg 1.0.0 -->\"}]"
answer "$R/pulls?state=open&per_page=100" '[]'
answer "$R" '{"default_branch": "main"}'

section "no draft"
out=$(run)
has "it succeeds" "$out" "exit 0"
has "it says there is nothing to do" "$(cat "$SUMMARY")" "No draft release of a CRAN submission"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""

answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1), $(draft 8 v9)]"

section "a version P3M does not list yet"
out=$(run)
has "it succeeds" "$out" "exit 0"
has "it reports the version P3M lists" "$(cat "$SUMMARY")" "fakepkg 1.0.1 is not on P3M yet"
has "and which version that is" "$(cat "$SUMMARY")" "lists fakepkg 1.0.0"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""
has "a draft whose tag name is not its marker's is skipped" "$out" "skipped: https://github.example/owner/fakepkg/releases/8"

p3m_lists 1.0.1
MARK='<!-- release-checklist: fakepkg 1.0.1 -->'
answer "$R/pulls?state=open&per_page=100" "[{\"number\": 12, \"author_association\": \"OWNER\", \"user\": {\"login\": \"maint\", \"type\": \"User\"}, \"head\": {\"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"body\": \"$MARK\\n# Release\"}]"
answer "$R/collaborators/maint/permission" '{"permission": "admin"}'
answer "$R/git/matching-refs/tags/v1.0.1" '[{"ref": "refs/tags/v1.0.10"}]'
answer "$R/contents/NEWS.md?ref=$SHA" "{\"content\": \"$(b64 "$NEWS_REL")\"}"
answer "$R/contents/DESCRIPTION?ref=$SHA" "{\"content\": \"$(b64 $'Package: fakepkg\nVersion: 1.0.1\nDate: 2026-11-02\n')\"}"
answer "POST $R/git/tags" '{"sha": "7a67a67a67a67a67a67a67a67a67a67a67a67a67"}'
answer "POST $R/git/refs" '{"ref": "refs/tags/v1.0.1"}'
answer "$R/pulls/12" '{"changed_files": 3, "head": {"ref": "release-1.0.1", "repo": {"full_name": "owner/fakepkg"}}, "base": {"ref": "main"}}'
answer "$R/compare/$SHA...release-1.0.1" '{"status": "ahead"}'
answer "$R/compare/$SHA...main" '{"status": "ahead"}'
answer "POST $R/merges" "{\"sha\": \"$MAIN\"}"
answer "$R/git/ref/heads/release-1.0.1" "{\"object\": {\"sha\": \"$HEAD\"}}"
answer "$R/git/ref/heads/main" "{\"object\": {\"sha\": \"$MAIN\"}}"
for c in "$HEAD" "$MAIN"; do
  answer "$R/contents/DESCRIPTION?ref=$c" "{\"content\": \"$(b64 $'Package: fakepkg\nVersion: 1.0.1\nDate: 2026-11-02\n')\"}"
  answer "$R/contents/NEWS.md?ref=$c" "{\"content\": \"$(b64 "$NEWS_REL")\"}"
  answer "$R/git/commits/$c" '{"tree": {"sha": "7777777777777777777777777777777777777777"}}'
done
answer "POST $R/git/blobs" '{"sha": "b10b"}'
answer "POST $R/git/trees" '{"sha": "7ee"}'
answer "POST $R/git/commits" '{"sha": "3333333333333333333333333333333333333333"}'
answer "PUT $R/pulls/12/merge" '{"sha": "4444444444444444444444444444444444444444"}'
answer "$R/issues/12/comments?per_page=100" '[]'

section "the default path"
out=$(run)
has "it succeeds" "$out" "exit 0"
hasnt "it asks CRAN nothing when P3M lists the version" "$(cat "$SCRATCH/server.log")" "/cran/"
is "it tags, publishes, merges, bumps, merges the pull request and comments, in that order" "$(order)" \
  "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/merges|POST $R/git/blobs|POST $R/git/blobs|POST $R/git/trees|POST $R/git/commits|PATCH $R/git/refs/heads/release-1.0.1|PUT $R/pulls/12/merge|POST $R/issues/12/comments"
w=$(cat "$SCRATCH/writes")
has "the tag is annotated with the NEWS.md section, on the target" "$w" "POST $R/git/tags
  tag=v1.0.1
  message=fakepkg 1.0.1

- Fix.
  object=$SHA
  type=commit"
has "the release is published as the latest" "$w" "PATCH $R/releases/7
  draft=false
  make_latest=true"
has "the default branch is merged into the release branch" "$w" "POST $R/merges
  base=release-1.0.1
  head=main"
has "the bump sets the development version" "$w" "Version: 1.0.1.9000"
has "and writes the development section" "$w" "Changes since v1.0.1: <https://github.com/owner/fakepkg/compare/v1.0.1...main>"
has "the bump's commit has the release branch's head as its parent" "$w" "  message=Bump version to 1.0.1.9000
  tree=7ee
  parents[]=$HEAD"
has "the branch moves without force" "$w" "force=false"
has "the release pull request is merged with a merge commit at the bump" "$w" "PUT $R/pulls/12/merge
  merge_method=merge
  sha=3333333333333333333333333333333333333333"
has "the comment carries its marker" "$w" "body=<!-- release-status: fakepkg 1.0.1 -->"
has "and says it is done" "$w" "Release status: fakepkg 1.0.1 ✅"
has "it writes the published release" "$(cat "$SCRATCH/output")" $'published<<EOF_PUBLISHED\nfakepkg 1.0.1\nEOF_PUBLISHED'

section "a dry run"
out=$(run --dry-run)
has "it succeeds" "$out" "exit 0"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""
s=$(cat "$SUMMARY")
has "it says it would tag" "$s" "Would write the annotated tag \`v1.0.1\`"
has "publish" "$s" "Would publish the draft as the latest release."
has "merge the default branch" "$s" "Would merge \`main\` into \`release-1.0.1\`."
has "bump" "$s" "Would commit the development bump, fakepkg 1.0.1.9000, to \`release-1.0.1\`"
has "and merge the pull request" "$s" "Would merge #12 into \`main\` with a merge commit."
hasnt "it publishes nothing" "$(cat "$SCRATCH/output")" "published"

section "a comment already there is updated"
answer "$R/issues/12/comments?per_page=100" '[{"id": 55, "user": {"login": "github-actions[bot]"}, "body": "<!-- release-status: fakepkg 1.0.1 -->\nold"}]'
out=$(run)
has "it updates the comment in place" "$(order)" "PATCH $R/issues/comments/55"
answer "$R/issues/12/comments?per_page=100" '[]'

section "a conflicting merge of the default branch"
answer_fail "POST $R/merges" "gh: Merge conflict (HTTP 409)"
out=$(run)
has "the run stays green" "$out" "exit 0"
has "it warns about the handover" "$out" "::warning title=Handed over::"
is "it tags, publishes and comments, and merges nothing" "$(order)" \
  "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/merges|POST $R/issues/12/comments"
w=$(cat "$SCRATCH/writes")
has "the comment names the conflict" "$w" "conflicts, as a hotfix's merge does"
has "and hands over the commands" "$w" "git merge --no-edit origin/main"
has "including the bump" "$w" "bash -s -- . owner/fakepkg main"
stops_at_conflict "the conflict" "$w"
: >"$SCRATCH/gh.log"
passes_a_bump "a bump on the release branch already" "$w" release-1.0.1
has "nor before the merge of the pull request" "$(cat "$SCRATCH/gh.log")" "gh pr merge 12 --merge"
answer_fail "POST $R/merges" ""

section "a release pull request that cannot be merged"
answer_fail "PUT $R/pulls/12/merge" "gh: Required status check is expected (HTTP 405)"
out=$(run)
has "the run stays green" "$out" "exit 0"
has "the bump is committed" "$(order)" "PATCH $R/git/refs/heads/release-1.0.1"
has "the merge is handed over" "$(cat "$SCRATCH/writes")" "gh pr merge 12 --merge"
answer_fail "PUT $R/pulls/12/merge" ""

section "the fast path"
answer "$R/pulls/12" '{"changed_files": 0, "head": {"ref": "empty-1.0.1", "repo": {"full_name": "owner/fakepkg"}}, "base": {"ref": "main"}}'
out=$(run)
has "it succeeds" "$out" "exit 0"
is "it bumps the default branch, closes the checklist pull request and then comments" "$(order)" \
  "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/git/blobs|POST $R/git/blobs|POST $R/git/trees|POST $R/git/commits|PATCH $R/git/refs/heads/main|PATCH $R/pulls/12|POST $R/issues/12/comments"
has "the bump's parent is the default branch's head" "$(cat "$SCRATCH/writes")" "parents[]=$MAIN"
has "the pull request is closed" "$(cat "$SCRATCH/writes")" "PATCH $R/pulls/12
  state=closed"

section "the fast path on a protected default branch"
answer_fail "PATCH $R/git/refs/heads/main" "gh: Protected branch update failed (HTTP 422)"
out=$(run)
has "the run stays green" "$out" "exit 0"
hasnt "the checklist pull request stays open" "$(order)" "PATCH $R/pulls/12"
has "the bump is handed over as a pull request" "$(cat "$SCRATCH/writes")" "git switch -c dev-bump-1.0.1 origin/main"
answer_fail "PATCH $R/git/refs/heads/main" ""
answer "$R/pulls/12" '{"changed_files": 3, "head": {"ref": "release-1.0.1", "repo": {"full_name": "owner/fakepkg"}}, "base": {"ref": "main"}}'

section "a release pull request merged before the acceptance"
search='search/issues?q=repo:owner/fakepkg+is:pr+is:merged+in:body+%22release-checklist:+fakepkg+1.0.1%22&per_page=100'
open_pulls=$(cat "$API/$(printf '%s' "$R/pulls?state=open&per_page=100" | tr '/?=&:,' '______').json")
merged_pull="{\"number\": 12, \"author_association\": \"OWNER\", \"user\": {\"login\": \"maint\", \"type\": \"User\"}, \"body\": \"$MARK\", \"merged_at\": \"2026-01-02T03:04:05Z\", \"changed_files\": 3, \"head\": {\"ref\": \"release-1.0.1\", \"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"base\": {\"ref\": \"main\", \"repo\": {\"default_branch\": \"main\"}}}"
release_pull=$(cat "$API/$(printf '%s' "$R/pulls/12" | tr '/' '_').json")
answer "$R/pulls?state=open&per_page=100" '[]'
answer "$search" '{"total_count": 1, "incomplete_results": false, "items": [{"number": 12}]}'
answer "$R/pulls/12" "$merged_pull"
out=$(run)
has "the run stays green" "$out" "exit 0"
is "it tags, publishes and comments on it, and merges and bumps nothing" "$(order)" \
  "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/issues/12/comments"
w=$(cat "$SCRATCH/writes")
has "the comment says so" "$w" "#12 was merged before this run, and \`main\` reaches the released commit, so the workflow merges nothing and commits no bump"
has "and hands over the bump" "$w" "git switch -c dev-bump-1.0.1 origin/main"
hasnt "without a merge, as the default branch reaches the released commit" "$w" "git merge"
# As when a later fix was submitted from another branch, and as after a squash merge.
answer "$R/compare/$SHA...main" '{"status": "diverged"}'
out=$(run)
has "with a default branch that does not reach the released commit, the run stays green" "$out" "exit 0"
is "and merges and bumps nothing either" "$(order)" \
  "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/issues/12/comments"
w=$(cat "$SCRATCH/writes")
hasnt "a single one names no others" "$w" "Other merged pull requests"
has "the comment says that the commit is missing" "$w" "the comparison does not show that \`main\` reaches the released commit"
has "and that a squash merge looks the same" "$w" "or after a squash or rebase merge"
has "where only the bump may be left" "$w" "leave out the line \`git merge\`, and land only the bump"
has "and hands over its merge" "$w" "git merge --no-edit $SHA"
has "before the bump" "${w#*"git merge --no-edit $SHA"}" "git commit -am 'Bump version to 1.0.1.9000'"
stops_at_conflict "a conflict" "$w"
passes_a_bump "a bump on the default branch already" "$w" dev-bump-1.0.1
# Several merged ones, as when each resubmission had its own: the comment goes to the one merged last.
answer "$R/pulls/14" "$(jq '.number = 14 | .merged_at = "2026-01-04T03:04:05Z"' <<<"$merged_pull")"
answer "$R/pulls/13" "$(jq '.number = 13 | .merged_at = "2026-01-03T03:04:05Z"' <<<"$merged_pull")"
answer "$R/issues/14/comments?per_page=100" '[]'
answer "$search" '{"total_count": 3, "incomplete_results": false, "items": [{"number": 12}, {"number": 14}, {"number": 13}]}'
for status in diverged ahead; do
  answer "$R/compare/$SHA...main" "{\"status\": \"$status\"}"
  out=$(run)
  has "several merged ones, default branch $status: the run stays green" "$out" "exit 0"
  is "it tags, publishes and comments on the one merged last" "$(order)" \
    "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/issues/14/comments"
  w=$(cat "$SCRATCH/writes")
  has "naming the others" "$w" "Other merged pull requests carry the checklist marker of fakepkg 1.0.1 as well: #13 #12."
  if [ "$status" = diverged ]; then
    has "and handing over the merge" "$w" "git merge --no-edit $SHA"
  else
    has "and handing over the bump alone" "$w" "\`main\` reaches the released commit"
  fi
done
answer_fail "$search" "gh: API rate limit exceeded (HTTP 403)"
out=$(run)
has "a search that fails stops the draft" "$out" "::error title=The checklist pull request cannot be found::"
is "before anything is written, so that the next run finishes it" "$(cat "$SCRATCH/writes")" ""
has "with the cause as text" "$out" \
  "::error title=The checklist pull request cannot be found::The merged pull requests cannot be read: Searching the merged pull requests of owner/fakepkg failed: gh: API rate limit exceeded (HTTP 403). Nothing was written."
has "and the way out" "$out" "an open one is found without the search"
answer_fail "$search" ""
answer "$search" '{"total_count": 0, "incomplete_results": false, "items": []}'
out=$(run)
has "without a checklist pull request at all, it warns" "$out" "::warning title=No checklist pull request::"
is "after tagging and publishing" "$(order)" "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7"
answer "$R/pulls?state=open&per_page=100" "$open_pulls"
answer "$R/pulls/12" "$release_pull"

section "tags"
answer "$R/git/matching-refs/tags/v1.0.1" '[{"ref": "refs/tags/v1.0.1"}]'
answer "$R/commits/refs/tags/v1.0.1" "{\"sha\": \"$SHA\"}"
out=$(run)
has "a tag on the target is kept" "$out" "exit 0"
hasnt "and not written again" "$(order)" "git/tags"
answer "$R/commits/refs/tags/v1.0.1" "{\"sha\": \"$HEAD\"}"
out=$(run)
has "a tag elsewhere fails" "$out" "::error title=The tag v1.0.1 points elsewhere::"
has "and publishes nothing" "$(order)" "POST $R/issues/12/comments"
hasnt "nothing is published" "$(order)" "releases/7"
answer "$R/git/matching-refs/tags/v1.0.1" '[]'

section "several drafts of the version"
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1), $(draft 9 v1.0.1)]"
out=$(run)
has "they fail" "$out" "::error title=Several drafts of fakepkg 1.0.1::"
hasnt "and nothing is tagged" "$(order)" "git/tags"

answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1)]"
DESC_REL=$(b64 $'Package: fakepkg\nVersion: 1.0.1\nDate: 2026-11-02\n')

section "a draft whose target is no SHA"
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1 | sed "s/$SHA/main/")]"
out=$(run)
has "it fails" "$out" "::error title=The draft's target is no commit::"
is "it writes only the comment" "$(order)" "POST $R/issues/12/comments"
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1)]"

section "a draft whose target carries another version"
answer "$R/contents/DESCRIPTION?ref=$SHA" "{\"content\": \"$(b64 $'Package: fakepkg\nVersion: 1.0.0\n')\"}"
out=$(run)
has "it fails" "$out" "::error title=The draft's target is not fakepkg 1.0.1::"
is "it writes only the comment" "$(order)" "POST $R/issues/12/comments"
answer "$R/contents/DESCRIPTION?ref=$SHA" "{\"content\": \"$DESC_REL\"}"

section "P3M lists a later version"
p3m_lists 1.0.2
out=$(run)
has "a draft CRAN never published fails" "$out" "::error title=CRAN never published fakepkg 1.0.1::"
is "and writes only the comment" "$(order)" "POST $R/issues/12/comments"
has "which says to delete the draft" "$(cat "$SCRATCH/writes")" "delete its draft, as for an abandoned version"
out=$(CRAN_URL=http://127.0.0.1:1 run)
has "a CRAN that cannot be asked fails" "$out" "::error title=CRAN cannot be read::"
hasnt "and tags nothing" "$(order)" "git/tags"
echo tarball >"$ARCHIVED"
out=$(run --dry-run)
has "an older draft still finishes" "$out" "exit 0"
has "once CRAN's archive holds its tarball" "$(cat "$SUMMARY")" "CRAN holds \`fakepkg_1.0.1.tar.gz\`, so it published 1.0.1."
has "saying so" "$(cat "$SUMMARY")" "P3M lists fakepkg 1.0.2, later than 1.0.1"
has "and it would publish it, not as the latest" "$(cat "$SUMMARY")" "Would publish the draft, not as the latest release, since P3M lists fakepkg 1.0.2."
out=$(run)
has "a real run publishes it, not as the latest" "$(cat "$SCRATCH/writes")" "PATCH $R/releases/7
  draft=false
  make_latest=false"
p3m_lists 1.0-2
out=$(run --dry-run)
has "\`-\` and \`.\` compare alike" "$(cat "$SUMMARY")" "P3M lists fakepkg 1.0-2, later than 1.0.1"
p3m_lists 1.0.1.1
out=$(run --dry-run)
has "a longer version is later" "$(cat "$SUMMARY")" "P3M lists fakepkg 1.0.1.1, later than 1.0.1"
p3m_lists 1.0.0.9
out=$(run --dry-run)
has "a longer but earlier version is not" "$(cat "$SUMMARY")" "fakepkg 1.0.1 is not on P3M yet"
p3m_lists 1.0.10
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1), $(draft 8 v1.0.9)]"
out=$(run --dry-run)
has "components compare as numbers" "$(cat "$SUMMARY")" "P3M lists fakepkg 1.0.10, later than 1.0.1"
has "and one accepted release is finished per run" "$(cat "$SUMMARY")" "fakepkg 1.0.9 is on P3M, and is left for the next run"
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1)]"
p3m_lists 1.0.1
rm "$ARCHIVED"

section "a release branch that does not reach the released commit"
answer "$R/compare/$SHA...release-1.0.1" '{"status": "diverged"}'
out=$(run)
has "the run stays green" "$out" "exit 0"
is "it tags, publishes and comments, and merges nothing" "$(order)" \
  "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/issues/12/comments"
has "the comment hands the merge over" "$(cat "$SCRATCH/writes")" "does not reach the released commit"
answer "$R/compare/$SHA...release-1.0.1" '{"status": "ahead"}'

section "a release pull request from a fork"
answer "$R/pulls/12" '{"changed_files": 3, "head": {"ref": "release-1.0.1", "repo": {"full_name": "fork/fakepkg"}}, "base": {"ref": "main"}}'
out=$(run)
has "the run stays green" "$out" "exit 0"
is "it merges nothing" "$(order)" "POST $R/git/tags|POST $R/git/refs|PATCH $R/releases/7|POST $R/issues/12/comments"
has "the comment says why" "$(cat "$SCRATCH/writes")" "merges \`fork/fakepkg:release-1.0.1\` into \`main\`"
answer "$R/pulls/12" '{"changed_files": 3, "head": {"ref": "release-1.0.1", "repo": {"full_name": "owner/fakepkg"}}, "base": {"ref": "main"}}'

section "a release branch that carries another version"
answer "$R/contents/DESCRIPTION?ref=$HEAD" "{\"content\": \"$(b64 $'Package: fakepkg\nVersion: 1.0.2.9000\n')\"}"
out=$(run)
has "the run stays green" "$out" "exit 0"
hasnt "nothing is bumped or merged" "$(order)" "pulls/12/merge"
has "the comment says why" "$(cat "$SCRATCH/writes")" "carries fakepkg 1.0.2.9000, not 1.0.1 or 1.0.1.9000"
answer "$R/contents/DESCRIPTION?ref=$HEAD" "{\"content\": \"$DESC_REL\"}"

section "the default branch cannot be read"
answer_fail "$R" "gh: Server Error (HTTP 500)"
out=$(run)
has "it fails" "$out" "::error title=The default branch cannot be read::"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""
answer_fail "$R" ""

section "the open pull requests cannot be read"
answer_fail "$R/pulls?state=open&per_page=100" "gh: Server Error (HTTP 500)"
out=$(run)
has "it fails" "$out" "::error title=The open pull requests cannot be listed::"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""
answer_fail "$R/pulls?state=open&per_page=100" ""

published() { # <id> <tag>
  printf '{"id": %s, "tag_name": "%s", "draft": false, "target_commitish": "%s", "html_url": "https://github.example/owner/fakepkg/releases/%s", "body": "- Fix.\\n\\n<!-- cran-submission: fakepkg %s -->"}' \
    "$1" "$2" "$SHA" "$1" "${2#v}"
}
answer "$R/releases?per_page=100" "[$(published 7 v1.0.1)]"
answer "$R/git/matching-refs/tags/v1.0.1" '[{"ref": "refs/tags/v1.0.1"}]'
answer "$R/commits/refs/tags/v1.0.1" "{\"sha\": \"$SHA\"}"

section "a run killed between publishing and commenting"
out=$(run)
has "the next run succeeds" "$out" "exit 0"
is "it finishes the release without tagging or publishing again" "$(order)" \
  "POST $R/merges|POST $R/git/blobs|POST $R/git/blobs|POST $R/git/trees|POST $R/git/commits|PATCH $R/git/refs/heads/release-1.0.1|PUT $R/pulls/12/merge|POST $R/issues/12/comments"
has "the comment says it resumed" "$(cat "$SCRATCH/writes")" "is published already, and its checklist pull request is still open"
hasnt "and publishes nothing" "$(cat "$SCRATCH/output")" "published"

section "a rerun after a partial finish"
answer "POST $R/merges" '{}'
answer "$R/contents/DESCRIPTION?ref=$HEAD" "{\"content\": \"$(b64 $'Package: fakepkg\nVersion: 1.0.1.9000\n')\"}"
answer "$R/contents/NEWS.md?ref=$HEAD" "{\"content\": \"$(b64 $'# fakepkg (development version)\n\nChanges since v1.0.1: <x>\n\n'"$NEWS_REL")\"}"
out=$(run)
has "it succeeds" "$out" "exit 0"
is "it only merges the pull request and comments" "$(order)" "PUT $R/pulls/12/merge|POST $R/issues/12/comments"
has "without merging the default branch again" "$(cat "$SCRATCH/writes")" "so \`main\` is not merged into it again"
has "at the branch's head" "$(cat "$SCRATCH/writes")" "sha=$HEAD"
has "saying what was done before" "$(cat "$SCRATCH/writes")" "\`release-1.0.1\` carries the development bump already"

answer "$R/contents/DESCRIPTION?ref=$HEAD" "{\"content\": \"$DESC_REL\"}"
answer "$R/contents/NEWS.md?ref=$HEAD" "{\"content\": \"$(b64 "$NEWS_REL")\"}"

section "a release published by hand before CRAN accepted it"
p3m_lists 1.0.0
out=$(run)
has "the run stays green" "$out" "exit 0"
has "it warns" "$out" "::warning title=Published before CRAN lists it::"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""
p3m_lists 1.0.1

section "a published release whose target carries another version"
answer "$R/contents/DESCRIPTION?ref=$SHA" "{\"content\": \"$(b64 $'Package: fakepkg\nVersion: 1.0.0\n')\"}"
out=$(run)
has "it fails" "$out" "::error title=The release's target is not fakepkg 1.0.1::"
is "and merges nothing" "$(order)" "POST $R/issues/12/comments"
answer "$R/contents/DESCRIPTION?ref=$SHA" "{\"content\": \"$DESC_REL\"}"

section "a published release whose tag is elsewhere"
answer "$R/commits/refs/tags/v1.0.1" "{\"sha\": \"$HEAD\"}"
out=$(run)
has "it fails" "$out" "::error title=The tag v1.0.1 is not on the release's target::"
is "it writes only the comment" "$(order)" "POST $R/issues/12/comments"

section "a published release whose checklist pull request is closed"
answer "$R/pulls?state=open&per_page=100" '[]'
out=$(run)
has "is done" "$out" "nothing to do"
is "it writes nothing" "$(cat "$SCRATCH/writes")" ""

section "a published release whose checklist pull request is merged, and a stray open one"
answer "$R/pulls?state=open&per_page=100" "[{\"number\": 13, \"author_association\": \"NONE\", \"user\": {\"login\": \"outsider\", \"type\": \"User\"}, \"head\": {\"repo\": null}, \"body\": \"$MARK\"}]"
answer "$R/pulls/12" "$merged_pull"
answer "$search" '{"total_count": 1, "incomplete_results": false, "items": [{"number": 12}]}'
: >"$SCRATCH/gh.log"
out=$(run)
has "the stray one does not reopen the release" "$out" "none counts as its checklist pull request; nothing to finish"
is "and nothing is written on the merged one" "$(cat "$SCRATCH/writes")" ""
hasnt "which is not looked for" "$(cat "$SCRATCH/gh.log")" "search/issues"
answer "$R/pulls/12" "$release_pull"

section "a handed-over release does not block the next one"
answer "$R/commits/refs/tags/v1.0.1" "{\"sha\": \"$SHA\"}"
answer "$R/releases?per_page=100" "[$(published 7 v1.0.1), $(published 6 v1.0.0)]"
answer "$R/pulls?state=open&per_page=100" "[{\"number\": 12, \"author_association\": \"OWNER\", \"user\": {\"login\": \"maint\", \"type\": \"User\"}, \"head\": {\"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"body\": \"$MARK\"},
  {\"number\": 11, \"author_association\": \"OWNER\", \"user\": {\"login\": \"maint\", \"type\": \"User\"}, \"head\": {\"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"body\": \"<!-- release-checklist: fakepkg 1.0.0 -->\"}]"
answer "$R/pulls/12" '{"changed_files": 3, "head": {"ref": "release-1.0.1", "repo": {"full_name": "fork/fakepkg"}}, "base": {"ref": "main"}}'
out=$(run)
has "the first is handed over" "$out" "::warning title=Handed over::fakepkg 1.0.1"
hasnt "without spending the run's budget" "$out" "left for the next run"
has "so the second is taken up and checked" "$out" "::error title=The release's target is not fakepkg 1.0.0::"
out=$(RELEASE_STATUS_START_LIMIT=0 run)
has "no release is started after the time limit" "$out" "fakepkg 1.0.1 is on P3M, and is left for the next run"
answer "$R/pulls/12" '{"changed_files": 3, "head": {"ref": "release-1.0.1", "repo": {"full_name": "owner/fakepkg"}}, "base": {"ref": "main"}}'

section "versions compare as R's package_version() does"
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1)]"
answer "$R/git/matching-refs/tags/v1.0.1" '[]'
answer "$R/pulls?state=open&per_page=100" "[{\"number\": 12, \"author_association\": \"OWNER\", \"user\": {\"login\": \"maint\", \"type\": \"User\"}, \"head\": {\"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"body\": \"$MARK\"}]"
p3m_lists 1.0-1.0
out=$(run --dry-run)
has "trailing zeros and \`-\` make no difference, so the draft is the latest" "$(cat "$SUMMARY")" "Would publish the draft as the latest release."
p3m_lists 1.0
out=$(run --dry-run)
has "an earlier version with fewer components is not later" "$(cat "$SUMMARY")" "fakepkg 1.0.1 is not on P3M yet"
p3m_lists 1.0.1

section "a four-component release"
V=1.4.2.1
p3m_lists $V
NEWS4=$'# fakepkg 1.4.2.1 (2026-11-02)\n\n- Patch.\n\n'"$NEWS_REL"
answer "$R/releases?per_page=100" "[$(draft 7 v$V)]"
answer "$R/pulls?state=open&per_page=100" "[{\"number\": 12, \"author_association\": \"OWNER\", \"user\": {\"login\": \"maint\", \"type\": \"User\"}, \"head\": {\"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"body\": \"<!-- release-checklist: fakepkg $V -->\"}]"
answer "$R/git/matching-refs/tags/v$V" '[]'
answer "$R/pulls/12" "{\"changed_files\": 3, \"head\": {\"ref\": \"release-$V\", \"repo\": {\"full_name\": \"owner/fakepkg\"}}, \"base\": {\"ref\": \"main\"}}"
answer "$R/compare/$SHA...release-$V" '{"status": "ahead"}'
answer "$R/git/ref/heads/release-$V" "{\"object\": {\"sha\": \"$HEAD\"}}"
for c in "$SHA" "$HEAD" "$MAIN"; do
  answer "$R/contents/DESCRIPTION?ref=$c" "{\"content\": \"$(b64 "Package: fakepkg"$'\n'"Version: $V"$'\n'"Date: 2026-11-02"$'\n')\"}"
  answer "$R/contents/NEWS.md?ref=$c" "{\"content\": \"$(b64 "$NEWS4")\"}"
done
out=$(run)
has "it succeeds" "$out" "exit 0"
w=$(cat "$SCRATCH/writes")
has "the tag carries all four components" "$w" "POST $R/git/tags
  tag=v1.4.2.1
  message=fakepkg 1.4.2.1

- Patch.
  object=$SHA"
has "the release is published as the latest" "$w" "PATCH $R/releases/7
  draft=false
  make_latest=true"
has "the bump appends a fifth component" "$w" "Version: 1.4.2.1.9000"
has "with the compare link from the four-component tag" "$w" "Changes since v1.4.2.1: <https://github.com/owner/fakepkg/compare/v1.4.2.1...main>"
has "the bump's commit says so" "$w" "message=Bump version to 1.4.2.1.9000"
has "the release branch moves" "$(order)" "PATCH $R/git/refs/heads/release-1.4.2.1|PUT $R/pulls/12/merge"
has "it writes the published release" "$(cat "$SCRATCH/output")" $'published<<EOF_PUBLISHED\nfakepkg 1.4.2.1\nEOF_PUBLISHED'
answer "$R/releases?per_page=100" "[$(draft 7 v1.0.1)]"
p3m_lists 1.0.1

done_testing
