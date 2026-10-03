#!/usr/bin/env bash
set -euo pipefail

help() {
  cat <<'HELP'
Fount local development

Usage: ./scripts/dev.sh [up|setup|start|help] [options]

  up       Set up dependencies, database and assets, then start Phoenix (default).
  setup    Set up development only; leave the server stopped.
  start    Compile and start the prepared development server in this terminal.
  help     Show this help. Also: -h, --help.

Options:
  --sdk-path PATH      System One SDK package directory containing mix.exs.
                       Optional override; defaults to system_one_sdk from Hex.
  --database-url URL   PostgreSQL URL. Overrides discovery and FOUNT_DATABASE_URL.
  --port PORT         Preferred HTTP port (default: 4000); skips occupied ports.
  --semantic-assessment MODE  codex (default) or disabled. Codex requires local login;
                       import assessment is checked by default and can be unchecked.

Examples:
  ./scripts/dev.sh setup
  ./scripts/dev.sh start
  ./scripts/dev.sh up --port 4050
  ./scripts/dev.sh setup --sdk-path /path/to/system_one_sdk/packages/system_one_sdk

Run from any directory using this script's path. Requires Elixir/Mix, npm, Python 3,
and a running PostgreSQL server. Setup creates the database if missing and
applies Core -> Run -> host migrations; it never drops or resets a database.
Explicit database URLs are verified without fallback. Otherwise, the launcher
tries PGHOST/PGPORT/PGUSER/PGPASSWORD, then discovers local PostgreSQL sockets
and cluster ports (including 5432 and 5433). It uses existing authentication,
never changes database roles/passwords, and rejects ambiguous server choices.
This launcher uses development mode, real System One analysis and Codex assessment.
Set SYSTEM_ONE_API_KEY and run codex login first. SYSTEM_ONE_MODEL defaults to
jev-latest. For an offline demo:
  FOUNT_OBSERVE_MODE=sandbox ./scripts/dev.sh --semantic-assessment disabled
Saved import assessment preferences are respected.
Settings apply only to this script and its children, not your calling shell.
The server stays in the foreground; press Ctrl+C to stop it.
HELP
}

fail() { printf 'Error: %s\nRun %s --help for usage.\n' "$1" "$0" >&2; exit 2; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
action=up
if (($#)) && [[ $1 != -* ]]; then action=$1; shift; fi
sdk_path=${FOUNT_SYSTEM_ONE_SDK_PATH:-}
database_url=${FOUNT_DATABASE_URL:-}
port=${PORT:-4000}
semantic_mode=${FOUNT_SEMANTIC_ASSESSMENT_MODE:-codex}
while (($#)); do
  case $1 in
    -h|--help) help; exit 0 ;;
    --sdk-path|--database-url|--port|--semantic-assessment)
      option=$1
      (($# >= 2)) && [[ -n $2 ]] || fail "$option needs a value"
      case $option in
        --sdk-path) sdk_path=$2 ;;
        --database-url) database_url=$2 ;;
        --port) port=$2 ;;
        --semantic-assessment) semantic_mode=$2 ;;
      esac
      shift 2 ;;
    *) fail "Unknown option: $1" ;;
  esac
done
case $action in help) help; exit 0 ;; setup|start|up) ;; *) fail "Unknown command: $action" ;; esac
case $semantic_mode in disabled|codex) ;; *) fail 'Semantic assessment must be disabled or codex' ;; esac
[[ $port =~ ^[0-9]{1,5}$ ]] || fail 'Port must be a number between 1 and 65535'
((10#$port >= 1 && 10#$port <= 65535)) || fail 'Port must be between 1 and 65535'
if [[ -n $sdk_path ]]; then
  [[ -f $sdk_path/mix.exs ]] || fail 'SDK package not found. Use --sdk-path PATH to select the directory containing mix.exs.'
  sdk_path=$(cd -- "$sdk_path" && pwd -P)
fi
command -v mix >/dev/null || fail 'Elixir/Mix is missing from PATH. Install the project toolchain first.'
command -v python3 >/dev/null || fail 'Python 3 is required to find an available HTTP port.'
if [[ $action != start ]]; then
  command -v npm >/dev/null || fail 'npm is missing from PATH. Install Node.js/npm for development setup.'
fi

# Process-local build/runtime inputs. Never source this script into your shell.
export MIX_ENV=dev FOUNT_OBSERVE_MODE=${FOUNT_OBSERVE_MODE:-system_one}
export SYSTEM_ONE_MODEL=${SYSTEM_ONE_MODEL:-jev-latest}
export FOUNT_SEMANTIC_ASSESSMENT_MODE="$semantic_mode"
if [[ $semantic_mode == codex ]]; then
  [[ $FOUNT_OBSERVE_MODE == system_one ]] || fail 'Codex assessment requires FOUNT_OBSERVE_MODE=system_one. Use --semantic-assessment disabled for Sandbox.'
fi
if [[ $FOUNT_OBSERVE_MODE == system_one && ${FOUNT_SYSTEM_ONE_ENDPOINT_KIND:-typesafe} == typesafe ]]; then
  [[ -n ${SYSTEM_ONE_API_KEY:-} ]] || fail 'Set SYSTEM_ONE_API_KEY for real System One analysis; credentials are never printed.'
fi
select_port() {
  local selected
  selected=$(python3 "$root/scripts/dev_port.py" "$port") || fail 'Could not select an available HTTP port.'
  if [[ $selected != "$port" ]]; then
    printf 'Port %s is occupied; using %s.\n' "$port" "$selected"
  fi
  port=$selected
  export PORT="$port"
}
select_port
if [[ $semantic_mode == codex ]]; then
  codex_cli=${CODEX_PATH:-codex}
  "$codex_cli" login status >/dev/null 2>&1 || fail 'Codex is unavailable or not logged in. Run codex login first.'
  export FOUNT_CODEX_AUTH_ASSERTED=true
fi
export PORT="$port"
if [[ -n $database_url ]]; then export FOUNT_DATABASE_URL="$database_url"; else unset FOUNT_DATABASE_URL; fi
if [[ -n $sdk_path ]]; then
  export FOUNT_SYSTEM_ONE_SDK_PATH="$sdk_path"
else
  unset FOUNT_SYSTEM_ONE_SDK_PATH
fi
unset FOUNT_PACKAGE_BUILD
app="$root/apps/fount_web"
cd -- "$app"
run() {
  local label=$1
  shift
  printf '\n%s\n' "$label"
  local result=0
  "$@" || result=$?
  if ((result)); then
    printf '\n%s failed (exit %s). Server was not started.\n' "$label" "$result" >&2
    if [[ $label == *database* ]]; then
      printf 'Check that PostgreSQL is running and use --database-url if its local connection differs.\n' >&2
    fi
    exit "$result"
  fi
}
printf 'Fount development | SDK: %s | port: %s | analysis: %s\n' "${sdk_path:-Hex system_one_sdk ~> 0.6.0}" "$port" "$FOUNT_OBSERVE_MODE"
printf 'Semantic import assessment: %s (checked by default when available; saved preferences apply).\n' "$semantic_mode"
if [[ $semantic_mode == disabled ]]; then
  printf 'To enable Cast assessment: %s start --semantic-assessment codex\n' "$0"
fi
if [[ $action != start ]]; then
  run 'Fetching Elixir dependencies' mix deps.get
fi
# A private temporary file keeps credentials out of command output and arguments.
connection_file=$(umask 077; mktemp)
trap 'rm -f -- "$connection_file"' EXIT
run 'Checking PostgreSQL connection' mix run --no-start "$root/scripts/dev_database.exs" "$connection_file"
export FOUNT_DATABASE_URL="$(cat -- "$connection_file")"
rm -f -- "$connection_file"
trap - EXIT
if [[ $action != start ]]; then
  run 'Creating development database if missing' mix ecto.create -r Fount.Repo
  run 'Migrating development database (Core -> Run -> host)' mix fount_web.migrate
  (cd -- "$root/packages/fount_workshop" && run 'Installing PDF renderer dependencies' npm ci)
  run 'Installing asset builder' mix assets.setup
  run 'Building browser assets' mix assets.build
fi
if [[ $action == setup ]]; then
  printf '\nSetup complete. Start Phoenix with: %s start\n' "$0"
  exit 0
fi
run 'Checking development compilation (run setup if dependencies are missing)' mix compile
# Setup can take time; check again in case another server acquired the port.
select_port
printf '\nOpen http://127.0.0.1:%s/login\n' "$port"
if [[ ${FOUNT_OWNER_TOKEN:-fount-demo-owner-token} == fount-demo-owner-token ]]; then
  printf '\n============================================================\n'
  printf '  LOGIN TOKEN — copy the line below into the login page\n\n'
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    printf '\033[1mfount-demo-owner-token\033[0m\n'
  else
    printf 'fount-demo-owner-token\n'
  fi
  printf '\n============================================================\n\n'
else
  printf 'Login with your configured owner token.\n'
fi
printf 'Phoenix runs in this terminal. Ctrl+C stops it.\n\n'
exec mix phx.server
