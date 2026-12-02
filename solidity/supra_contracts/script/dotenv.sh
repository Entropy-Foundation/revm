# Sourced by the operator scripts in this directory's parent (submit_governance_action.sh,
# deploy_automation_registry.sh); not run on its own.
#
# load_dotenv <file> <name>...
#   Reads NAME=value lines from <file> and exports those whose NAME is one of the <name>s, the
#   variables the calling script documents. Any other name is ignored with a message, so a `.env`
#   cannot set a variable the script does not expect (PATH, a forge or cast setting, ...). A name
#   the environment already sets is skipped too, so a leftover `.env` cannot redirect an
#   explicitly configured run. The file is parsed, not sourced, so it cannot run commands: values
#   are taken literally, one pair of surrounding quotes is removed, and there is no shell
#   expansion. An optional leading `export` is accepted. Every other line (comments, blank lines,
#   anything not NAME=value) is ignored. The values are exported so the forge scripts, which are
#   separate processes, see them.
#
# Written for bash 3.2 (macOS's /bin/bash) as well as later versions.
function load_dotenv() {
    local file=$1 line name value
    shift
    if [ "$#" -eq 0 ]; then
        echo "load_dotenv: no variable names given for ${file}" >&2
        return 1
    fi
    # Space separated and padded, for a whole-word match below; names contain no spaces.
    local allowed=" $* "
    while IFS= read -r line || [ -n "${line}" ]; do
        [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        name=${BASH_REMATCH[2]}
        value=${BASH_REMATCH[3]}
        case "${allowed}" in
            *" ${name} "*) ;;
            *)
                echo "Ignoring ${name} in ${file}: not a variable this script reads" >&2
                continue
                ;;
        esac
        if [ -n "${!name+set}" ]; then
            echo "Using ${name} from the environment, not from ${file}"
            continue
        fi
        if [[ "${value}" =~ ^\"(.*)\"$ || "${value}" =~ ^\'(.*)\'$ ]]; then
            value=${BASH_REMATCH[1]}
        fi
        export "${name}=${value}"
    done < "${file}"
}
