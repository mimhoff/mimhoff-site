#!/bin/bash

# mimhoff.com deployment script
# Builds the Astro profile site and the games, then rsyncs each build to Dreamhost.
#
# Usage: ./deploy.sh [--dry-run] [--skip-tests] [site] [wordlock] [duck] [mystery] [chang]
#   No targets = deploy site, wordlock and duck (test builds like mystery and chang only when named).
#   --dry-run  build and test as normal, but only show what rsync would change.
#   --skip-tests  build and deploy games without running their tests.
#
# Chain 4 and shared-game-components are still live on the server but have no local
# source any more; this script leaves them untouched.

set -euo pipefail

# Configuration
SERVER="pdx1-shared-a1-35.dreamhost.com"
USERNAME="mimhoff"
REMOTE_ROOT="mimhoff.com"
REMOTE_WORDLOCK="mimhoff.com/wordlock"
REMOTE_DUCKTTT="mimhoff.com/duck-tictactoe"
REMOTE_MYSTERY="mimhoff.com/mystery-machine"
REMOTE_CHANG="mimhoff.com/chang-and-me"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASTRO_DIR="${SCRIPT_DIR}/astro-site"
GAMES_DIR="$(cd "${SCRIPT_DIR}/../../games" && pwd)"

GREEN='\033[0;32m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m'

# The shared server is often overloaded and slow to log in (or drops the login), so open
# one SSH connection up front and have every rsync reuse it. Keepalives stop a dead
# connection from hanging forever.
SSH_CONTROL="${TMPDIR:-/tmp}/mimhoff-deploy-$$"
SSH_CMD="ssh -o ControlPath=${SSH_CONTROL} -o ControlMaster=auto -o ConnectTimeout=60 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
RSYNC_OPTS=(-avz --delete --chmod=D755,F644 -e "$SSH_CMD")
DRY_RUN=false
SKIP_TESTS=false
TARGETS=()
for arg in "$@"; do
    case "$arg" in
        --dry-run|-n) RSYNC_OPTS+=(--dry-run); DRY_RUN=true ;;
        --skip-tests) SKIP_TESTS=true ;;
        site|wordlock|duck|mystery|chang) TARGETS+=("$arg") ;;
        *) echo -e "${RED}Unknown argument: $arg${NC}"; echo "Usage: $0 [--dry-run] [--skip-tests] [site] [wordlock] [duck] [mystery] [chang]"; exit 1 ;;
    esac
done
[ ${#TARGETS[@]} -eq 0 ] && TARGETS=(site wordlock duck)

# Close the shared connection.
disconnect() { $SSH_CMD -O exit "${USERNAME}@${SERVER}" 2>/dev/null || true; }

# Open the shared connection, retrying because the server sometimes closes it mid-login.
connect() {
    for attempt in 1 2 3 4 5; do
        $SSH_CMD -o ControlPersist=yes -fN "${USERNAME}@${SERVER}" && return 0
        echo -e "${RED}Couldn't connect to ${SERVER} (attempt ${attempt}), retrying...${NC}"
        sleep 5
    done
    echo -e "${RED}✗ Couldn't connect to ${SERVER}; it may be overloaded. Try again later.${NC}"
    exit 1
}
trap disconnect EXIT

# rsync, retrying if the connection drops (safe: rsync only sends what's still different).
push() {
    for attempt in 1 2 3; do
        rsync "${RSYNC_OPTS[@]}" "$@" && return 0
        echo -e "${RED}rsync failed (attempt ${attempt}), reconnecting...${NC}"
        disconnect
        sleep 5
        connect
    done
    echo -e "${RED}✗ rsync kept failing; nothing more was uploaded${NC}"
    exit 1
}

wants() { [[ " ${TARGETS[*]} " == *" $1 "* ]]; }

# A game's files for the domain root (its site-root/ folder, e.g. .well-known/assetlinks.json for
# Android App Links). Uploaded without --delete: other files there (the host's certificate
# challenges, other games' files) stay. Files still holding a REPLACE_WITH placeholder are skipped.
deploy_root_files() {
    local name="$1" dir="$2/site-root"
    [ -d "$dir" ] || return 0
    local skip=(--exclude README.md)
    while IFS= read -r f; do
        echo -e "${RED}${name}: ${f#"$dir"/} still has a placeholder, not uploading it${NC}"
        skip+=(--exclude "${f#"$dir"/}")
    done < <(grep -rl --exclude README.md 'REPLACE_WITH' "$dir" || true)
    echo -e "${GREEN}Uploading ${name}'s root files...${NC}"
    local opts=()
    for o in "${RSYNC_OPTS[@]}"; do [ "$o" = "--delete" ] || opts+=("$o"); done
    rsync "${opts[@]}" "${skip[@]}" "$dir/" "${USERNAME}@${SERVER}:${REMOTE_ROOT}/"
}

# Android only trusts assetlinks.json served as JSON, with a 200 and no redirect.
check_assetlinks() {
    local url="https://mimhoff.com/.well-known/assetlinks.json" body status
    body=$(curl -sS --max-time 20 -w '\n%{http_code}' "$url" || true)
    status="${body##*$'\n'}"
    if [ "$status" = "200" ] && printf '%s' "${body%$'\n'*}" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then
        echo -e "${GREEN}✓ ${url} is served as valid JSON${NC}"
    else
        echo -e "${RED}✗ ${url}: HTTP ${status:-none} or not valid JSON; App Links won't verify${NC}"
    fi
}
done_msg() { if $DRY_RUN; then echo "$1 dry run complete (nothing uploaded)"; else echo "$1 deployed"; fi; }

# Test and build a Vite game, then rsync its dist/ (not the source) to the server.
# --delete removes files left over from older versions (e.g. WordLock v2's js/ and words.js).
deploy_game() {
    local name="$1" dir="$2" remote="$3"
    echo -e "${GREEN}Deploying ${name}...${NC}"
    cd "$dir"
    # Reinstall when the lockfile has changed since the last install (a missing package
    # otherwise builds with a warning and ships broken, as noto-emoji once did).
    if [ ! -f node_modules/.package-lock.json ] || [ package-lock.json -nt node_modules/.package-lock.json ]; then
        npm ci
    fi
    if $SKIP_TESTS; then echo -e "${RED}Skipping ${name} tests${NC}"; else npm test; fi
    npm run build
    if [ ! -f dist/index.html ]; then
        echo -e "${RED}✗ ${name}: dist/ is missing index.html, not deploying${NC}"
        exit 1
    fi
    push dist/ "${USERNAME}@${SERVER}:${remote}/"
    echo -e "${GREEN}✓ $(done_msg "$name")${NC}"
    echo ""
}

echo -e "${BLUE}================================${NC}"
echo -e "${BLUE}mimhoff.com deployment: ${TARGETS[*]}${NC}"
$DRY_RUN && echo -e "${BLUE}(dry run: nothing will be uploaded)${NC}"
echo -e "${BLUE}================================${NC}"
echo ""

echo -e "${BLUE}Connecting to ${SERVER}...${NC}"
connect
echo ""

if wants site; then
    echo -e "${GREEN}Building and deploying profile site...${NC}"
    cd "$ASTRO_DIR"
    npm run build
    # Game subdirectories, Dreamhost's .dh-diag link and .well-known/ (games' root files, the host's
    # certificate challenges) are excluded so --delete doesn't remove them
    push \
        --exclude 'wordlock/' \
        --exclude 'duck-tictactoe/' \
        --exclude 'mystery-machine/' \
        --exclude 'chang-and-me/' \
        --exclude 'chain-4/' \
        --exclude 'shared-game-components/' \
        --exclude '.dh-diag' \
        --exclude '.well-known/' \
        "${ASTRO_DIR}/dist/" "${USERNAME}@${SERVER}:${REMOTE_ROOT}/"
    echo -e "${GREEN}✓ $(done_msg "Profile site")${NC}"
    echo ""
fi

if wants wordlock; then
    deploy_game "WordLock" "${GAMES_DIR}/wordlock" "$REMOTE_WORDLOCK"
    deploy_root_files "WordLock" "${GAMES_DIR}/wordlock"
    $DRY_RUN || [ ! -f "${GAMES_DIR}/wordlock/site-root/.well-known/assetlinks.json" ] ||
        grep -q REPLACE_WITH "${GAMES_DIR}/wordlock/site-root/.well-known/assetlinks.json" || check_assetlinks
    echo ""
fi
wants duck && deploy_game "Duck Tic-Tac-Toe" "${GAMES_DIR}/duck-tictactoe" "$REMOTE_DUCKTTT"
wants mystery && deploy_game "Mystery Machine" "${GAMES_DIR}/mystery-machine" "$REMOTE_MYSTERY"
wants chang && deploy_game "Chang & Me" "${GAMES_DIR}/chang-and-me" "$REMOTE_CHANG"

echo -e "${BLUE}================================${NC}"
if $DRY_RUN; then
    echo -e "${GREEN}Dry run complete. Nothing was uploaded.${NC}"
    echo -e "${BLUE}================================${NC}"
    exit 0
fi
echo -e "${GREEN}Deployment complete!${NC}"
echo -e "${BLUE}================================${NC}"
echo ""
echo "Live at:"
wants site && echo "  https://mimhoff.com"
wants wordlock && echo "  https://mimhoff.com/wordlock"
wants duck && echo "  https://mimhoff.com/duck-tictactoe"
wants mystery && echo "  https://mimhoff.com/mystery-machine"
wants chang && echo "  https://mimhoff.com/chang-and-me"
exit 0
