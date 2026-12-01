#!/usr/bin/env bash
# Builds the dependency report for the PHP application in the current directory:
#   - when the PHP and Laravel versions it runs on lose security support, using the dates
#     published on endoflife.date;
#   - known security advisories and abandoned packages in composer.lock, from `composer audit`.
#
# Inputs (environment): WARN_DAYS, TITLE, TEST_RUN_URL (optional), COMPOSER_AUTH (optional).
# Writes the report to the job summary, and `level` and `report` to GITHUB_OUTPUT.
set -euo pipefail

summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
output="${GITHUB_OUTPUT:-/dev/null}"
today=$(date -u +%F)

# An empty COMPOSER_AUTH is not valid JSON, and Composer refuses to run with it.
if [[ -z "${COMPOSER_AUTH:-}" ]]; then
    unset COMPOSER_AUTH
fi

if ! [[ "${WARN_DAYS:-}" =~ ^[0-9]+$ ]]; then
    echo "::error::warn-days must be a whole number of days, got '${WARN_DAYS:-}'"
    exit 1
fi

for file in composer.json composer.lock; do
    if [[ ! -f "$file" ]]; then
        echo "::error::$file not found in $(pwd): this check needs an application with a committed composer.lock"
        exit 1
    fi
done

level=info
raise() {
    # Keeps the most severe level seen: alert > warning > info.
    if [[ "$1" == alert || ( "$1" == warning && "$level" == info ) ]]; then
        level=$1
    fi
}

days_until() {
    echo $(( ( $(date -u -d "$1" +%s) - $(date -u -d "$today" +%s) ) / 86400 ))
}

lines=()

# --- Security support ---------------------------------------------------------

check_support() {
    local name=$1 product=$2 cycle=$3 running=$4
    local release security_end days

    # A cycle endoflife.date does not list must not stop the rest of the report.
    if ! release=$(curl -fsS --retry 3 "https://endoflife.date/api/${product}/${cycle}.json"); then
        raise warning
        lines+=("⚠️ *${name} ${running}*: no support data on endoflife.date for cycle ${cycle}, check it by hand.")
        return
    fi
    security_end=$(jq -r '.eol' <<< "$release")

    # endoflife.date uses `false` for "no end date announced yet" and `true` for
    # "out of support, date unknown".
    if [[ "$security_end" == "false" ]]; then
        lines+=("✅ *${name} ${running}*: supported, no end date announced yet.")
    elif [[ "$security_end" == "true" ]]; then
        raise alert
        lines+=("🚨 *${name} ${running}*: out of security support.")
    else
        days=$(days_until "$security_end")
        if (( days < 0 )); then
            raise alert
            lines+=("🚨 *${name} ${running}*: security support ended on ${security_end}, $(( -days )) days ago.")
        elif (( days <= WARN_DAYS )); then
            raise warning
            lines+=("⚠️ *${name} ${running}*: security support ends on ${security_end}, in ${days} days.")
        else
            lines+=("✅ *${name} ${running}*: security support until ${security_end} (${days} days).")
        fi
    fi
}

# The lowest PHP version allowed is the one we run: "^8.4" -> "8.4", ">=8.2 <8.5" -> "8.2",
# ">=8.4 || ^7.4" -> "7.4". An upper bound is always above a lower one, so the lowest
# X.Y anywhere in the constraint is the floor.
php_cycle=$(jq -r '.require.php // ""' composer.json | grep -oE '[0-9]+\.[0-9]+' | sort -V | head -n1 || true)
if [[ -n "$php_cycle" ]]; then
    check_support "PHP" php "$php_cycle" "$php_cycle"
else
    raise warning
    lines+=("⚠️ *PHP*: composer.json has no \`require.php\` constraint, so the PHP version could not be checked.")
fi

# "v13.42.0" -> "13": Laravel support is per major version since 6.
# endoflife.date lists 5.x by minor ("5.8"), so keep the minor there.
laravel_version=$(jq -r '.packages[] | select(.name == "laravel/framework") | .version' composer.lock)
if [[ -n "$laravel_version" ]]; then
    if [[ "$laravel_version" =~ ^v?5\. ]]; then
        laravel_cycle=$(sed -E 's/^v?([0-9]+\.[0-9]+).*/\1/' <<< "$laravel_version")
    else
        laravel_cycle=$(sed -E 's/^v?([0-9]+).*/\1/' <<< "$laravel_version")
    fi
    check_support "Laravel" laravel "$laravel_cycle" "${laravel_version#v}"
fi

# --- composer audit -----------------------------------------------------------

# --locked reads composer.lock only, so nothing is installed. Advisories come from
# Packagist and any Composer-type repository in composer.json (VCS ones are not queried).
# It exits non-zero when it finds something, so judge it by its JSON instead.
audit_err=$(mktemp)
locked_packages=$(jq '(.packages // []) + (.["packages-dev"] // []) | length' composer.lock)
if (( locked_packages == 0 )); then
    # Composer refuses to audit a lock file with no packages; there is nothing to audit.
    audit='{"advisories": []}'
else
    audit=$(composer audit --locked --format=json --no-interaction 2> "$audit_err" || true)
fi
if ! jq -e '.advisories' <<< "$audit" > /dev/null 2>&1; then
    cat "$audit_err" >&2
    echo "::error::composer audit did not return a report"
    exit 1
fi

# A repository the audit could not reach (with `audit.ignore-unreachable`) was not checked.
unreachable=$(jq -r '(.["unreachable-repositories"] // []) | join(", ")' <<< "$audit")
if [[ -n "$unreachable" ]]; then
    raise warning
    lines+=("⚠️ *composer audit* is incomplete: could not reach ${unreachable}.")
fi

# `advisories` is an empty list, not an object, when there are none.
advisories=$(jq '[.advisories | if type == "object" then .[][] else .[] end] | length' <<< "$audit")
ignored=$(jq '[(.["ignored-advisories"] // {}) | if type == "object" then .[][] else .[] end] | length' <<< "$audit")
if (( advisories == 0 && ignored == 0 )); then
    lines+=("✅ *composer audit*: no known security advisories.")
elif (( advisories == 0 )); then
    lines+=("✅ *composer audit*: no security advisories other than the ignored ones below.")
else
    # Dev-only advisories never ship to production, so they only need planning.
    prod_advisories=$(jq --slurpfile lock composer.lock '
        ($lock[0].packages | map(.name)) as $prod
        | [.advisories | to_entries[] | select(.key as $name | $prod | index($name)) | .value[]] | length
        ' <<< "$audit")
    if (( prod_advisories > 0 )); then
        raise alert
        lines+=("🚨 *composer audit*: ${advisories} security advisories, ${prod_advisories} in production packages:")
    else
        raise warning
        lines+=("⚠️ *composer audit*: ${advisories} security advisories, all in dev-only packages:")
    fi
    # One line per package: installed version, whether it only ships in dev,
    # and a link per advisory (its CVE when there is one).
    while IFS= read -r package_line; do
        lines+=("    • ${package_line}")
    done < <(jq -r --slurpfile lock composer.lock '
        ($lock[0].packages | map({(.name): .version}) | add // {}) as $prod
        | ($lock[0]["packages-dev"] // [] | map({(.name): .version}) | add // {}) as $dev
        | .advisories | to_entries[]
        | .key as $name
        | "`\($name)` \($prod[$name] // $dev[$name] // "?")"
          + (if $prod[$name] then "" else " (dev only)" end)
          + ": "
          + ([.value[] | "<\(.link // "https://packagist.org/packages/\($name)/advisories")|\(.cve // .advisoryId)>"] | join(", "))
        ' <<< "$audit")
fi

# Advisories ignored in composer.json are accepted risk: they don't raise the level,
# but stay visible on every run so the decision gets revisited.
if (( ignored > 0 )); then
    lines+=("ℹ️ *Ignored advisories* (accepted in composer.json): ${ignored}")
    while IFS= read -r package_line; do
        lines+=("    • ${package_line}")
    done < <(jq -r '(.["ignored-advisories"] // {}) | to_entries[]
        | "`\(.key)`: "
          + ([.value[] | "<\(.link // "https://packagist.org/packages/\(.packageName)/advisories")|\(.cve // .advisoryId)>"
              + (if .ignoreReason then " (\(.ignoreReason))" else "" end)] | join(", "))
        ' <<< "$audit")
fi

abandoned=$(jq -r '(.abandoned // {}) | to_entries[]
    | "`\(.key)`" + (if .value then " (use `\(.value)`)" else "" end)' <<< "$audit" | paste -sd ',' - | sed 's/,/, /g')
if [[ -n "$abandoned" ]]; then
    raise warning
    lines+=("⚠️ *Abandoned packages*: ${abandoned}.")
fi

# --- Report -------------------------------------------------------------------

case "$level" in
    info)    headline="ℹ️ ${TITLE}: nothing needs action." ;;
    warning) headline="⚠️ ${TITLE}: something needs planning." ;;
    alert)   headline="🚨 ${TITLE}: something needs action." ;;
esac

if [[ -n "${TEST_RUN_URL:-}" ]]; then
    headline="${headline} 🧪 Test run from <${TEST_RUN_URL}|this pull request>, not a scheduled report."
fi

run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-local}/actions/runs/${GITHUB_RUN_ID:-0}"
report=$(printf '%s\n' \
    "*${GITHUB_REPOSITORY:-$(basename "$(pwd)")}* ${headline}" \
    "${lines[@]}" \
    "Warning window: ${WARN_DAYS} days. Support dates from <https://endoflife.date|endoflife.date>. <${run_url}|View the run>")

printf '%s\n' "$report" >> "$summary"

delimiter="EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
{
    echo "level=${level}"
    echo "report<<${delimiter}"
    printf '%s\n' "$report"
    echo "${delimiter}"
} >> "$output"
