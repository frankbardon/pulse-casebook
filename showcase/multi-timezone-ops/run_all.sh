#!/usr/bin/env bash
# Runs every step of the showcase with the Pulse CLI. Run from this directory.
#   PULSE=/tmp/pulse ./run_all.sh
# Responses land in ./out/ (one JSON envelope per step). Every leaf that takes --strict runs
# under it, and the script stops on the first non-zero exit: `pulse --json` exits 1 whenever its
# envelope carries an error, so the exit status is the check (no envelope parsing).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); PULSE=${PULSE:-$([ -x "$ROOT/bin/pulse" ] && echo "$ROOT/bin/pulse" || echo pulse)}   # `make pulse` builds bin/pulse
mkdir -p out

# Step 0 - generate the delivery cohort from its synth spec: each warehouse's local business hours,
# Sunday closures, the SYD outage and the BLR trend are planted in data/deliveries.synth.json.
"$PULSE" synth from-schema -s data/deliveries.synth.json -o deliveries.pulse --seed 20260202 \
  --json > out/00_synth_deliveries.json

# Step 7a - the overnight sorter feeds arrive as NAIVE local wall-clock times.
# Default policy (error) refuses the DST-affected rows and writes nothing: the import must exit 1.
refused() {  # refused OUTFILE CMD... : runs CMD, which must exit 1
  local out=$1 rc=0; shift
  "$@" > "$out" || rc=$?
  if [ "$rc" != 1 ]; then echo "FAILED: expected a refusal (exit 1), got exit $rc: $out"; exit 1; fi
  echo "ok  $(basename "$out" .json) (refused by design)"
}
refused out/13a_import_syd_default.json "$PULSE" import csv -i data/feeds/syd_night_sort.csv -o syd_night_sort.pulse \
  --schema schemas/night_sort.schema.json --source-tz Australia/Sydney --strict --json
refused out/14a_import_nyc_default.json "$PULSE" import csv -i data/feeds/nyc_night_sort.csv -o nyc_night_sort.pulse \
  --schema schemas/night_sort.schema.json --source-tz America/New_York --strict --json
# Explicit policies resolve them and report how many rows were affected.
for pol in earlier later; do
  "$PULSE" import csv -i data/feeds/syd_night_sort.csv -o syd_night_sort_$pol.pulse \
    --schema schemas/night_sort.schema.json --source-tz Australia/Sydney --dst-policy $pol --strict --json > out/13b_import_syd_$pol.json
  "$PULSE" import csv -i data/feeds/nyc_night_sort.csv -o nyc_night_sort_$pol.pulse \
    --schema schemas/night_sort.schema.json --source-tz America/New_York --dst-policy $pol --strict --json > out/14b_import_nyc_$pol.json
done
"$PULSE" export csv -i syd_night_sort_earlier.pulse -o out/syd_night_sort_earlier_local.csv --tz Australia/Sydney
"$PULSE" export csv -i syd_night_sort_later.pulse   -o out/syd_night_sort_later_local.csv   --tz Australia/Sydney

# Zone resolution check (no execution).
"$PULSE" api predict -r req/06_syd_daily_windows.json --json --strict > out/06_predict.json

for f in req/*.json; do
  name=$(basename "$f" .json)
  if jq -e 'has("requests")' "$f" > /dev/null; then
    cmd=("$PULSE" api compose -r "$f" --json --no-components)   # compose has no --strict
  else
    cmd=("$PULSE" api process -r "$f" --json --no-components --strict)
  fi
  # A non-zero exit means the envelope carries an error; print it and stop.
  if ! "${cmd[@]}" > "out/$name.json"; then
    echo "FAILED: $name"; jq '.errors' "out/$name.json"; exit 1
  fi
  echo "ok  $name"
done
