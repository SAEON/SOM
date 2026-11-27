#!/usr/bin/env bash
set -euo pipefail

cd /opt/saeon-observations-monitor-v2
compose() { docker compose -p saeon-observations-monitor-v2 "$@"; }
db() { docker exec -i loggernet-db psql -X -U postgres -d loggernet -v ON_ERROR_STOP=1 "$@"; }
fail() { printf '%s\n' "$*" >&2; exit 1; }

target=${1:?Pass the verified GitHub release commit SHA}
[[ "$target" =~ ^[0-9a-f]{40}$ ]] || fail 'Expected a full commit SHA.'
git fetch origin refs/heads/release/analytics-date-range
[[ $(git rev-parse FETCH_HEAD) == "$target" ]] || fail 'GitHub release commit differs from the requested SHA.'
previous=$(git rev-parse HEAD)
[[ $(git rev-parse "$target~2") == "$previous" ]] || fail 'Production is not on the release base. No deployment performed.'
[[ -z $(git status --porcelain --untracked-files=no) ]] || fail 'Production has tracked local changes. No deployment performed.'
changed=$(git diff --name-only "$previous" "$target")
[[ "$changed" == $'api/loggernet.js\nscripts/deploy-analytics-report.sh\nweb/src/pages/Analytics.css\nweb/src/pages/Analytics.js' ]] || fail 'Unexpected release files.'

compose config --quiet
db_id=$(docker inspect --format '{{.Id}}' loggernet-db)
api_image=$(docker inspect --format '{{.Image}}' loggernet-api)
web_image=$(docker inspect --format '{{.Image}}' loggernet-web)
api_tag=$(docker inspect --format '{{.Config.Image}}' loggernet-api)
web_tag=$(docker inspect --format '{{.Config.Image}}' loggernet-web)
stamp=$(date -u +%Y%m%d%H%M%S)
docker image tag "$api_image" "som-api-rollback:$stamp"
docker image tag "$web_image" "som-web-rollback:$stamp"

banner_changed=false
checkout_changed=false
restart_attempted=false
deployed=false
banner_message='SOM deployment in progress'
previous_banner=$(db -Atc 'SELECT row_to_json(s) FROM public.site_status s WHERE id = 1')
[[ -n "$previous_banner" ]] || fail 'The existing site banner could not be read.'

cleanup() {
  local result=$?
  trap - EXIT
  set +e
  if ! $deployed && $checkout_changed; then
    if $restart_attempted; then
      if docker image tag "$api_image" "$api_tag" && docker image tag "$web_image" "$web_tag"; then
        compose up -d --no-build --no-deps --force-recreate api web || result=1
      else
        result=1
      fi
    fi
    git reset --keep "$previous" || result=1
  fi
  if $banner_changed; then
    db -q -v saved="$previous_banner" -v marker="$banner_marker" -v banner_message="$banner_message" <<'SQL' || result=1
UPDATE public.site_status AS live
SET status = saved.status, is_active = saved.is_active, message = saved.message,
    details = saved.details, updated_by = saved.updated_by, updated_at = saved.updated_at
FROM jsonb_populate_record(NULL::public.site_status, :'saved'::jsonb) AS saved
WHERE live.id = 1 AND live.updated_at = :'marker'::timestamptz
  AND live.message = :'banner_message';
SQL
  fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

banner_marker=$(db -qAt -v message="$banner_message" -v saved="$previous_banner" <<'SQL'
UPDATE public.site_status AS s
SET status = 'maintenance', is_active = true, message = :'message',
    details = 'Analytics reporting is being updated. Brief interruptions are possible.',
    updated_by = 'SOM deployment', updated_at = clock_timestamp()
WHERE id = 1 AND to_jsonb(s) = :'saved'::jsonb
RETURNING updated_at;
SQL
)
[[ -n "$banner_marker" ]] || fail 'The banner changed during preflight. No deployment performed.'
banner_changed=true
curl -fsS --max-time 10 http://localhost:3080/api/public/site-status | grep -F "$banner_message" >/dev/null

git merge --ff-only "$target"
checkout_changed=true
compose build api web
restart_attempted=true
compose up -d --no-build --no-deps --force-recreate api web

report_url='http://localhost:3080/api/analytics/report?range=custom&startDate=2026-10-01&endDate=2026-11-27'
status=000
for attempt in $(seq 1 30); do
  status=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "$report_url") || status=000
  [[ "$status" != 401 ]] || break
  sleep 2
done
[[ "$status" == 401 ]] || fail "Report route returned $status before sign-in."
[[ $(docker inspect --format '{{.Id}}' loggernet-db) == "$db_id" ]] || fail 'PostgreSQL container changed.'
curl -fsS --max-time 10 http://localhost:3080/ >/dev/null
curl -fsS --max-time 10 http://localhost:3080/api/public/site-status | grep -F "$banner_message" >/dev/null

printf '\nProduction report SQL for 1 October through 27 November 2026\n'
{
  printf 'BEGIN READ ONLY;\nPREPARE som_report(date, date) AS\n'
  sed -n '/^      WITH accounts AS ($/,/^      FROM accounts CROSS JOIN download_totals CROSS JOIN frequency$/p' api/loggernet.js
  printf ";\nEXECUTE som_report('2026-10-01', '2026-11-27');\nROLLBACK;\n"
} | db
deployed=true
printf '\nAnalytics release %s is running. The previous banner will now be restored.\n' "$target"
