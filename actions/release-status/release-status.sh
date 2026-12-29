#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Finish the releases CRAN has accepted: tag, publish, and merge or close the checklist pull request.
#
#   release-status.sh [--dry-run]
#     Lists the releases whose notes carry the submission marker `<!-- cran-submission: <package> <version> -->`
#     and whose tag name is `v<version>`: every draft, and every published one whose checklist pull request is still open,
#     a release whose finish (step 4) did not complete. It does nothing when there is none.
#     It reads the source index of Posit's package manager once, P3M_REPO_URL/src/contrib/PACKAGES.gz,
#     as `fledge:::release_after_cran_built_binaries()` did; a listing there also means the binaries are on their way.
#     A version that index does not list yet, nor a later one, is a line in the report, and success.
#     A run writes to at most one release whose version is listed, and starts none after RELEASE_STATUS_START_LIMIT seconds;
#     the others are left for the next run, and one that is only handed over, warned about or stopped does not count.
#     For a draft whose version is listed, in this order, stopping at the first step that fails:
#       1. check    checks that the draft's target is a full SHA whose DESCRIPTION carries the package and version,
#                   and, where P3M lists a later version, that CRAN published this one: a HEAD request finds
#                   `<package>_<version>.tar.gz` in CRAN_URL/src/contrib/ or its Archive/<package>/;
#                   a target that does not, a version CRAN never published, or several drafts of the version fail,
#                   and nothing is tagged.
#                   It does not compare the tarballs: the maintainer compares CRAN's tarball with the draft's asset at acceptance.
#       2. tag      writes the annotated tag `v<version>` on the draft's target, with `<package> <version>`,
#                   a blank line and the version's NEWS.md section at that commit as its message;
#                   a tag that exists on the target is kept, and one on another commit fails.
#       3. publish  publishes the draft, by its ID, as the latest release when P3M lists this version,
#                   and not as the latest when it lists a later one.
#       4. finish   finds the checklist pull request as `release-report.sh find` does, and tells the paths apart by it:
#                   a pull request that changes no file is the fast path's empty checklist pull request.
#                   Default path: checks that the release branch, the pull request's head, reaches the target,
#                   merges the default branch into it unless it carries the bump, commits the development bump on it (dev-bump.sh),
#                   and merges the pull request with a merge commit, at the head it just wrote.
#                   Fast path: checks that the default branch reaches the target, commits the development bump there,
#                   and closes the empty checklist pull request.
#                   A write it cannot make, such as a merge that conflicts, as a hotfix's does, or a protected branch,
#                   is handed over: the comment says what is left, with the commands, and the run stays green.
#                   One that was merged before, as for a package released from a fork: nothing is merged,
#                   and the development bump of the default branch is handed over,
#                   with the merge of the released commit where the default branch does not reach it.
#                   Of several merged ones, it takes the most recently merged, and names the others.
#                   Without a checklist pull request, the run warns and leaves step 4 to the maintainer.
#     A published release with an open checklist pull request whose version P3M lists takes step 1,
#     then step 4, once its tag is found on its target; one that P3M does not list yet warns, and nothing is written.
#     Each accepted version gets one comment on its checklist pull request, `<!-- release-status: <package> <version> -->`,
#     created or updated in place, which says what was done and what is left; a version not listed yet gets none.
#     Every step takes what an earlier run did as done: a tag on the target, a published release,
#     a release branch that holds the default branch, and a branch that carries the bump.
#
# --dry-run (or DRY_RUN `true`) reads and checks everything, writes nothing, and reports what a real run would write.
#
# Environment:
#   GH_REPO, GH_TOKEN    the repository, owner/name, and a token with `contents: write` and `pull-requests: write`
#   GH                   the gh command, default `gh`; release-status-test.sh stubs it
#   P3M_REPO_URL         default https://packagemanager.posit.co/cran/latest
#   CRAN_URL             default https://cran.r-project.org; release-status-test.sh points both at a local server
#   RELEASE_STATUS_START_LIMIT  the seconds after which no release is started, default 600
#   GITHUB_OUTPUT        receives `published`, one `<package> <version>` per line for each release this run published
#   GITHUB_STEP_SUMMARY, GITHUB_ACTIONS, GITHUB_SERVER_URL, GITHUB_RUN_ID
#
# Requests are bounded, so that a run fits the workflow's job timeout:
# the P3M index takes at most 3 attempts of 2 minutes, and the HEAD request at most 2 attempts of 2 minutes at each of CRAN's 2 URLs.
#
# Exit status: 0 when nothing failed, 1 when a version could not be checked, tagged, published or looked up, 2 on a usage error.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=../cran-lib/cran-lib.sh
. "$here/../cran-lib/cran-lib.sh"

usage() {
  sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

dry_run=${DRY_RUN:-false}
case "${1:-}" in
  '') ;;
  --dry-run) dry_run=true ;;
  *) usage ;;
esac
[ $# -le 1 ] || usage

repo=${GH_REPO:-${GITHUB_REPOSITORY:-}}
valid_repo "$repo" || usage
export GH_REPO=$repo
gh=${GH:-gh}
p3m=${P3M_REPO_URL:-https://packagemanager.posit.co/cran/latest}
p3m=${p3m%/}
cran=${CRAN_URL:-https://cran.r-project.org}
cran=${cran%/}
index_url=$p3m/src/contrib/PACKAGES.gz
bot='github-actions[bot]'
run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/${GITHUB_RUN_ID:-0}"
bump_url=https://raw.githubusercontent.com/krlmlr/r-release-actions/main/actions/dev-bump/dev-bump.sh

dry() { [ "$dry_run" = true ]; }

if dry; then
  summary "## Release status: dry run" "" "Nothing is tagged, published, committed, merged, closed or commented." ""
else
  summary "## Release status" ""
fi

# --- the releases -----------------------------------------------------------

group "Releases: the drafts the CRAN submission wrote in $repo, and the published ones not finished"
# One line per release with the marker: state, tag, package, version, target, URL and ID.
# shellcheck disable=SC2016  # a jq program, with jq's own $r and $m
if ! "$gh" api --paginate "repos/$repo/releases?per_page=100" --jq '
  .[] | . as $r
  | ($r.body // "") | capture("<!-- cran-submission: (?<pkg>[^ ]+) (?<ver>[^ ]+) -->") | . as $m
  | [(if $r.draft then "draft" else "published" end), $r.tag_name, $m.pkg, $m.ver, ($r.target_commitish // ""),
     $r.html_url, $r.id] | @tsv' \
  >"$work/releases" 2>"$work/gh.err"; then
  fail "Releases" "The releases cannot be listed" "Listing the releases of $repo failed: $(head -n 1 "$work/gh.err")" "$work/gh.err" -- \
    "Check that the calling job grants \`contents: write\`: without it, the token does not see draft releases." \
    "Dispatch the workflow again; the next scheduled run tries again in any case."
fi
# The releases with an open checklist pull request, as `<package> <version>`: a published one among them is not finished.
# Whether the pull request counts as the checklist is decided later, as the submission decides it.
if ! "$gh" api --paginate "repos/$repo/pulls?state=open&per_page=100" \
  --jq '.[] | (.body // "") | capture("<!-- release-checklist: (?<p>[^ ]+) (?<v>[^ ]+) -->") | "\(.p) \(.v)"' \
  >"$work/open" 2>"$work/gh.err"; then
  fail "Releases" "The open pull requests cannot be listed" "Listing the open pull requests of $repo failed: $(head -n 1 "$work/gh.err")" "$work/gh.err" -- \
    "Check that the calling job grants \`pull-requests: write\`, then dispatch the workflow again."
fi
: >"$work/matching"
while IFS=$'\t' read -r state tag pkg version target url id; do
  [ -n "$state" ] || continue
  if ! valid_package "$pkg" || ! valid_version "$version" || [ "$tag" != "v$version" ]; then
    [ "$state" = published ] || say "  skipped: $url, tag $tag, marker $pkg $version"
    continue
  fi
  [ "$state" = draft ] || grep -qxF "$pkg $version" "$work/open" || continue
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$state" "$tag" "$pkg" "$version" "$target" "$url" "$id" >>"$work/matching"
  val "$state" "$pkg $version, target $target, $url"
done <"$work/releases"
endgroup
awk -F '\t' '$1 == "draft" { print $2 }' "$work/matching" | sort | uniq -d >"$work/duplicates"

if [ ! -s "$work/matching" ]; then
  say "No draft release of a CRAN submission in $repo, and no published one whose checklist pull request is open: nothing to do."
  summary "No draft release of a CRAN submission, and no published one whose checklist pull request is open: nothing to do."
  exit 0
fi

default_branch=$("$gh" api "repos/$repo" --jq .default_branch 2>"$work/gh.err") || default_branch=''
[[ $default_branch =~ ^[A-Za-z0-9._/-]+$ ]] ||
  fail "Repository" "The default branch cannot be read" \
    "Reading the default branch of $repo failed: $(head -n 1 "$work/gh.err"). Nothing was written." "$work/gh.err" -- \
    "Dispatch the workflow again; the next scheduled run tries again in any case."

# --- P3M --------------------------------------------------------------------

group "P3M: the source index of $p3m"
val "index" "$index_url"
if ! curl --fail --silent --show-error --location --retry 2 --connect-timeout 30 --max-time 120 \
  --output "$work/PACKAGES.gz" "$index_url" 2>"$work/curl.err" ||
  ! gzip -dc "$work/PACKAGES.gz" >"$work/PACKAGES" 2>>"$work/curl.err"; then
  fail "P3M" "P3M cannot be read" "Reading $index_url failed: $(head -n 1 "$work/curl.err")" "$work/curl.err" -- \
    "Check that $index_url answers, for instance with \`curl -sSI $index_url\`." \
    "Nothing was written; the next scheduled run tries again, or dispatch the workflow once P3M answers."
fi
val "packages" "$(grep -c '^Package:' "$work/PACKAGES" || true)"
endgroup

# The version the index lists for a package, empty when it lists none.
p3m_version() { # <package>
  awk -v p="$1" '
    { sub(/[ \t\r]+$/, "") }
    /^Package:/ { this = ($2 == p) }
    this && /^Version:/ { print $2; exit }' "$work/PACKAGES"
}

# Prints 1, 0 or -1 as version <a> is later than, equal to, or earlier than <b>, as R's package_version() orders them:
# components split at `.` or `-` and compared as numbers, a missing component counting as 0, so that 1.0 equals 1.0.0.
version_cmp() { # <a> <b>
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, x, /[.-]/); nb = split(b, y, /[.-]/)
    for (i = 1; i <= na || i <= nb; i++) {
      if (x[i] + 0 > y[i] + 0) { print 1; exit }
      if (x[i] + 0 < y[i] + 0) { print -1; exit }
    }
    print 0
  }'
}
version_gt() { [ "$(version_cmp "$1" "$2")" = 1 ]; }
version_eq() { [ "$(version_cmp "$1" "$2")" = 0 ]; }

# At most one accepted release is finished per run, so that a run fits its job's timeout; the next run takes the next one.
# Only a release the run writes to (a tag, a release, a merge, a bump or a close) spends the budget:
# one that is only handed over, warned about or stopped does not, so it never blocks the others.
# No release is started after RELEASE_STATUS_START_LIMIT seconds, 600 by default, which bounds a run with several handovers.
budget=1
spend() { budget=0; }

# Sets `served` to the version P3M lists for <package>, and exit 0 when that is <version> or a later one,
# which means CRAN accepted <version>, and the run may still finish a release.
# Otherwise it reports the version as not on P3M yet and exits 1, or as left for the next run and exits 2.
accepted() { # <package> <version>
  served=$(p3m_version "$1")
  val "P3M lists" "${served:-(not listed)}"
  if [ -z "$served" ] || ! { version_eq "$served" "$2" || version_gt "$served" "$2"; }; then
    endgroup
    say "$1 $2 is not on P3M yet: $index_url lists ${served:+$1 $served}${served:-no $1}."
    summary "- $1 $2 is not on P3M yet: $index_url lists ${served:+$1 $served}${served:-no $1}." ""
    return 1
  fi
  if [ "$budget" -eq 0 ] || [ "$SECONDS" -ge "${RELEASE_STATUS_START_LIMIT:-600}" ]; then
    endgroup
    say "$1 $2 is on P3M, and is left for the next run, which finishes one release at a time."
    summary "- $1 $2 is on P3M, and is left for the next run, which finishes one release at a time." ""
    return 2
  fi
  if version_eq "$served" "$2"; then
    did "P3M lists $1 $2, so CRAN has accepted it."
  else
    did "P3M lists $1 $served, later than $2, so CRAN published $2 before, if it accepted it."
  fi
}

# --- GitHub helpers ---------------------------------------------------------

# The commit a tag points to, peeled; empty when there is no such tag.
tag_commit() { # <tag>
  local ref
  ref=$("$gh" api "repos/$repo/git/matching-refs/tags/$1" --jq ".[] | select(.ref == \"refs/tags/$1\") | .ref") || return 1
  [ -n "$ref" ] || return 0
  "$gh" api "repos/$repo/commits/refs/tags/$1" --jq .sha
}

# Exit 0 when <branch> reaches <sha>: the comparison from <sha> to the branch is identical or ahead.
reaches() { # <branch> <sha>
  local status
  status=$("$gh" api "repos/$repo/compare/$2...$1" --jq .status 2>>"$work/gh.err") || return 1
  [ "$status" = identical ] || [ "$status" = ahead ]
}

# A file at a commit, decoded from the contents API, into <out>.
file_at() { # <path> <ref> <out>
  "$gh" api "repos/$repo/contents/$1?ref=$2" --jq .content 2>>"$work/gh.err" | base64 -d >"$3" 2>>"$work/gh.err"
}

# The section of NEWS.md headed `# <package> <version>`, with or without a date, outside code fences, without its heading.
news_section() { # <NEWS.md> <package> <version>
  awk -v h="# $2 $3" '
    { line = $0; sub(/[ \t\r]+$/, "", line) }
    /^(```|~~~)/ { fence = !fence }
    !fence && line ~ /^# / {
      if (found) exit
      if (line == h || (index(line, h " (") == 1 && substr(line, length(h) + 1) ~ /^ \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/)) { found = 1; next }
    }
    found { print }
    END { if (!found) exit 1 }' "$1" | sed '/./,$!d' | awk 'NF { for (; blank > 0; blank--) print ""; print; next } { blank++ }'
}

# Prints the checklist pull request of a release, as the submission finds it, or nothing when there is none, or several open ones.
# Of several merged ones, which stop a submission, it prints the most recently merged, and writes the others to $work/also:
# nothing is uploaded any more, and what is left has to be handed over somewhere.
# <merged> `false` takes an open one only. Fails when the pull requests cannot be read, the search for merged ones included:
# taken as none, it would let a draft be published, and no later run would hand over what is left.
checklist_pr() { # <package> <version> [<merged>]
  local out log rc=0
  out=$(mktemp "$work/find.XXXXXX")
  log=$(mktemp "$work/find.XXXXXX")
  rm -f "$work/find.failure"
  REQUIRE=false MERGED=${3:-latest} FAILURE_FILE=$work/find.failure GITHUB_OUTPUT=$out GITHUB_STEP_SUMMARY='' "$here/../release-report/release-report.sh" find "$1" "$2" \
    >"$log" 2>&1 || rc=$?
  cat "$log" >&2
  if [ "$rc" -ne 0 ]; then
    cp "$work/find.failure" "$work/gh.err" 2>/dev/null || cp "$log" "$work/gh.err"
    return 1
  fi
  sed -n 's/^also=//p' "$out" >"$work/also"
  sed -n 's/^pr=//p' "$out" | tail -n 1
}

# Commits the development bump to <branch>, unless its head carries it already; sets `bumped` to the new head,
# or to the unchanged head. A dry run computes the bump and writes nothing. Fails with the cause in $work/gh.err.
commit_bump() { # <branch> <package> <version>
  local branch=$1 pkg=$2 version=$3 head tree dir b1 b2 newtree commit changed got
  bumped=''
  : >"$work/gh.err"
  head=$("$gh" api "repos/$repo/git/ref/heads/$branch" --jq .object.sha 2>>"$work/gh.err") || return 1
  dir=$(mktemp -d "$work/bump.XXXXXX")
  file_at DESCRIPTION "$head" "$dir/DESCRIPTION" || return 1
  file_at NEWS.md "$head" "$dir/NEWS.md" || return 1
  : >"$dir/out"
  GITHUB_OUTPUT=$dir/out "$here/../dev-bump/dev-bump.sh" "$dir" "$repo" "$default_branch" >>"$work/gh.err" 2>&1 || return 1
  changed=$(sed -n 's/^changed=//p' "$dir/out")
  got=$(sed -n 's/^version=//p' "$dir/out")
  if [ "$got" != "$version.9000" ]; then
    echo "\`$branch\` carries $pkg $got, not $version or $version.9000" >"$work/gh.err"
    return 1
  fi
  if [ "$changed" != true ]; then
    bumped=$head
    bump_note="\`$branch\` carries the development bump already"
    return 0
  fi
  spend
  if dry; then
    bumped=$head
    bump_note="would commit the development bump, $pkg $version.9000, to \`$branch\`"
    return 0
  fi
  tree=$("$gh" api "repos/$repo/git/commits/$head" --jq .tree.sha 2>>"$work/gh.err") || return 1
  b1=$("$gh" api -X POST "repos/$repo/git/blobs" -F "content=@$dir/DESCRIPTION" -f encoding=utf-8 --jq .sha 2>>"$work/gh.err") || return 1
  b2=$("$gh" api -X POST "repos/$repo/git/blobs" -F "content=@$dir/NEWS.md" -f encoding=utf-8 --jq .sha 2>>"$work/gh.err") || return 1
  newtree=$("$gh" api -X POST "repos/$repo/git/trees" -f "base_tree=$tree" \
    -f 'tree[][path]=DESCRIPTION' -f 'tree[][mode]=100644' -f 'tree[][type]=blob' -f "tree[][sha]=$b1" \
    -f 'tree[][path]=NEWS.md' -f 'tree[][mode]=100644' -f 'tree[][type]=blob' -f "tree[][sha]=$b2" \
    --jq .sha 2>>"$work/gh.err") || return 1
  commit=$("$gh" api -X POST "repos/$repo/git/commits" -f "message=Bump version to $version.9000" -f "tree=$newtree" \
    -f "parents[]=$head" --jq .sha 2>>"$work/gh.err") || return 1
  "$gh" api -X PATCH "repos/$repo/git/refs/heads/$branch" -f "sha=$commit" -F force=false --jq .object.sha >/dev/null 2>>"$work/gh.err" ||
    return 1
  bumped=$commit
  bump_note="committed the development bump, $pkg $version.9000, to \`$branch\` as $(commit_link "$commit")"
}

# Creates or updates github-actions[bot]'s comment on <pr> that starts with <marker>, from <body file>.
upsert_comment() { # <pr> <marker> <body file>
  local id
  id=$("$gh" api --paginate "repos/$repo/issues/$1/comments?per_page=100" \
    --jq ".[] | select(.user.login == \"$bot\" and (.body | startswith(\"$2\"))) | .id" 2>>"$work/gh.err" | tail -n 1) || return 1
  if [ -n "$id" ]; then
    "$gh" api -X PATCH "repos/$repo/issues/comments/$id" -F "body=@$3" --jq .html_url 2>>"$work/gh.err"
  else
    "$gh" api -X POST "repos/$repo/issues/$1/comments" -F "body=@$3" --jq .html_url 2>>"$work/gh.err"
  fi
}

# --- the comment ------------------------------------------------------------

done_lines=()
left=''
commands=''
handover() { # <what is left> <commands>
  left=$1
  commands=$2
  warn "Handed over" "$title: $1"
}
did() { done_lines+=("$1"); }
first_err() { grep -m 1 . "$work/gh.err" || echo "no message"; }

# Writes the version's comment, or shows it on a dry run; without a checklist pull request, the summary has it.
report() { # <pr> <outcome>
  local pr=$1 outcome=$2 body l
  body=$(mktemp "$work/comment.XXXXXX")
  {
    echo "<!-- release-status: $title -->"
    echo "### Release status: $title $outcome"
    echo
    printf 'Run [%s](%s), %s.\n' "${GITHUB_RUN_ID:-0}" "$run_url" "$(date -u '+%Y-%m-%d %H:%M UTC')"
    echo
    for l in "${done_lines[@]+"${done_lines[@]}"}"; do echo "- $l"; done
    if [ -n "$left" ]; then
      echo
      echo "**Left to the maintainer:** $left"
      if [ -n "$commands" ]; then
        echo
        echo '```sh'
        printf '%s\n' "$commands"
        echo '```'
      fi
    fi
  } >"$body"
  summary "#### Comment${pr:+ on #$pr}" "" '````markdown' "$(cat "$body")" '````' ""
  if [ -z "$pr" ] || dry; then
    return 0
  fi
  upsert_comment "$pr" "<!-- release-status: $title -->" "$body" >/dev/null ||
    warn "Comment not written" "Writing the release status comment on #$pr failed: $(tail -n 1 "$work/gh.err"). The run's summary has it."
}

# Stops a version with a failure that is also reported on its checklist pull request.
stop() { # <pr> <title> <message> [<excerpt>] -- <advice>... ; the comment line and what is left come from STOP_DID and STOP_LEFT
  local pr=$1
  shift
  failure "$title" "$@"
  did "**Stopped:** $STOP_DID"
  handover "$STOP_LEFT" ""
  report "$pr" "❌"
}

# --- step 4: finish ---------------------------------------------------------

finish() { # <package> <version> <target> <pr>
  local pkg=$1 version=$2 target=$3 pr=$4 info changed head hrepo hbase before merged
  local qdef qhead qrepo qbranch bump bump_commands
  qdef=$(printf '%q' "$default_branch")
  qrepo=$(printf '%q' "$repo")
  if [ -z "$pr" ]; then
    endgroup
    warn "No checklist pull request" \
      "$title is tagged and published, but no single checklist pull request carries its marker, so the merge, the development bump and closing are left to the maintainer."
    did "No single checklist pull request carries \`<!-- release-checklist: $title -->\`."
    handover "merge the release branch into \`$default_branch\` and commit the development bump, or, on the fast path, commit the bump to \`$default_branch\`." ""
    report "" "⚠️"
    return 0
  fi
  if ! info=$("$gh" api "repos/$repo/pulls/$pr" \
    --jq '[.changed_files, .head.ref, (.head.repo.full_name // "-"), .base.ref, (.merged_at != null)] | @tsv' 2>"$work/gh.err"); then
    failure "$title" "The checklist pull request cannot be read" "Reading #$pr failed: $(first_err)." "$work/gh.err" -- \
      "Dispatch the workflow again: the release is tagged and published, and the next run finishes it while #$pr is open." \
      "If #$pr is merged already, no later run takes it up: check that \`$default_branch\` holds the released commit $target, merge it there if not, and land the development bump."
    return 1
  fi
  IFS=$'\t' read -r changed head hrepo hbase before <<<"$info"
  qhead=$(printf '%q' "$head")
  qbranch=$(printf '%q' "dev-bump-$version")
  # A branch that carries the bump already has nothing to commit.
  bump="curl -fsSL $bump_url | bash -s -- . $qrepo $qdef
git diff --quiet HEAD || git commit -am 'Bump version to $version.9000'
git push origin $qbranch"
  bump_commands="git fetch origin
git switch -c $qbranch origin/$qdef
$bump"
  # The commands run in their own shell, which stops at a merge that conflicts, before anything is committed or pushed.
  local conflicts="# Where the merge conflicts, this stops. Resolve the conflicts, taking $default_branch's side
# except for the release's fixes and its NEWS.md section, git add the resolved files, and git commit --no-edit;
# then run the lines below the merge by hand."

  if [ "$before" = true ]; then
    # Merged before CRAN accepted the release: the default branch may have moved on, so its bump is the maintainer's.
    val "path" "#$pr is merged already"
    # A fix submitted after the merge, from another branch, may not be on the default branch;
    # a squash or rebase merge brings the content there without the commit, and looks the same.
    if ! reaches "$default_branch" "$target"; then
      endgroup
      handover "#$pr was merged before this run, but the comparison does not show that \`$default_branch\` reaches the released commit $(commit_link "$target"), as when a later fix was submitted from another branch, or after a squash or rebase merge. The workflow merges nothing and commits no bump: bring the released commit onto \`$default_branch\` first, through a pull request merged with a merge commit, then the development bump. After a squash or rebase merge, look first whether its content is there already, with \`git fetch origin $default_branch $target\` and \`git diff origin/$default_branch $target\`: if it is, leave out the line \`git merge\`, and land only the bump." \
        "bash -euo pipefail <<'EOF'
git fetch origin
git fetch origin $target
# The commits the default branch lacks.
git --no-pager log --oneline origin/$qdef..$target
git switch -c $qbranch origin/$qdef
$conflicts
git merge --no-edit $target
$bump
EOF"
      report "$pr" "⚠️"
      return 0
    fi
    endgroup
    handover "#$pr was merged before this run, and \`$default_branch\` reaches the released commit, so the workflow merges nothing and commits no bump: unless \`$default_branch\` carries a development version already, land the development bump there through a pull request." \
      "$bump_commands"
    report "$pr" "⚠️"
    return 0
  fi

  if [ "$changed" = 0 ]; then
    # The fast path: the release was made from the default branch.
    val "path" "fast: #$pr changes no file"
    if ! reaches "$default_branch" "$target"; then
      endgroup
      handover "\`$default_branch\` does not reach the released commit $(commit_link "$target"), so the bump is not the workflow's to write: bring the release onto \`$default_branch\`, commit the bump there, and close #$pr." ""
      report "$pr" "⚠️"
      return 0
    fi
    if ! commit_bump "$default_branch" "$pkg" "$version"; then
      endgroup
      handover "the development bump could not be committed to \`$default_branch\` ($(first_err)), as where the branch is protected. Land it through a pull request, then close #$pr, which stays open until then." \
        "$bump_commands"
      report "$pr" "⚠️"
      return 0
    fi
    did "${bump_note^}."
    if dry; then
      did "Would close the empty checklist pull request #$pr."
      endgroup
      report "$pr" "(dry run)"
      return 0
    fi
    spend
    if ! "$gh" api -X PATCH "repos/$repo/pulls/$pr" -f state=closed --jq .state >/dev/null 2>"$work/gh.err"; then
      failure "$title" "The checklist pull request could not be closed" "Closing #$pr failed: $(first_err)." "$work/gh.err" -- \
        "Dispatch the workflow again, or close #$pr by hand; the bump is on \`$default_branch\`."
      handover "closing #$pr failed ($(first_err)); the next run closes it, or close it by hand." ""
      report "$pr" "⚠️"
      return 1
    fi
    did "Closed the empty checklist pull request #$pr. A push with the workflow's token starts no workflows on \`$default_branch\`; they run at its next push."
    report "$pr" "✅"
    endgroup
    notice "Released" "$title is tagged, published and bumped on $default_branch; #$pr is closed."
    return 0
  fi

  # The default path: the checklist pull request is the release pull request.
  val "path" "default: #$pr from $hrepo:$head into $hbase"
  local hint="bash -euo pipefail <<'EOF'
git fetch origin
git switch $qhead
$conflicts
git merge --no-edit origin/$qdef
curl -fsSL $bump_url | bash -s -- . $qrepo $qdef
git diff --quiet HEAD || git commit -am 'Bump version to $version.9000'
git push origin $qhead
gh pr merge $pr --merge
EOF"
  if [ "$hrepo" != "$repo" ] || [ "$hbase" != "$default_branch" ]; then
    endgroup
    handover "#$pr merges \`$hrepo:$head\` into \`$hbase\`, not a branch of $repo into \`$default_branch\`, so its merge is not the workflow's to make: merge \`$default_branch\` into the release branch, commit the development bump there, and merge #$pr with a merge commit." ""
    report "$pr" "⚠️"
    return 0
  fi
  if ! reaches "$head" "$target"; then
    endgroup
    handover "the release branch \`$head\` does not reach the released commit $(commit_link "$target"), so the workflow does not merge it: check the branch, then merge \`$default_branch\` into it, commit the development bump, and merge #$pr with a merge commit." "$hint"
    report "$pr" "⚠️"
    return 0
  fi
  local hsha
  : >"$work/gh.err"
  if ! hsha=$("$gh" api "repos/$repo/git/ref/heads/$head" --jq .object.sha 2>>"$work/gh.err") ||
    ! file_at DESCRIPTION "$hsha" "$work/head-DESCRIPTION"; then
    failure "$title" "The release branch cannot be read" "Reading DESCRIPTION at the head of \`$head\` failed: $(first_err); nothing was merged or bumped." "$work/gh.err" -- \
      "Dispatch the workflow again: the release is tagged and published, and the next run finishes it while #$pr is open."
    return 1
  fi
  if [ "$(dcf_field Version "$work/head-DESCRIPTION")" = "$version.9000" ]; then
    did "\`$head\` carries the development bump already, so \`$default_branch\` is not merged into it again."
  elif dry; then
    spend
    did "Would merge \`$default_branch\` into \`$head\`."
  else
    spend
    if ! merged=$("$gh" api -X POST "repos/$repo/merges" -f "base=$head" -f "head=$default_branch" \
      -f "commit_message=Merge branch '$default_branch' into $head" --jq '.sha // ""' 2>"$work/gh.err"); then
      endgroup
      if grep -q 'HTTP 409' "$work/gh.err"; then
        handover "merging \`$default_branch\` into \`$head\` conflicts, as a hotfix's merge does by construction. Resolve it, commit the development bump, and merge #$pr with a merge commit." "$hint"
      else
        handover "merging \`$default_branch\` into \`$head\` failed ($(first_err)). Merge it, commit the development bump, and merge #$pr with a merge commit." "$hint"
      fi
      report "$pr" "⚠️"
      return 0
    fi
    if [ -n "$merged" ]; then
      did "Merged \`$default_branch\` into \`$head\` as $(commit_link "$merged")."
    else
      did "\`$head\` holds \`$default_branch\` already."
    fi
  fi
  if ! commit_bump "$head" "$pkg" "$version"; then
    endgroup
    handover "the development bump could not be committed to \`$head\` ($(first_err)). Commit it there and merge #$pr with a merge commit." \
      "git fetch origin
git switch $qhead
git pull --ff-only
curl -fsSL $bump_url | bash -s -- . $qrepo $qdef
git commit -am 'Bump version to $version.9000'
git push origin $qhead
gh pr merge $pr --merge"
    report "$pr" "⚠️"
    return 0
  fi
  did "${bump_note^}."
  if dry; then
    did "Would merge #$pr into \`$default_branch\` with a merge commit."
    endgroup
    report "$pr" "(dry run)"
    return 0
  fi
  spend
  if ! "$gh" api -X PUT "repos/$repo/pulls/$pr/merge" -f merge_method=merge -f "sha=$bumped" --jq .sha >"$work/merge.out" 2>"$work/gh.err"; then
    endgroup
    handover "merging #$pr into \`$default_branch\` failed ($(first_err)), as where \`$default_branch\` is protected. Merge it with a merge commit once its checks pass." \
      "gh pr merge $pr --merge"
    report "$pr" "⚠️"
    return 0
  fi
  did "Merged #$pr into \`$default_branch\` with a merge commit, $(commit_link "$(cat "$work/merge.out")"). A merge with the workflow's token starts no workflows on \`$default_branch\`; they run at its next push."
  endgroup
  notice "Released" "$title is tagged and published, and #$pr is merged with the development bump."
  report "$pr" "✅"
}

# Exit 0 when CRAN answers a HEAD request for <url> with success, 1 when it answers 404, and 2 otherwise, appending to curl.err.
cran_has() { # <url>
  local code
  code=$(curl --head --silent --show-error --location --retry 1 --connect-timeout 30 --max-time 120 \
    --output /dev/null --write-out '%{http_code}' "$1" 2>>"$work/curl.err") || return 2
  case $code in
    2??) return 0 ;;
    404) return 1 ;;
  esac
  echo "HTTP $code from $1" >>"$work/curl.err"
  return 2
}

# Step 1 for a draft, and again for a published release before its finish:
# the target is a full SHA whose DESCRIPTION carries the version,
# and, where P3M lists a later version than <version>, CRAN holds its tarball in src/contrib/ or the archive.
# <kind> is `draft` or `release`. Stops the version with a failure, reported on <pr>, and exit 1 otherwise.
check_release() { # <kind> <package> <version> <target> <url> <pr>
  local kind=$1 pkg=$2 version=$3 target=$4 url=$5 pr=$6 nothing abandoned cur=0 arc=0
  local dir=$work/$pkg-$version base="${pkg}_${version}.tar.gz"
  mkdir -p "$dir"
  nothing="nothing was tagged or published"
  abandoned="delete its draft, as for an abandoned version."
  if [ "$kind" != draft ]; then
    nothing="nothing was merged or bumped"
    abandoned="a maintainer turns the release back into a draft, or deletes it, and closes its checklist pull request."
  fi
  if ! valid_sha "$target"; then
    STOP_DID="the $kind's target \`$target\` is no full commit SHA, so the submitted commit is unknown; $nothing." \
      STOP_LEFT="set the $kind's target to the full SHA of the commit the accepted submission uploaded, recorded in its attempt comment; the next run finishes the release." \
      stop "$pr" "The $kind's target is no commit" \
      "$url targets \`$target\`, not the full SHA the submission writes, and a branch's head may have moved since; $nothing." -- \
      "Set the $kind's target to the full SHA of the submitted commit, recorded in its attempt comment, then dispatch the workflow."
    return 1
  fi
  if ! file_at DESCRIPTION "$target" "$dir/DESCRIPTION"; then
    failure "$title" "DESCRIPTION cannot be read" "Reading DESCRIPTION at $target failed: $(first_err); $nothing." "$work/gh.err" -- \
      "Dispatch the workflow again; the next scheduled run tries again in any case."
    return 1
  fi
  if [ "$(dcf_field Package "$dir/DESCRIPTION")" != "$pkg" ] || [ "$(dcf_field Version "$dir/DESCRIPTION")" != "$version" ]; then
    STOP_DID="DESCRIPTION at the $kind's target $(commit_link "$target") carries $(dcf_field Package "$dir/DESCRIPTION") $(dcf_field Version "$dir/DESCRIPTION"), not $title; $nothing." \
      STOP_LEFT="set the $kind's target to the commit the accepted submission uploaded; the next run finishes the release." \
      stop "$pr" "The $kind's target is not $title" \
      "DESCRIPTION at $target carries $(dcf_field Package "$dir/DESCRIPTION") $(dcf_field Version "$dir/DESCRIPTION"); $nothing." -- \
      "Set the $kind's target to the commit of the accepted submission, recorded in its attempt comment, then dispatch the workflow."
    return 1
  fi
  did "The $kind's target $(commit_link "$target") carries $title."
  version_eq "$served" "$version" && return 0
  : >"$work/curl.err"
  cran_has "$cran/src/contrib/$base" || cur=$?
  [ "$cur" -eq 0 ] || cran_has "$cran/src/contrib/Archive/$pkg/$base" || arc=$?
  if [ "$cur" -eq 0 ] || [ "$arc" -eq 0 ]; then
    did "CRAN holds \`$base\`, so it published $version."
    return 0
  fi
  if [ "$cur" -eq 1 ] && [ "$arc" -eq 1 ]; then
    STOP_DID="P3M lists $pkg $served, and CRAN holds no \`$base\` in src/contrib/ or its archive, so CRAN never published $version; $nothing." \
      STOP_LEFT="CRAN never published $version: $abandoned" \
      stop "$pr" "CRAN never published $title" \
      "P3M lists $pkg $served, later than $version, and neither $cran/src/contrib/$base nor its archive copy exists, so CRAN never published $version; $nothing." -- \
      "CRAN never published $version: $abandoned"
    return 1
  fi
  failure "$title" "CRAN cannot be read" \
    "Asking CRAN for $cran/src/contrib/$base and its archive copy failed: $(tail -n 1 "$work/curl.err"); $nothing." "$work/curl.err" -- \
    "The next scheduled run tries again, or dispatch the workflow later."
  return 1
}

# --- a published release whose checklist pull request is open ---------------

resume() { # <tag> <package> <version> <target> <url>
  local tag=$1 pkg=$2 version=$3 target=$4 url=$5 pr tagged
  group "Release: $title, published"
  val "release" "$url"
  local rc=0
  accepted "$pkg" "$version" || rc=$?
  if [ "$rc" -eq 1 ]; then
    warn "Published before CRAN lists it" \
      "$url is published and its checklist pull request is open, but P3M does not list $title yet, so nothing is merged or bumped until it does."
  fi
  [ "$rc" -eq 0 ] || return 0
  summary "### $title" "" "- Release: [$title]($url), published, with its checklist pull request still open." "- P3M lists $pkg $served." ""
  # Only an open one marks the release as unfinished; one merged before was finished, or handed over, by an earlier run.
  if ! pr=$(checklist_pr "$pkg" "$version" false); then
    failure "$title" "The checklist pull request cannot be found" "$(first_err)" -- \
      "Dispatch the workflow again; the next scheduled run tries again in any case."
    return 1
  fi
  [ -n "$pr" ] || {
    endgroup
    say "$title: an open pull request carries its checklist marker, but none counts as its checklist pull request; nothing to finish."
    summary "- No open pull request counts as the checklist pull request of $title; nothing to finish." ""
    return 0
  }
  did "[$title]($url) is published already, and its checklist pull request is still open, so this run finishes it."
  check_release release "$pkg" "$version" "$target" "$url" "$pr" || return 1
  if ! tagged=$(tag_commit "$tag" 2>"$work/gh.err"); then
    failure "$title" "The tag cannot be read" "Reading the tag $tag failed: $(first_err)." "$work/gh.err" -- \
      "Dispatch the workflow again; nothing was written."
    return 1
  fi
  if [ "$tagged" != "$target" ]; then
    STOP_DID="the tag \`$tag\` points to \`${tagged:-nothing}\`, not to the release's target $(commit_link "$target"), so nothing was merged or bumped." \
      STOP_LEFT="decide which commit CRAN accepted, and make the tag and the release agree; the next run then finishes the release." \
      stop "$pr" "The tag $tag is not on the release's target" \
      "The release $url targets $target, and the tag $tag points to ${tagged:-nothing}; nothing was written." -- \
      "Find the commit CRAN accepted from the attempt comments on the checklist pull request."
    return 1
  fi
  did "The tag \`$tag\` is on $(commit_link "$target")."
  finish "$pkg" "$version" "$target" "$pr"
}

# --- a draft ----------------------------------------------------------------

process() { # <tag> <package> <version> <target> <url> <id>
  local tag=$1 pkg=$2 version=$3 target=$4 url=$5 id=$6
  local pr tagged tagsha msg latest dir
  dir=$work/$pkg-$version
  mkdir -p "$dir"

  group "Release: $title"
  val "draft" "$url, id $id"
  val "target" "$target"
  accepted "$pkg" "$version" || return 0
  summary "### $title" "" "- Draft release: [$title]($url), tag name \`$tag\`" "- P3M lists $pkg $served." ""

  if ! pr=$(checklist_pr "$pkg" "$version"); then
    failure "$title" "The checklist pull request cannot be found" "$(first_err) Nothing was written." -- \
      "Dispatch the workflow again; the next scheduled run tries again in any case." \
      "If the search for merged ones keeps failing, open a pull request into \`$default_branch\` whose body starts with \`<!-- release-checklist: $title -->\`, an empty one if nothing is left to merge: an open one is found without the search." \
      "Or write the tag and publish the draft by hand, and land the development bump."
    return 1
  fi
  val "checklist pull request" "${pr:-(none)}"
  [ ! -s "$work/also" ] ||
    did "Other merged pull requests carry the checklist marker of $title as well: $(cat "$work/also"). #$pr was merged last, so this comment is there."

  # 1. check
  if grep -qxF "$tag" "$work/duplicates"; then
    STOP_DID="several drafts carry the tag name \`$tag\`; nothing was tagged or published." \
      STOP_LEFT="keep the draft CRAN accepted and delete the others; the next run finishes the release." \
      stop "$pr" "Several drafts of $title" \
      "More than one draft release with the submission marker carries the tag name $tag; nothing was tagged or published." -- \
      "Keep the draft of the submission CRAN accepted, the one whose target the attempt comments on the checklist pull request record, and delete the others." \
      "The next scheduled run then finishes the release, or dispatch the workflow."
    return 1
  fi
  check_release draft "$pkg" "$version" "$target" "$url" "$pr" || return 1

  # 2. tag; from here on the run writes to this release.
  spend
  if ! tagged=$(tag_commit "$tag" 2>"$work/gh.err"); then
    failure "$title" "The tag cannot be read" "Reading the tag $tag failed: $(first_err); nothing was tagged or published." "$work/gh.err" -- \
      "Dispatch the workflow again; nothing was tagged or published."
    return 1
  fi
  if [ -n "$tagged" ] && [ "$tagged" != "$target" ]; then
    STOP_DID="the tag \`$tag\` points to $(commit_link "$tagged"), not to the draft's target $(commit_link "$target"); nothing was published." \
      STOP_LEFT="decide which commit CRAN accepted, and make the draft's target and the tag agree." \
      stop "$pr" "The tag $tag points elsewhere" \
      "The tag $tag points to $tagged, and the draft targets $target; a tag is never moved, so nothing was published." -- \
      "Find out which commit CRAN accepted from the attempt comments on the checklist pull request." \
      "If the tag is right, set the draft's target to it; if not, the tag was written by mistake: a maintainer decides about deleting it, since a tag cannot be recalled from clones."
    return 1
  fi
  if [ -n "$tagged" ]; then
    did "The tag \`$tag\` exists on $(commit_link "$target") already."
  else
    if ! file_at NEWS.md "$target" "$dir/NEWS.md" || ! news_section "$dir/NEWS.md" "$pkg" "$version" >"$dir/section"; then
      failure "$title" "No NEWS.md section for the tag" \
        "NEWS.md at $target has no section headed \`# $pkg $version\`, or cannot be read: $(first_err); nothing was tagged or published." "$work/gh.err" -- \
        "Check the draft's target: the submission drafted it from a commit with that section."
      return 1
    fi
    msg=$dir/message
    { printf '%s\n\n' "$title"; cat "$dir/section"; } >"$msg"
    if dry; then
      did "Would write the annotated tag \`$tag\` on $(commit_link "$target"), with the version's NEWS.md section as its message."
    else
      if ! tagsha=$("$gh" api -X POST "repos/$repo/git/tags" -f "tag=$tag" -F "message=@$msg" -f "object=$target" -f type=commit \
        --jq .sha 2>"$work/gh.err") ||
        ! "$gh" api -X POST "repos/$repo/git/refs" -f "ref=refs/tags/$tag" -f "sha=$tagsha" --jq .ref >/dev/null 2>>"$work/gh.err"; then
        failure "$title" "The tag could not be written" "Writing the tag $tag failed: $(first_err); nothing was published." "$work/gh.err" -- \
          "Check that the calling job grants \`contents: write\`, and that no ruleset protects tags against the workflow's token, then dispatch the workflow again."
        did "**Stopped:** writing the tag \`$tag\` failed; nothing was published."
        handover "write the tag, or let the workflow write it, then dispatch the workflow again." \
          "git fetch origin
git tag -a $tag $target -F - <<'EOF'
$(cat "$msg")
EOF
git push origin $tag"
        report "$pr" "❌"
        return 1
      fi
      did "Wrote the annotated tag \`$tag\` on $(commit_link "$target")."
    fi
  fi

  # 3. publish
  if dry; then
    if version_eq "$served" "$version"; then
      did "Would publish the draft as the latest release."
    else
      did "Would publish the draft, not as the latest release, since P3M lists $pkg $served."
    fi
  else
    # Only the version P3M lists is the latest; an older one finished after it is published below it.
    latest=false
    ! version_eq "$served" "$version" || latest=true
    if ! "$gh" api -X PATCH "repos/$repo/releases/$id" -F draft=false -f "make_latest=$latest" --jq .html_url >/dev/null 2>"$work/gh.err"; then
      STOP_DID="publishing the draft failed; the tag stays, and the next run publishes it." \
        STOP_LEFT="dispatch the workflow again once the token can publish releases." \
        stop "$pr" "The release could not be published" "Publishing $url failed: $(first_err)." "$work/gh.err" -- \
        "Check that the calling job grants \`contents: write\`, then dispatch the workflow again; the tag stays."
      return 1
    fi
    if [ "$latest" = true ]; then
      did "Published [$title]($url) as the latest release."
    else
      did "Published [$title]($url), not as the latest release, since P3M lists $pkg $served."
    fi
    printf '%s\n' "$title" >>"$work/published"
  fi

  # 4. finish
  finish "$pkg" "$version" "$target" "$pr"
}

failed=0
: >"$work/published"
while IFS=$'\t' read -r state tag pkg version target url id <&3; do
  title="$pkg $version"
  done_lines=()
  left=''
  commands=''
  : >"$work/gh.err"
  if [ "$state" = draft ]; then
    process "$tag" "$pkg" "$version" "$target" "$url" "$id" || failed=1
  else
    resume "$tag" "$pkg" "$version" "$target" "$url" || failed=1
  fi
done 3<"$work/matching"

if [ -n "${GITHUB_OUTPUT:-}" ] && [ -s "$work/published" ]; then
  { echo "published<<EOF_PUBLISHED"; cat "$work/published"; echo "EOF_PUBLISHED"; } >>"$GITHUB_OUTPUT"
fi
exit "$failed"
