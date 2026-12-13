# Sourced by script/update_libgit2 (sh) and script/ios_build_functions.sh
# (bash), so this file sticks to POSIX sh: no `local`, so its variables carry
# a _submodule_key_ prefix instead.

# submodule_state_key <submodule-path>
# Prints a fingerprint of a submodule checkout for a build cache key: the
# checked-out revision, a hash of the full diff of tracked files against it
# (staged or not, including deletions and mode changes), and the name,
# content hash and executable bit of every untracked, unignored file. Any
# edit therefore changes the key, including a second edit to a file that is
# already modified, which a list of changed files (git status) would miss.
# The submodule's build/ folder is left out. Nothing is written to the
# submodule's object database.
#
# Both compare the bytes on disk, which are what the compiler reads. The
# diff reads in-tree attributes from the empty tree, ignores the global
# attributes file and runs with core.autocrlf off, so .gitattributes
# (libgit2's `* text=auto`, say) can't normalize a CRLF change away or run a
# filter; and it runs with core.fileMode on, so a mode change shows even
# where the checkout turned it off. A git without --attr-source makes the
# key fail, so callers rebuild.
#
# Returns 1 if any part can't be computed, so callers rebuild instead of
# trusting a stale build. That includes an untracked file whose name git has
# to quote (one containing a newline, tab or double quote).
submodule_state_key() {
    _submodule_key_dir=$1

    git -C "$_submodule_key_dir" rev-parse HEAD || return 1

    _submodule_key_diff=$(mktemp) || return 1
    _submodule_key_empty_tree=$(git -C "$_submodule_key_dir" hash-object -t tree /dev/null) || {
        rm -f "$_submodule_key_diff"
        return 1
    }
    if git -C "$_submodule_key_dir" -c core.autocrlf=false -c core.fileMode=true \
        -c core.attributesFile=/dev/null \
        --attr-source="$_submodule_key_empty_tree" diff --binary --no-color \
        --no-ext-diff --no-textconv HEAD -- . ':(exclude)build' > "$_submodule_key_diff"
    then
        _submodule_key_hash=$(git hash-object --no-filters "$_submodule_key_diff")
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
        printf '%s\n' "$_submodule_key_untracked" |
            while IFS= read -r _submodule_key_path; do
                # printf, not echo: sh's echo may expand backslashes.
                if [ -x "$_submodule_key_dir/$_submodule_key_path" ]; then
                    printf 'x %s\n' "$_submodule_key_path"
                else
                    printf -- '- %s\n' "$_submodule_key_path"
                fi
            done
        printf '%s\n' "$_submodule_key_untracked" |
            git -C "$_submodule_key_dir" hash-object --no-filters --stdin-paths || return 1
    fi
}
