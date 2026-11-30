#!/usr/bin/env bash
# new-slice.sh - create an isolated git worktree for one delegated slice.
#
# Usage: new-slice.sh <repo> <slice> [--base REF] [--branch NAME] [--root DIR] [--link PATH]...
#   <repo>     the main checkout
#   <slice>    short slice name; the worktree is <root>/<slice>
#   --base     ref to branch from (default: the main checkout's HEAD)
#   --branch   branch name (default: slice/<slice>)
#   --root     parent folder for worktrees (default: <repo>/../<repo-name>-wt)
#   --link     path inside the main checkout to symlink into the worktree, repeatable
#              (for example node_modules or web/node_modules), so the slice reuses installed
#              dependencies instead of copying them
#
# Prints the worktree path, branch and base commit. Creates <worktree>/.scratch/ for briefs,
# logs and reports when git ignores that folder. Remove the slice afterwards with
# `git -C <repo> worktree remove --force <worktree>`: the symlinks go, their targets stay.
set -euo pipefail

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ $# -ge 2 ] || usage
repo=$(cd "$1" && git rev-parse --show-toplevel) || { echo "new-slice: $1 is not a git checkout" >&2; exit 2; }
slice=$2; shift 2
base=HEAD; branch="slice/$slice"; root="$(dirname "$repo")/$(basename "$repo")-wt"; links=()
while [ $# -gt 0 ]; do
  case $1 in
    --base) base=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --root) root=$2; shift 2 ;;
    --link) links+=("$2"); shift 2 ;;
    *) usage ;;
  esac
done

wt="$root/$slice"
[ -e "$wt" ] && { echo "new-slice: $wt already exists" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet "refs/heads/$branch" && { echo "new-slice: branch $branch already exists" >&2; exit 1; }
sha=$(git -C "$repo" rev-parse --verify "$base^{commit}")
mkdir -p "$root"
git -C "$repo" worktree add -q -b "$branch" "$wt" "$sha"

for path in "${links[@]+"${links[@]}"}"; do
  src="$repo/$path"
  if [ ! -e "$src" ]; then echo "new-slice: skip link $path (missing in $repo)" >&2; continue; fi
  if [ -e "$wt/$path" ]; then echo "new-slice: skip link $path (exists in the worktree)" >&2; continue; fi
  mkdir -p "$(dirname "$wt/$path")"
  ln -s "$src" "$wt/$path"
  git -C "$wt" check-ignore -q "$path" || echo "new-slice: warning: git does not ignore the link $path (a 'name/' pattern skips symlinks; use 'name'); keep it out of commits" >&2
done

if git -C "$wt" check-ignore -q .scratch/x; then mkdir -p "$wt/.scratch"; scratch="$wt/.scratch"; else scratch="(none: .scratch/ is not ignored here)"; fi
printf 'worktree %s\nbranch   %s\nbase     %s (%s)\nscratch  %s\n' "$wt" "$branch" "$(git -C "$repo" rev-parse --short "$sha")" "$base" "$scratch"
