#!/usr/bin/env bash
# Board-hygiene checks for /sod-summary: compares my assigned open issues and my
# local checkouts against their status on the KT Main board (project 111), and
# emits a single JSON document of suggested actions. Nothing here changes any
# state; the skill asks before acting on each suggestion.
#
# Why: tickets drift out of step with reality. A PR merges without a "Fix #N"
# so the ticket never closes, or work starts on a branch while the card still
# says "Ready to work on", and the board stops being a true picture of what I'm
# doing.
#
# Output (stdout, JSON):
#   {
#     close_candidates:   open issues with a merged linked PR (qa_pending marks
#                         ones legitimately waiting on QA)
#     to_in_progress:     "Ready to work on"/"Backlog" issues with evidence of work
#     to_review_qa:       active-status issues with an open, non-draft linked PR
#     parents_complete:   open issues whose sub-issues are all closed
#     not_on_board:       assigned issues missing from the board or with no Status
#     in_progress_count:  number of my issues in "In progress"
#     unsaved_work:       worktrees with uncommitted changes or unpushed commits
#     leftover_worktrees: worktrees whose PR is merged/closed or issue is closed
#     errors:             anything that failed, so partial results never look clean
#   }
#
# A "linked PR" is one GitHub records as closing the issue, or one that
# cross-references it from a branch whose name carries the issue number. A PR
# that merely mentions "#N" in passing is deliberately not counted.

set -uo pipefail

PROJECT_NUMBER=111
GIT_ROOT="$HOME/git"
ACTIVE_FOR_IN_PROGRESS='["Ready to work on","Backlog"]'
ACTIVE_FOR_REVIEW='["Ready to work on","Backlog","In progress"]'

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
: > "$TMPDIR/errors.txt"

err() { echo "$*" >> "$TMPDIR/errors.txt"; }

# Run a GraphQL query and keep whatever data came back. A missing issue number
# makes GitHub return partial data plus an errors array; gh exits non-zero in
# that case, but the data for every other alias is still good.
graphql() {
  local query_file=$1 out=$2
  gh api graphql -F query=@"$query_file" > "$out" 2> "$out.stderr"
  if ! jq -e '.data' "$out" > /dev/null 2>&1; then
    err "graphql $(basename "$query_file") failed: $(head -c 300 "$out.stderr")"
    echo '{"data":{}}' > "$out"
  fi
}

# ---------------------------------------------------------------------------
# 1. My open assigned issues, then one batched GraphQL query per repo with an
#    alias per issue (one round trip per repo instead of one per issue).
# ---------------------------------------------------------------------------

if ! gh search issues --assignee=@me --state=open --limit=200 \
       --json number,repository > "$TMPDIR/assigned.json" 2> "$TMPDIR/assigned.stderr"; then
  err "gh search issues failed: $(head -c 300 "$TMPDIR/assigned.stderr")"
  echo '[]' > "$TMPDIR/assigned.json"
fi

ISSUE_FIELDS='
  number title url state
  labels(first: 20) { nodes { name } }
  subIssuesSummary { total completed }
  subIssues(first: 20) { nodes { title state labels(first: 10) { nodes { name } } } }
  projectItems(first: 10) {
    nodes {
      id
      project { number }
      fieldValueByName(name: "Status") {
        ... on ProjectV2ItemFieldSingleSelectValue { name updatedAt }
      }
    }
  }
  closedByPullRequestsReferences(first: 10, includeClosedPrs: true) {
    nodes { number url title state merged mergedAt isDraft headRefName }
  }
  timelineItems(last: 100, itemTypes: [CROSS_REFERENCED_EVENT]) {
    nodes {
      ... on CrossReferencedEvent {
        source {
          ... on PullRequest {
            number url title state merged mergedAt isDraft headRefName
            repository { nameWithOwner }
          }
        }
      }
    }
  }
'

mkdir -p "$TMPDIR/q"
for repo in $(jq -r '[.[].repository.nameWithOwner] | unique | .[]' "$TMPDIR/assigned.json"); do
  owner=${repo%/*}
  name=${repo#*/}
  safe=${repo//\//_}
  {
    echo "query { repository(owner: \"$owner\", name: \"$name\") {"
    for n in $(jq -r --arg r "$repo" '.[] | select(.repository.nameWithOwner == $r) | .number' \
                 "$TMPDIR/assigned.json"); do
      echo "  i$n: issue(number: $n) { $ISSUE_FIELDS }"
      # Branch names containing the number; refs' query is a substring match,
      # so the digit-boundary check happens in jq below.
      echo "  b$n: refs(refPrefix: \"refs/heads/\", query: \"$n\", first: 20) { nodes { name } }"
    done
    echo "} }"
  } > "$TMPDIR/q/$safe.graphql"
  ( graphql "$TMPDIR/q/$safe.graphql" "$TMPDIR/q/$safe.json" ) &
done
wait

# ---------------------------------------------------------------------------
# 2. Local checkouts: every kaarbontech repo under ~/git and all its worktrees.
#    Sibling checkouts like ~/git/puppet-gh2152 are worktrees of ~/git/puppet,
#    so repos are de-duplicated on their common git dir.
# ---------------------------------------------------------------------------

# Map an origin URL to owner/repo, or nothing if it isn't a kaarbontech repo.
repo_from_url() {
  sed -nE 's#^(git@[^:]+:|https://github\.com/)(kaarbontech/[^/]+)$#\2#p' <<< "${1%.git}"
}

# Work out which issue a branch or worktree directory is for, as "owner/repo N".
# Conventions seen in the wild: drains ".worktrees/15110_slug" and
# "bigpresh/15110-slug"; puppet "gh2225_slug" and cross-repo "drains16167_slug".
issue_ref_for() {
  local repo=$1 text=$2 n
  if [[ $text =~ (^|[/_-])drains([0-9]{3,})([_-]|$) ]]; then
    echo "kaarbontech/drains ${BASH_REMATCH[2]}"
  elif [[ $text =~ (^|[/_-])gh-?([0-9]{3,})([_-]|$) ]]; then
    echo "$repo ${BASH_REMATCH[2]}"
  elif [[ $text =~ (^|/)([0-9]{3,})([_-]|$) ]]; then
    echo "$repo ${BASH_REMATCH[2]}"
  fi
}

declare -A SEEN_GITDIR=()
: > "$TMPDIR/repos.tsv"
for dir in "$GIT_ROOT"/*/; do
  dir=${dir%/}
  [[ -L $dir ]] && continue
  [[ -e $dir/.git ]] || continue
  url=$(git -C "$dir" remote get-url origin 2>/dev/null) || continue
  repo=$(repo_from_url "$url")
  [[ -n $repo ]] || continue
  common=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || continue
  [[ -n ${SEEN_GITDIR[$common]:-} ]] && continue
  SEEN_GITDIR[$common]=1
  printf '%s\t%s\n' "$repo" "$dir" >> "$TMPDIR/repos.tsv"
done

# Fetch first so "unpushed" is measured against what GitHub really has.
while IFS=$'\t' read -r repo dir; do
  (
    timeout 60 git -C "$dir" fetch --quiet --prune origin 2> "$TMPDIR/fetch.${repo//\//_}.stderr" \
      || err "git fetch failed for $repo ($dir); unpushed counts may be overstated"
  ) &
done < "$TMPDIR/repos.tsv"
wait

: > "$TMPDIR/worktrees.ndjson"
while IFS=$'\t' read -r repo dir; do
  main_wt=$(git -C "$dir" rev-parse --show-toplevel)
  git -C "$dir" worktree list --porcelain \
    | awk '/^worktree /{p=substr($0,10)} /^branch /{b=substr($0,8)} /^detached/{b=""} /^$/{print p "\t" b; p=""; b=""} END{if(p!="")print p "\t" b}' \
    | while IFS=$'\t' read -r wt branch; do
        [[ -d $wt ]] || continue
        branch=${branch#refs/heads/}
        is_main=false
        [[ $wt == "$main_wt" ]] && is_main=true
        # The main checkout gathers scratch files, so only tracked changes count there.
        if $is_main; then
          untracked=0
        else
          untracked=$(git -C "$wt" ls-files --others --exclude-standard | wc -l)
        fi
        dirty=$(git -C "$wt" status --porcelain --untracked-files=no | wc -l)
        unpushed=$(git -C "$wt" rev-list --count HEAD --not --remotes=origin 2>/dev/null || echo 0)
        head_epoch=$(git -C "$wt" log -1 --format=%ct HEAD 2>/dev/null || echo 0)
        ref=$(issue_ref_for "$repo" "$branch")
        [[ -z $ref ]] && ref=$(issue_ref_for "$repo" "$(basename "$wt")")
        jq -nc --arg repo "$repo" --arg path "$wt" --arg branch "$branch" \
          --argjson is_main "$is_main" --argjson dirty "$dirty" \
          --argjson untracked "$untracked" --argjson unpushed "$unpushed" \
          --arg ref "$ref" --argjson head_epoch "${head_epoch:-0}" '
          { repo: $repo, path: $path, branch: $branch, is_main: $is_main,
            uncommitted_tracked: $dirty, untracked: $untracked, unpushed_commits: $unpushed,
            head_committed_epoch: $head_epoch,
            issue: (if $ref == "" then null
                    else ($ref | split(" ") | {repo: .[0], number: (.[1] | tonumber)}) end) }'
      done >> "$TMPDIR/worktrees.ndjson"
done < "$TMPDIR/repos.tsv"

# ---------------------------------------------------------------------------
# 3. PRs for each worktree's branch, plus the state of issues worktrees point at
#    that aren't in my assigned list (e.g. closed ones, or someone else's).
#    Squash-merged branches look "unpushed" once the remote branch is pruned,
#    so the PR state is what decides whether local commits are really at risk.
# ---------------------------------------------------------------------------

for repo in $(jq -r 'select(.is_main | not) | .repo' "$TMPDIR/worktrees.ndjson" | sort -u); do
  owner=${repo%/*}
  name=${repo#*/}
  safe=${repo//\//_}
  {
    echo "query { repository(owner: \"$owner\", name: \"$name\") {"
    jq -r --arg r "$repo" 'select(.repo == $r and (.is_main | not) and .branch != "") | .branch' \
      "$TMPDIR/worktrees.ndjson" | sort -u | awk '{ printf "  p%d: pullRequests(headRefName: \"%s\", first: 5, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { number url state merged mergedAt } }\n", NR, $0; print "#BRANCH " NR " " $0 > "/dev/stderr" }' 2> "$TMPDIR/q/wtmap.$safe"
    jq -r --arg r "$repo" 'select(.issue.repo == $r) | .issue.number' "$TMPDIR/worktrees.ndjson" \
      | sort -un | while read -r n; do
          echo "  w$n: issue(number: $n) { number state url }"
        done
    echo "} }"
  } > "$TMPDIR/q/wt.$safe.graphql"
  ( graphql "$TMPDIR/q/wt.$safe.graphql" "$TMPDIR/q/wt.$safe.json" ) &
done
wait

# Join each worktree to its newest PR and its issue's state.
: > "$TMPDIR/worktrees_enriched.ndjson"
while read -r wt; do
  repo=$(jq -r .repo <<< "$wt")
  safe=${repo//\//_}
  branch=$(jq -r .branch <<< "$wt")
  idx=$(awk -v b="$branch" '$1 == "#BRANCH" && $3 == b { print $2 }' "$TMPDIR/q/wtmap.$safe" 2>/dev/null)
  data_file="$TMPDIR/q/wt.$safe.json"
  [[ -f $data_file ]] || data_file=/dev/null
  jq -c --argjson wt "$wt" --arg idx "${idx:-}" '
    (.data.repository // {}) as $r
    | $wt
    + { pr: (if $idx == "" then null else ($r["p" + $idx].nodes[0] // null) end),
        issue_state: (if $wt.issue == null then null
                      else ($r["w" + ($wt.issue.number | tostring)].state // null) end),
        issue_url: (if $wt.issue == null then null
                    else ($r["w" + ($wt.issue.number | tostring)].url // null) end) }
  ' "$data_file" 2>/dev/null || echo "$wt" | jq -c '. + {pr: null, issue_state: null, issue_url: null}'
done < "$TMPDIR/worktrees.ndjson" >> "$TMPDIR/worktrees_enriched.ndjson"

# ---------------------------------------------------------------------------
# 4. Flatten issues and derive the suggestions.
# ---------------------------------------------------------------------------

# One record per assigned issue, with branch-name evidence and linked PRs.
jq -s --argjson project "$PROJECT_NUMBER" '
  def digit_match($n): test("(^|[^0-9])" + ($n | tostring) + "([^0-9]|$)");
  [ .[] | (.data.repository // {}) as $r
    | $r | to_entries[] | select(.key | startswith("i")) | .value | select(. != null)
    | . as $i
    | ($r["b" + ($i.number | tostring)].nodes // [] | map(.name) | map(select(digit_match($i.number))))
        as $branches
    | ([ $i.projectItems.nodes[] | select(.project.number == $project) ] | first) as $item
    | ( ($i.closedByPullRequestsReferences.nodes // [])
        + [ ($i.timelineItems.nodes // [])[] | .source | select(.number != null)
            | select(.headRefName | digit_match($i.number)) ] )
      | unique_by(.url) as $prs
    | { number: $i.number, title: $i.title, url: $i.url,
        labels: [ $i.labels.nodes[].name ],
        status: ($item.fieldValueByName.name // null),
        status_since: ($item.fieldValueByName.updatedAt // null),
        on_board: ($item != null),
        branches: $branches,
        prs: $prs,
        sub_issues: $i.subIssuesSummary,
        qa_pending: (
          ([ $i.labels.nodes[].name ] | any(test("^QA: (Ready to Test|In Progress)")))
          or ([ $i.subIssues.nodes[] | select(.state == "OPEN")
                | select(.title | test("^\\[QA\\]")) ] | length > 0)) }
  ]' "$TMPDIR"/q/kaarbontech_*.json > "$TMPDIR/issues.json" 2>/dev/null \
  || { err "failed to assemble issue records"; echo '[]' > "$TMPDIR/issues.json"; }

jq -n \
  --slurpfile issues "$TMPDIR/issues.json" \
  --slurpfile wts "$TMPDIR/worktrees_enriched.ndjson" \
  --rawfile errors "$TMPDIR/errors.txt" \
  --argjson for_in_progress "$ACTIVE_FOR_IN_PROGRESS" \
  --argjson for_review "$ACTIVE_FOR_REVIEW" '
  def brief: { number, title, url, status };
  # Unpushed commits on a squash-merged branch are only safe if they predate the
  # merge; anything committed after it exists nowhere but this machine.
  def unpushed_is_safe: .unpushed_commits == 0
    or ((.pr.merged // false) and .head_committed_epoch > 0
        and .head_committed_epoch <= (.pr.mergedAt | fromdateiso8601));
  def pr_brief: { number, url, title, state, mergedAt, isDraft };
  ($issues[0]) as $issues
  | ($wts // []) as $wts
  # Each issue gets at most one status suggestion: close beats Review/QA beats
  # In progress, so the same ticket is never offered two contradictory moves.
  | def has_open_pr: any(.prs[]; .state == "OPEN");
    def is_close_candidate: any(.prs[]; .merged) and (has_open_pr | not);
    def is_review_candidate: (.status as $s | $for_review | index($s))
                             and any(.prs[]; .state == "OPEN" and (.isDraft | not));
  {
      close_candidates: [ $issues[]
        | select(is_close_candidate)
        | brief + { qa_pending, merged_prs: [ .prs[] | select(.merged) | pr_brief ] } ],

      to_in_progress: [ $issues[] | . as $i
        | select(.status as $s | $for_in_progress | index($s))
        | select((is_close_candidate or is_review_candidate) | not)
        | ([ $wts[] | . as $w
               | select($w.issue != null and $w.issue.number == $i.number
                        and ($i.url | contains("/" + $w.issue.repo + "/"))) | $w.path ]) as $local
        | select((.branches | length) > 0 or (.prs | length) > 0 or ($local | length) > 0)
        | brief + { evidence: { branches, local_worktrees: $local,
                                prs: [ .prs[] | pr_brief ] } } ],

      to_review_qa: [ $issues[]
        | select(is_review_candidate)
        | select(is_close_candidate | not)
        | brief + { open_prs: [ .prs[] | select(.state == "OPEN" and (.isDraft | not)) | pr_brief ] } ],

      parents_complete: [ $issues[]
        | select(.sub_issues.total > 0 and .sub_issues.completed == .sub_issues.total)
        | brief + { sub_issues } ],

      not_on_board: [ $issues[] | select((.on_board | not) or .status == null)
        | brief + { on_board } ],

      in_progress_count: ([ $issues[] | select(.status == "In progress") ] | length),

      unsaved_work: [ $wts[]
        | select(.uncommitted_tracked > 0 or .untracked > 0
                 or (unpushed_is_safe | not))
        | { repo, path, branch, uncommitted_tracked, untracked, unpushed_commits,
            pr: .pr, issue_url } ],

      leftover_worktrees: [ $wts[]
        | select(.is_main | not)
        | select((.pr.merged // false) or (.pr.state // "") == "CLOSED" or .issue_state == "CLOSED")
        | select(any(.pr.state // ""; . == "OPEN") | not)
        | { repo, path, branch, pr, issue_url, issue_state,
            safe_to_remove: (.uncommitted_tracked == 0 and .untracked == 0
                             and unpushed_is_safe),
            # drains worktrees own an isolated test schema that only repo-tools drops.
            remove_command: (if .repo == "kaarbontech/drains"
              then "PATH=\"$HOME/git/drains/packages/@kt-devel-scripts/repo-tools/node_modules/.bin:$PATH\" pnpm --silent --dir \"$HOME/git/drains\" --filter @kt-devel-scripts/repo-tools cli remove-worktree " + (.path | @sh)
              else "git -C " + (.path | @sh) + " worktree remove " + (.path | @sh) end) } ],

      errors: ($errors | split("\n") | map(select(length > 0)))
    }'
