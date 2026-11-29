# bash completion for lpw.
#
# `make install` copies this to ~/.local/share/bash-completion/completions/lpw.
# Without bash-completion installed, source it from ~/.bashrc instead.

# Item names come from `lpw list`, which reads the name index and so needs no
# Touch ID.
_lpw_names()
{
    local cmd=$1 cur=$2
    local quoted="" name

    case $cur in
        \"*) quoted=1; cur=${cur#\"} ;;
        \'*) quoted=1; cur=${cur#\'} ;;
    esac

    # Names are matched here rather than with `compgen -W`, which expands its
    # word list and so would mangle a name holding a quote or a backslash, and
    # would run one holding `$(...)`.
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        case $name in
            "$cur"*) ;;
            *) continue ;;
        esac
        # A name may contain spaces. Escape them, unless the user has already
        # opened a quote, in which case the shell closes it around the match.
        if [ -n "$quoted" ]; then
            COMPREPLY+=( "$name" )
        else
            COMPREPLY+=( "$(printf '%q' "$name")" )
        fi
    done < <("$cmd" list 2>/dev/null)
}

_lpw()
{
    local cur command
    COMPREPLY=()

    # Bash breaks words on `:` and `=`, both of which are legal in an item
    # name. bash-completion's helper puts the whole word back together.
    if declare -F _get_comp_words_by_ref >/dev/null; then
        _get_comp_words_by_ref -n := cur
    else
        cur=${COMP_WORDS[COMP_CWORD]}
    fi
    command=${COMP_WORDS[1]}

    if [ "$COMP_CWORD" -eq 1 ]; then
        case $cur in
            -*)
                COMPREPLY=( $(compgen -W "--help --version" -- "$cur") )
                ;;
            *)
                COMPREPLY=( $(compgen -W "add read view del list export import
                    version help" -- "$cur") )
                ;;
        esac
        return
    fi

    case $command in
        read)
            case ${COMP_WORDS[COMP_CWORD-1]} in
                -s|--separator) return ;;
            esac
            case $cur in
                -*)
                    COMPREPLY=( $(compgen -W "-s --separator --" -- "$cur") )
                    ;;
                *)
                    _lpw_names "$1" "$cur"
                    declare -F __ltrim_colon_completions >/dev/null &&
                        __ltrim_colon_completions "$cur"
                    ;;
            esac
            ;;
        view|del)
            if [ "$COMP_CWORD" -eq 2 ]; then
                _lpw_names "$1" "$cur"
                declare -F __ltrim_colon_completions >/dev/null &&
                    __ltrim_colon_completions "$cur"
            fi
            ;;
        import)
            COMPREPLY=( $(compgen -W "-f --force" -- "$cur") )
            ;;
    esac
}

complete -F _lpw lpw
