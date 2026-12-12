# Sourced by script/update_libgit2 (sh) and script/ios_build_functions.sh
# (bash), so this file sticks to POSIX sh: no `local`, so its variables carry
# a _submodule_key_ prefix instead.

# submodule_state_key <submodule-path>
# Prints a fingerprint of a submodule checkout for a build cache key: the
# checked-out revision, a hash of the full diff of tracked files against it
# (staged or not, including deletions and mode changes), and the name and
# content hash of every untracked, unignored file. Any edit therefore changes
# the key, including a second edit to a file that is already modified, which
# a list of changed files (git status) would miss. The submodule's build/
# folder is left out. Nothing is written to the submodule's object database.
#
# Returns 1 if any part can't be computed, so callers rebuild instead of
# trusting a stale build. That includes an untracked file whose name git has
# to quote (one containing a newline, tab or double quote).
submodule_state_key() {
    _submodule_key_dir=$1

    git -C "$_submodule_key_dir" rev-parse HEAD || return 1

    _submodule_key_diff=$(mktemp) || return 1
    if git -C "$_submodule_key_dir" diff --binary --no-color --no-ext-diff \
        --no-textconv HEAD -- . ':(exclude)build' > "$_submodule_key_diff"
    then
        _submodule_key_hash=$(git hash-object "$_submodule_key_diff")
        _submodule_key_status=$?
    else
        _submodule_key_status=1
    fi
    rm -f "$_submodule_key_diff"
    [ "$_submodule_key_status" -eq 0 ] || return 1
    echo "diff=$_submodule_key_hash"

    _submodule_key_untracked=$(git -c core.quotePath=false -C "$_submodule_key_dir" \
        ls-files --others --exclude-standard -- . ':(exclude)build') || return 1
    if [ -n "$_submodule_key_untracked" ]; then
        printf '%s\n' "$_submodule_key_untracked"
        printf '%s\n' "$_submodule_key_untracked" |
            git -C "$_submodule_key_dir" hash-object --stdin-paths || return 1
    fi
}
