#!/usr/bin/env bash
# Functional check for yunbao_portable on one PostgreSQL major version (used by GitHub Actions and locally).
# Installs the extension three ways (plain install_plain.sql, filesystem CREATE EXTENSION, pg_tle) and runs:
#   1) Python/NumPy differential oracle (tests/oracle_yunbao.py, 69 cases)
#   2) All 21 end-to-end scenarios (tests/scenarios/S01..S21)
# Functional check only (no timing/benchmarks).
set -euo pipefail
EXPECT=69
EXPECT_SCEN=21
: "${PG:?set PG to the PostgreSQL major version}"
PG=$PG
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT=${1:-ci-results}
mkdir -p "$OUT"
BIN=/usr/lib/postgresql/$PG/bin
EXTDIR=$("$BIN/pg_config" --sharedir)/extension
PORT=${PGPORT:-55432}
WORK=${WORKDIR:-$(mktemp -d)}
mkdir -p "$WORK"
DATA="$WORK/pgdata_$PG"
RUNUSER=$(id -un)
SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"

cleanup() { "$BIN/pg_ctl" -D "$DATA" stop -m fast >/dev/null 2>&1 || true; }
trap cleanup EXIT

"$BIN/initdb" -D "$DATA" -E UTF8 --locale=C.UTF-8 --auth=trust > "$OUT/initdb.log" 2>&1
"$BIN/pg_ctl" -D "$DATA" -l "$OUT/postgres.log" -w \
  -o "-p $PORT -k $WORK -c listen_addresses='' -c shared_preload_libraries=pg_tle" start >/dev/null
PSQL="$BIN/psql -X -q -h $WORK -p $PORT"
$PSQL -d postgres -Atc "SELECT version()"
$PSQL -d postgres -Atc "SELECT 1 FROM pg_roles WHERE rolname = '$RUNUSER'" | grep -q 1 || \
  $PSQL -d postgres -c "CREATE ROLE "$RUNUSER" SUPERUSER LOGIN"

$SUDO cp "$ROOT/yunbao_portable.control" "$ROOT"/yunbao_portable--*.sql "$EXTDIR/"

fail=0
printf "pg	mode	install	oracle_cases	oracle_pass	scenarios_pass	result
" > "$OUT/ci_summary.tsv"
for m in plain fs tle; do
  db="ci_$m"
  $PSQL -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db" > /dev/null
  L="$OUT/install_$m.log"
  irc=0
  case $m in
    plain)
      $PSQL -d $db -v ON_ERROR_STOP=1 -f "$ROOT/install_plain.sql" > "$L" 2>&1 || irc=$?
      ;;
    fs)
      $PSQL -d $db -v ON_ERROR_STOP=1 -c "CREATE SCHEMA yunbao_portable" \
        -c "CREATE EXTENSION yunbao_portable SCHEMA yunbao_portable" > "$L" 2>&1 || irc=$?
      ;;
    tle)
      $SUDO mv "$EXTDIR/yunbao_portable.control" "$WORK/yunbao_portable.control.saved"
      { $PSQL -d $db -v ON_ERROR_STOP=1 -c "CREATE EXTENSION pg_tle" \
          -f "$ROOT/pgtle_install_yunbao_portable.sql" -c "CREATE SCHEMA yunbao_portable" \
          -c "CREATE EXTENSION yunbao_portable SCHEMA yunbao_portable"; } > "$L" 2>&1 || irc=$?
      $SUDO mv "$WORK/yunbao_portable.control.saved" "$EXTDIR/yunbao_portable.control"
      ;;
  esac

  tag="yunbao_${m}"
  python3 "$ROOT/tests/oracle_yunbao.py" --psql "$BIN/psql" --host "$WORK" --port "$PORT" --db "$db" \
    --rust-schema none --port-schema yunbao_portable --outdir "$OUT" --tag "$tag" > "$OUT/oracle_$tag.log" 2>&1 || true
  read -r c p <<< "$(awk -F'	' '$1=="TOTAL"{print $2,$4}' "$OUT/oracle_${tag}_summary.tsv")"
  f=$(awk -F'	' 'NR>1 && $1=="py_vs_portable"' "$OUT/oracle_${tag}_failures.tsv" | wc -l)

  sdb="ci_scen_$m"
  $PSQL -d postgres -c "DROP DATABASE IF EXISTS $sdb" -c "CREATE DATABASE $sdb" > /dev/null
  sirc=0
  case $m in
    plain)
      sed 's/yunbao_portable/yunbao/g' "$ROOT/install_plain.sql" | $PSQL -d $sdb -v ON_ERROR_STOP=1 > "$OUT/scen_install_$m.log" 2>&1 || sirc=$?
      ;;
    fs)
      $PSQL -d $sdb -v ON_ERROR_STOP=1 -c "CREATE SCHEMA yunbao" \
        -c "CREATE EXTENSION yunbao_portable SCHEMA yunbao" > "$OUT/scen_install_$m.log" 2>&1 || sirc=$?
      ;;
    tle)
      $SUDO mv "$EXTDIR/yunbao_portable.control" "$WORK/yunbao_portable.control.saved"
      { $PSQL -d $sdb -v ON_ERROR_STOP=1 -c "CREATE EXTENSION pg_tle" \
          -f "$ROOT/pgtle_install_yunbao_portable.sql" -c "CREATE SCHEMA yunbao" \
          -c "CREATE EXTENSION yunbao_portable SCHEMA yunbao"; } > "$OUT/scen_install_$m.log" 2>&1 || sirc=$?
      $SUDO mv "$WORK/yunbao_portable.control.saved" "$EXTDIR/yunbao_portable.control"
      ;;
  esac
  spass=0
  if [ "$sirc" -eq 0 ]; then
    for sf in "$ROOT"/tests/scenarios/S*.sql; do
      if $PSQL -d $sdb -v ON_ERROR_STOP=1 -f "$sf" >> "$OUT/scen_$m.log" 2>&1; then
        spass=$((spass + 1))
      else
        echo "SCENARIO FAIL ($PG $m): $(basename "$sf")" >> "$OUT/scen_$m.log"
      fi
    done
  fi

  inst=ok; [ "$irc" -eq 0 ] || inst="FAIL(rc=$irc)"
  res=PASS
  if [ "$irc" -ne 0 ] || [ "$c" != "$EXPECT" ] || [ "$p" != "$EXPECT" ] || [ "$f" -ne 0 ] || [ "$spass" != "$EXPECT_SCEN" ]; then
    res=FAIL; fail=1
  fi
  printf "%s	%s	%s	%s	%s	%s/%s	%s
" "$PG" "$m" "$inst" "$c" "$p" "$spass" "$EXPECT_SCEN" "$res" >> "$OUT/ci_summary.tsv"
  echo "PG $PG mode $m: install=$inst oracle=$p/$c failures=$f scenarios=$spass/$EXPECT_SCEN -> $res"
done
cat "$OUT/ci_summary.tsv"
exit $fail
