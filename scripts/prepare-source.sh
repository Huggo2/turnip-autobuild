#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_TERMINAL_PROMPT=0
die() { printf 'prepare-source: %s\n' "$*" >&2; exit 1; }
[[ $# == 2 ]] || die 'usage: prepare-source.sh MESA_DIR MANIFEST_DIR'
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
mesa=$(realpath -m -- "$1")
out=$(realpath -m -- "$2")
[[ "$mesa/" != "$out/"* && "$out/" != "$mesa/"* ]] || die 'source and manifest directories must be separate'
for dir in "$mesa" "$out"; do
    [[ ! -e $dir || ( -d $dir && -z $(ls -A -- "$dir") ) ]] || die "not an empty directory: $dir"
done

url=https://gitlab.freedesktop.org/mesa/mesa
api=https://gitlab.freedesktop.org/api/v4/projects/mesa%2Fmesa
[[ -f $root/mrs.txt ]] || die 'expected mrs.txt'
[[ ! -L $root/patches && ( ! -e $root/patches || -d $root/patches ) ]] || die 'expected patches/ to be a directory if present'
declare -a mrs=()
declare -A seen=()
while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%#*}
    if [[ $line =~ ^[[:space:]]*$ ]]; then continue; fi
    [[ $line =~ ^[[:space:]]*!?([1-9][0-9]*)[[:space:]]*$ ]] || die "invalid line in mrs.txt: $line"
    n=${BASH_REMATCH[1]}
    [[ ! ${seen[$n]+yes} ]] || die "duplicate MR !$n"
    seen[$n]=1
    mrs+=("$n")
done < "$root/mrs.txt"

shopt -s nullglob dotglob
patches=("$root"/patches/*.patch)
for patch in "${patches[@]}"; do
    [[ -f $patch && ! -L $patch ]] || die "not a regular patch: $patch"
    [[ ${patch##*/} =~ ^[a-zA-Z0-9][a-zA-Z0-9._+\ -]*$ ]] || die "unsupported patch filename: ${patch##*/}"
done

stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir -p -- "$(dirname -- "$mesa")" "$out"
previous=${PREVIOUS_MESA_SHA:-}
[[ -z $previous || $previous =~ ^[0-9a-f]{40}$ ]] || die 'invalid PREVIOUS_MESA_SHA'
clone_options=(--depth=1)
if ((${#mrs[@]})) || [[ -n $previous ]]; then clone_options=(--filter=blob:none); fi
git clone --branch main --single-branch --no-tags "${clone_options[@]}" "$url.git" "$mesa"
g() { git -C "$mesa" "$@"; }
g config user.name 'Turnip autobuild'
g config user.email 'turnip-autobuild@localhost'
upstream=$(g rev-parse HEAD)
if [[ -n $previous ]]; then
    g cat-file -e "$previous^{commit}" 2>/dev/null && g merge-base --is-ancestor "$previous" "$upstream" ||
        die "previous release Mesa SHA $previous is not an ancestor of pinned main $upstream"
fi
GIT_COMMITTER_DATE=$(g show -s --format=%cI HEAD)
export GIT_COMMITTER_DATE GIT_AUTHOR_DATE="$GIT_COMMITTER_DATE"
printf '%s\n' "$upstream" > "$stage/mesa-sha.txt"
printf 'iid\tstatus\thead_sha\turl\ttitle\n' > "$stage/mrs.tsv"
printf 'filename\tsha256\tstatus\n' > "$stage/patches.tsv"

for n in "${mrs[@]}"; do
    link="$url/-/merge_requests/$n"
    printf 'Checking Mesa !%s: %s\n' "$n" "$link"
    curl -fsS --proto '=https' --retry 3 --connect-timeout 20 --max-time 120 \
        "$api/merge_requests/$n" > "$stage/mr.json"
    record=$(jq -er --arg n "$n" '
        def sha: type == "string" and test("^[0-9a-f]{40}$");
        select((.iid|tostring) == $n and .target_branch == "main")
        | select(.state == "opened" or .state == "merged")
        | select((.sha|sha) and .diff_refs.head_sha == .sha and (.diff_refs.base_sha|sha))
        | select(all([.merge_commit_sha, .squash_commit_sha][]; . == null or sha))
        | [.state, .sha, .diff_refs.base_sha, (.merge_commit_sha // "-"), (.squash_commit_sha // "-")] | @tsv
    ' "$stage/mr.json") || die "!$n: expected an open or merged main-targeted Mesa MR with complete diff refs"
    IFS=$'\t' read -r state head base merge squash <<< "$record"
    title=$(jq -er '.title | select(type == "string" and length > 0) | gsub("[[:cntrl:]]"; " ")' "$stage/mr.json") || die "!$n: missing MR title"
    if [[ $state == merged ]]; then
        status=
        for proof in "$merge" "$squash" "$head"; do
            if [[ $proof != - ]] && g merge-base --is-ancestor "$proof" "$upstream" 2>/dev/null; then
                status=merged-in-main
                break
            fi
        done
        [[ $status ]] || die "!$n is marked merged but no merge/squash/head SHA is in pinned main $upstream"
    else
        g fetch --no-tags --filter=blob:none origin "refs/merge-requests/$n/head"
        [[ $(g rev-parse FETCH_HEAD) == "$head" ]] || die "!$n changed during fetch; run again"
        g merge-base --is-ancestor "$base" "$upstream" || die "!$n base is not in pinned main; run again"
        g merge-base --is-ancestor "$base" "$head" || die "!$n head does not contain its reported base"
        if g merge-base --is-ancestor "$head" "$upstream"; then
            status=merged-in-main
        elif g merge-base --is-ancestor "$head" HEAD; then
            status=included-by-earlier-mr
        else
            g merge --no-ff --no-edit -m "Merge Mesa !$n ($head)" "$head" || die "!$n did not merge cleanly"
            status=merged-for-build
        fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$n" "$status" "$head" "$link" "$title" >> "$stage/mrs.tsv"
done

require_clean() {
    local changes
    changes=$(g status --porcelain) || die "could not check source status: $*"
    [[ -z $changes ]] || die "unexpected changes $*"
}

check_patch() {
    local direction=$1 rc
    shift
    if g apply --check --index "$@" -- "$diff" > "$stage/$direction.log" 2>&1; then
        return 0
    else
        rc=$?
    fi
    [[ $rc == 1 && -s $stage/$direction.log ]] || {
        cat "$stage/$direction.log" >&2
        die "patch check failed unexpectedly: $name"
    }
    if grep -Ev '^error: (patch failed: .+:[0-9]+|.+: (patch does not apply|does not exist in index|already exists in index|already exists in working directory|wrong type)|the patch applies to .+, which does not match the current contents\.|the patch applies to an empty .+ but it is not empty)$' "$stage/$direction.log" >&2; then
        die "patch check failed unexpectedly: $name"
    else
        [[ $? == 1 ]] || die "could not classify patch check: $name"
    fi
    return 1
}

for patch in "${patches[@]}"; do
    name=${patch##*/}
    printf 'Checking patches/%s\n' "$name"
    require_clean "before patch: $name"
    before=$(g rev-parse HEAD)
    first=$(head -n 1 -- "$patch")
    diff=$patch
    mail=false
    if [[ $first =~ ^From[[:space:]] || $first =~ ^(From|Date|Subject|Message-Id|Message-ID): ]]; then
        mail=true
        mkdir "$stage/mail"
        count=$(g mailsplit -b -o"$stage/mail" -- "$patch") || die "invalid mail patch: $name"
        [[ $count == 1 ]] || die "expected a single mail patch: $name"
        diff="$stage/mail.diff"
        g mailinfo "$stage/mail.message" "$diff" < "$stage/mail/0001" > "$stage/mail.info" || die "invalid mail patch: $name"
        rm -r -- "$stage/mail"
    fi
    g apply --numstat -- "$diff" > "$stage/numstat" && [[ -s $stage/numstat ]] || die "invalid or empty patch: $name"
    forward=false reverse=false
    if check_patch forward; then forward=true; fi
    if check_patch reverse --reverse; then reverse=true; fi
    if $forward && ! $reverse; then
        if $mail; then
            if ! g am --no-3way -- "$patch"; then
                g am --abort || die "failed to abort mail patch: $name"
                die "mail patch failed after successful check: $name"
            fi
        else
            if ! g apply --index -- "$patch" || ! g commit -m "Apply patches/$name"; then
                g reset --hard "$before"
                die "raw diff failed after successful check: $name"
            fi
        fi
        status=applied
    elif ! $forward && $reverse; then
        status=already-applied
    elif $forward && $reverse; then
        status=ambiguous-skipped
        printf 'Ambiguous patch (both checks passed): %s\n' "$name" >&2
    else
        status=conflict-skipped
        cat "$stage/forward.log" "$stage/reverse.log" >&2
    fi
    require_clean "after patch: $name"
    if [[ $status != applied ]]; then
        [[ $(g rev-parse HEAD) == "$before" ]] || die "unexpected commit after skipped patch: $name"
    fi
    printf '%s: %s\n' "$name" "$status"
    digest=$(sha256sum < "$patch")
    printf '%s\t%s\t%s\n' "$name" "${digest%% *}" "$status" >> "$stage/patches.tsv"
done

g rev-parse HEAD > "$stage/source-sha.txt"
g rev-parse 'HEAD^{tree}' > "$stage/source-tree.txt"
g rev-parse 'HEAD:src/freedreno' > "$stage/freedreno-tree.txt"
require_clean 'after source preparation'
cp -- "$stage/"{mesa-sha.txt,source-sha.txt,source-tree.txt,freedreno-tree.txt,mrs.tsv,patches.tsv} "$out/"
