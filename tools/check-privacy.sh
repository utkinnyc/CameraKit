#!/bin/sh
# Run from this checkout before sharing a change. Never print email addresses.
set -eu
cd "$(dirname "$0")/.."

check_identity() {
    case "${1##*<}" in
        *@users.noreply.github.com"> "*) ;;
        *) echo "Check the $2 email. Use your GitHub noreply address for public commits." >&2; exit 1 ;;
    esac
}

check_identity "$(git var GIT_AUTHOR_IDENT)" author
check_identity "$(git var GIT_COMMITTER_IDENT)" committer

if [ -n "$(git ls-files --cached --ignored --exclude-from=.gitignore)" ]; then
    echo 'The index includes ignored files. Review git ls-files -ci --exclude-from=.gitignore.' >&2
    exit 1
fi

teamID='(DEVELOPMENT_TEAM|DevelopmentTeam)[[:space:]]*[:=][^[:alnum:]]*[A-Z0-9]{10}'
if git grep --cached -qE "$teamID" -- '*.pbxproj' '*.xcconfig' '*.yml'; then
    echo 'Remove the Apple team identifier from staged project settings.' >&2
    exit 1
else
    status=$?
    [ "$status" = 1 ] || exit "$status"
fi
echo 'Git identities and indexed project settings passed the preflight check.'
