#!/usr/bin/env bash
# oracle_drift.sh
# Deterministic Oracle pre/post capture and compare with optional FastAPI push
#
# Usage:
#   ./oracle_drift.sh capture <label>
#   ./oracle_drift.sh compare <pre_label> <post_label>
#
# Optional env vars:
#   SNAPSHOT_BASE=/var/tmp/oracle_drift
#   REPORT_EMAIL=dba-team@example.com
#   SMTP_FROM=oracle-drift@example.com
#   FASTAPI_URL=http://server:8000/api
#   API_TOKEN=token
#   SNAPSHOT_ID=change-123-pre
#   COMPARE_ID=change-123-compare

set -u

SNAPSHOT_BASE="${SNAPSHOT_BASE:-/var/tmp/oracle_drift}"
REPORT_EMAIL="${REPORT_EMAIL:-}"
SMTP_FROM="${SMTP_FROM:-oracle-drift@$(hostname 2>/dev/null || echo localhost)}"
FASTAPI_URL="${FASTAPI_URL:-}"
API_TOKEN="${API_TOKEN:-}"
SNAPSHOT_ID="${SNAPSHOT_ID:-}"
COMPARE_ID="${COMPARE_ID:-}"

HOSTNAME_SHORT="$(hostname 2>/dev/null | awk -F. '{print $1}')"
HOSTNAME_FULL="$(hostname 2>/dev/null || echo unknown)"
OS_NAME="$(uname -s 2>/dev/null || echo unknown)"
OS_REL="$(uname -r 2>/dev/null || echo unknown)"
NOW_ISO="$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || date)"

mkdir -p "$SNAPSHOT_BASE" 2>/dev/null

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date)] $*"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

have_cmd() {
  command -v "$1" >/dev/null 2>&1
}

safe_mkdir() {
  [ -d "$1" ] || mkdir -p "$1" || die "Cannot create directory $1"
}

json_escape() {
  sed \
    -e 's/\\/\\\\/g' \
    -e 's/"/\\"/g' \
    -e 's/	/\\t/g' \
    -e 's/
/\\r/g' \
    -e ':a;N;$!ba;s/
/\\n/g'
}

html_escape() {
  sed \
    -e 's/\&/\&amp;/g' \
    -e 's/</\&lt;/g' \
    -e 's/>/\&gt;/g'
}

write_fact() {
  echo "$2" >> "$1"
}

is_excluded_mount() {
  case "$1" in
    /|/boot|/boot/efi|/proc|/sys|/dev|/run|/tmp|/var/tmp) return 0 ;;
    /proc*|/sys*|/dev*|/run*|/tmp*|/var/tmp*) return 0 ;;
    */rootvg/*) return 0 ;;
    *) return 1 ;;
  esac
}

get_oratab_file() {
  if [ -r /etc/oratab ]; then
    echo /etc/oratab
    return
  fi
  if [ -r /var/opt/oracle/oratab ]; then
    echo /var/opt/oracle/oratab
    return
  fi
  echo ""
}

ORATAB_FILE="$(get_oratab_file)"

get_oratab_sids() {
  if [ -n "$ORATAB_FILE" ] && [ -r "$ORATAB_FILE" ]; then
    grep -v '^[[:space:]]*#' "$ORATAB_FILE" 2>/dev/null | \
      grep -v '^[[:space:]]*$' | \
      awk -F: 'NF >= 2 && $1 !~ /^\+/ {print $1}'
  fi
}

get_oracle_home_from_oratab() {
  sid="$1"
  if [ -n "$ORATAB_FILE" ] && [ -r "$ORATAB_FILE" ]; then
    awk -F: -v sid="$sid" '$1 == sid {print $2; exit}' "$ORATAB_FILE" 2>/dev/null
  fi
}

get_pmon_sids() {
  ps -ef 2>/dev/null | awk '
    /ora_pmon_/ && !/awk/ {
      line=$0
      sub(/^.*ora_pmon_/, "", line)
      split(line, a, /[[:space:]]+/)
      print a[1]
    }' | sort -u
}

run_sqlplus() {
  sid="$1"
  oracle_home="$2"
  sqlfile="$3"
  outfile="$4"

  if [ ! -x "$oracle_home/bin/sqlplus" ]; then
    echo "SQLPLUS_NOT_FOUND" > "$outfile"
    return 1
  fi

  ORACLE_SID="$sid"
  ORACLE_HOME="$oracle_home"
  PATH="$ORACLE_HOME/bin:$PATH"
  export ORACLE_SID ORACLE_HOME PATH

  "$oracle_home/bin/sqlplus" -s / as sysdba @"$sqlfile" > "$outfile" 2>&1
  return 0
}

collect_host_facts() {
  facts="$1"
  write_fact "$facts" "HOST|hostname=$HOSTNAME_FULL"
  write_fact "$facts" "HOST|os_name=$OS_NAME"
  write_fact "$facts" "HOST|os_release=$OS_REL"
  if [ -n "$ORATAB_FILE" ] && [ -r "$ORATAB_FILE" ]; then
    write_fact "$facts" "ORATAB|present=yes"
  else
    write_fact "$facts" "ORATAB|present=no"
  fi
}

collect_oratab_facts() {
  facts="$1"
  if [ -n "$ORATAB_FILE" ] && [ -r "$ORATAB_FILE" ]; then
    grep -v '^[[:space:]]*#' "$ORATAB_FILE" 2>/dev/null | \
      grep -v '^[[:space:]]*$' | \
      awk -F: 'NF >= 2 && $1 !~ /^\+/ {
        printf "ORATAB_ENTRY|sid=%s|home=%s|autostart=%s\n", $1, $2, $3
      }' | sort >> "$facts"
  fi
}

collect_pmon_facts() {
  facts="$1"
  get_pmon_sids | while read sid; do
    [ -n "$sid" ] && write_fact "$facts" "PMON|sid=$sid|running=yes"
  done
}

collect_listener_facts() {
  facts="$1"
  workdir="$2"
  tmp="$workdir/listener_status_raw.txt"
  tmp2="$workdir/listener_services_raw.txt"
  : > "$tmp"
  : > "$tmp2"

  if ! have_cmd lsnrctl; then
    write_fact "$facts" "LISTENER|lsnrctl_present=no"
    return
  fi

  write_fact "$facts" "LISTENER|lsnrctl_present=yes"
  lsnrctl status > "$tmp" 2>&1
  lsnrctl services > "$tmp2" 2>&1

  awk -F'"' '/Alias/ {print $2}' "$tmp" | sort -u | while read l; do
    [ -n "$l" ] && write_fact "$facts" "LISTENER_NAME|name=$l"
  done

  awk '
    /HOST=/ && /PORT=/ {
      line=$0
      host=""
      port=""
      if (match(line, /HOST=[^)]+/)) host=substr(line, RSTART+5, RLENGTH-5)
      if (match(line, /PORT=[^)]+/)) port=substr(line, RSTART+5, RLENGTH-5)
      if (host != "" && port != "") print host "|" port
    }' "$tmp" | sort -u | while IFS='|' read host port; do
      write_fact "$facts" "LISTENER_ENDPOINT|host=$host|port=$port|present=yes"
    done

  svc_count="$(awk '/Service "/ {c++} END {print c+0}' "$tmp2")"
  write_fact "$facts" "LISTENER_SERVICES|count=$svc_count"

  awk -F'"' '/Service "/ {print $2}' "$tmp2" | sort -u | while read svc; do
    [ -n "$svc" ] && write_fact "$facts" "LISTENER_SERVICE_NAME|service=$svc"
  done
}

collect_fs_facts() {
  facts="$1"
  workdir="$2"
  tmp="$workdir/df_raw.txt"
  : > "$tmp"
  df -P 2>/dev/null > "$tmp" || return
  awk 'NR > 1 {
    mp=$6
    if (mp != "") printf "%s\n", mp
  }' "$tmp" | sort -u | while read mp; do
    [ -z "$mp" ] && continue
    is_excluded_mount "$mp" && continue
    write_fact "$facts" "FS_MOUNT|mount=$mp|present=yes"
  done
}

collect_oem_facts() {
  facts="$1"
  if ps -ef 2>/dev/null | grep -E 'emagent|agentcore' | grep -v grep >/dev/null 2>&1; then
    write_fact "$facts" "OEM_AGENT|status=UP"
  else
    write_fact "$facts" "OEM_AGENT|status=DOWN_OR_NOT_PRESENT"
  fi
}

collect_oms_facts() {
  facts="$1"
  if ps -ef 2>/dev/null | grep -E 'oms|weblogic.NodeManager|emgc_oms' | grep -v grep >/dev/null 2>&1; then
    write_fact "$facts" "OMS|status=RUNNING"
  else
    write_fact "$facts" "OMS|status=NOT_PRESENT_OR_DOWN"
  fi
}

collect_delphix_facts() {
  facts="$1"
  if ps -ef 2>/dev/null | grep -Ei 'delphix|dxfs|vdb' | grep -v grep >/dev/null 2>&1; then
    write_fact "$facts" "DELPHIX|status=RUNNING"
  else
    write_fact "$facts" "DELPHIX|status=NOT_PRESENT_OR_DOWN"
  fi
}

collect_db_facts() {
  facts="$1"
  workdir="$2"
  sid_list="$workdir/sid_list.txt"
  : > "$sid_list"

  { get_oratab_sids; get_pmon_sids; } | sort -u | awk 'NF > 0' > "$sid_list"

  while read sid; do
    [ -z "$sid" ] && continue
    home="$(get_oracle_home_from_oratab "$sid")"
    if [ -z "$home" ]; then
      write_fact "$facts" "DB|sid=$sid|discoverable=no|reason=no_oracle_home"
      continue
    fi

    sqlfile="$workdir/sql_${sid}.sql"
    outfile="$workdir/sql_${sid}.out"

    cat > "$sqlfile" <<'EOSQL'
set pages 0 lines 500 trimspool on feedback off heading off verify off echo off termout off serveroutput off
whenever sqlerror continue
select 'DB|sid='||instance_name||'|instance_status='||status from v$instance;
select 'DB|sid='||instance_name||'|db_name='||name||'|db_unique_name='||db_unique_name||'|open_mode='||open_mode||'|database_role='||database_role||'|switchover_status='||switchover_status from v$database;
select 'DB|sid='||instance_name||'|protection_mode='||protection_mode||'|protection_level='||protection_level from v$database;
select 'DB|sid='||instance_name||'|cdb='||cdb from v$database;
select 'DG|sid='||instance_name||'|name='||name||'|value='||value from v$dataguard_stats where name in ('transport lag','apply lag','apply finish time');
select 'DG|sid='||(select instance_name from v$instance)||'|mrp_running=yes' from v$managed_standby where process like 'MRP%';
select 'DG|sid='||(select instance_name from v$instance)||'|managed_standby_rows='||count(*) from v$managed_standby;
select 'PDB|sid='||(select instance_name from v$instance)||'|name='||name||'|open_mode='||open_mode from v$pdbs;
EOSQL

    if run_sqlplus "$sid" "$home" "$sqlfile" "$outfile"; then
      awk '/^DB\|/ || /^DG\|/ || /^PDB\|/ {gsub(/[[:space:]]+$/, "", $0); print $0}' "$outfile" | sort >> "$facts"
      if ! grep '^DG|sid='"$sid"'|mrp_running=yes' "$facts" >/dev/null 2>&1; then
        if grep '^DB|sid='"$sid"'.*database_role=PHYSICAL STANDBY' "$facts" >/dev/null 2>&1; then
          write_fact "$facts" "DG|sid=$sid|mrp_running=no"
        fi
      fi
    else
      write_fact "$facts" "DB|sid=$sid|discoverable=no|reason=sqlplus_failed"
    fi
  done < "$sid_list"
}

facts_to_json() {
  facts="$1"
  json="$2"
  label="$3"
  snap_id="$4"
  {
    echo "{"
    echo "  \"snapshot_id\": \"$(printf '%s' "$snap_id" | json_escape)\","
    echo "  \"host\": \"$(printf '%s' "$HOSTNAME_FULL" | json_escape)\","
    echo "  \"label\": \"$(printf '%s' "$label" | json_escape)\","
    echo "  \"captured_at\": \"$(printf '%s' "$NOW_ISO" | json_escape)\","
    echo "  \"os_name\": \"$(printf '%s' "$OS_NAME" | json_escape)\","
    echo "  \"os_release\": \"$(printf '%s' "$OS_REL" | json_escape)\","
    echo "  \"facts\": ["
    first=1
    while IFS= read -r line; do
      esc="$(printf '%s' "$line" | json_escape)"
      if [ "$first" -eq 1 ]; then
        echo "    \"$esc\""
        first=0
      else
        echo "    ,\"$esc\""
      fi
    done < "$facts"
    echo "  ]"
    echo "}"
  } > "$json"
}

compare_facts() {
  f1="$1"
  f2="$2"
  out="$3"
  awk '
    FNR==NR {a[$0]=1; next}
    {b[$0]=1}
    END {
      for (k in a) {
        if (k in b) print "SAME|" k;
        else print "MISSING_IN_POST|" k;
      }
      for (k in b) {
        if (!(k in a)) print "NEW_IN_POST|" k;
      }
    }' "$f1" "$f2" | sort > "$out"
}

build_compare_json() {
  cmpfile="$1"
  json="$2"
  pre="$3"
  post="$4"
  cmp_id="$5"

  same="$(grep -c '^SAME|' "$cmpfile" 2>/dev/null || echo 0)"
  missing="$(grep -c '^MISSING_IN_POST|' "$cmpfile" 2>/dev/null || echo 0)"
  new="$(grep -c '^NEW_IN_POST|' "$cmpfile" 2>/dev/null || echo 0)"

  {
    echo "{"
    echo "  \"compare_id\": \"$(printf '%s' "$cmp_id" | json_escape)\","
    echo "  \"host\": \"$(printf '%s' "$HOSTNAME_FULL" | json_escape)\","
    echo "  \"pre_label\": \"$(printf '%s' "$pre" | json_escape)\","
    echo "  \"post_label\": \"$(printf '%s' "$post" | json_escape)\","
    echo "  \"summary\": {"
    echo "    \"same\": $same,"
    echo "    \"missing_in_post\": $missing,"
    echo "    \"new_in_post\": $new"
    echo "  },"
    echo "  \"results\": ["
    first=1
    while IFS= read -r line; do
      status="$(echo "$line" | awk -F'|' '{print $1}')"
      fact="$(echo "$line" | cut -d'|' -f2-)"
      [ -z "$fact" ] && continue
      if [ "$first" -eq 1 ]; then
        first=0
      else
        echo "    ,"
      fi
      echo "    {"
      echo "      \"status\": \"$(printf '%s' "$status" | json_escape)\","
      echo "      \"fact\": \"$(printf '%s' "$fact" | json_escape)\""
      echo -n "    }"
    done < "$cmpfile"
    echo
    echo "  ]"
    echo "}"
  } > "$json"
}

build_compare_html() {
  cmpfile="$1"
  html="$2"
  pre="$3"
  post="$4"
  {
    echo "<html><head><title>Oracle Drift Report</title>"
    echo "<style>body{font-family:Arial,sans-serif;font-size:13px;}table{border-collapse:collapse;width:100%;}th,td{border:1px solid #ccc;padding:6px;text-align:left;vertical-align:top;}.chg{color:#b22222;font-weight:bold;}pre{background:#f4f4f4;padding:10px;border:1px solid #ddd;white-space:pre-wrap;}</style></head><body>"
    echo "<h1>Oracle Drift Comparison</h1>"
    echo "<table>"
    echo "<tr><th>Host</th><td>$(printf '%s' "$HOSTNAME_FULL" | html_escape)</td></tr>"
    echo "<tr><th>Pre</th><td>$(printf '%s' "$pre" | html_escape)</td></tr>"
    echo "<tr><th>Post</th><td>$(printf '%s' "$post" | html_escape)</td></tr>"
    echo "</table>"
    echo "<h2>Changes only</h2><pre>"
    grep -E '^(MISSING_IN_POST|NEW_IN_POST)\|' "$cmpfile" | html_escape
    echo "</pre></body></html>"
  } > "$html"
}

send_email() {
  subject="$1"
  html="$2"
  [ -n "$REPORT_EMAIL" ] || return 0
  if have_cmd mailx; then
    mailx -a "Content-Type: text/html" -r "$SMTP_FROM" -s "$subject" "$REPORT_EMAIL" < "$html"
    return $?
  fi
  if have_cmd sendmail; then
    {
      echo "From: $SMTP_FROM"
      echo "To: $REPORT_EMAIL"
      echo "Subject: $subject"
      echo "MIME-Version: 1.0"
      echo "Content-Type: text/html"
      echo
      cat "$html"
    } | sendmail -t
    return $?
  fi
  return 0
}

post_json() {
  url="$1"
  file="$2"
  [ -n "$url" ] || return 0
  have_cmd curl || return 0
  if [ -n "$API_TOKEN" ]; then
    curl -sS -X POST -H "Content-Type: application/json" -H "Authorization: Bearer $API_TOKEN" --data @"$file" "$url" >/dev/null 2>&1 || true
  else
    curl -sS -X POST -H "Content-Type: application/json" --data @"$file" "$url" >/dev/null 2>&1 || true
  fi
}

capture_snapshot() {
  label="$1"
  [ -n "$label" ] || die "capture requires a label"
  outdir="${SNAPSHOT_BASE}/${HOSTNAME_SHORT}_${label}"
  safe_mkdir "$outdir"
  facts="$outdir/facts.txt"
  json="$outdir/snapshot.json"
  : > "$facts"

  current_snapshot_id="$SNAPSHOT_ID"
  if [ -z "$current_snapshot_id" ]; then
    current_snapshot_id="${HOSTNAME_SHORT}_${label}_$(date '+%Y%m%d%H%M%S' 2>/dev/null || echo now)"
  fi

  collect_host_facts "$facts"
  collect_oratab_facts "$facts"
  collect_pmon_facts "$facts"
  collect_listener_facts "$facts" "$outdir"
  collect_fs_facts "$facts" "$outdir"
  collect_oem_facts "$facts"
  collect_oms_facts "$facts"
  collect_delphix_facts "$facts"
  collect_db_facts "$facts" "$outdir"

  sort -u "$facts" -o "$facts"
  facts_to_json "$facts" "$json" "$label" "$current_snapshot_id"
  post_json "$FASTAPI_URL/snapshots" "$json"
  log "Capture complete: $outdir"
  echo "$outdir"
}

compare_snapshots() {
  pre="$1"
  post="$2"
  [ -n "$pre" ] || die "compare requires pre label"
  [ -n "$post" ] || die "compare requires post label"
  dir1="${SNAPSHOT_BASE}/${HOSTNAME_SHORT}_${pre}"
  dir2="${SNAPSHOT_BASE}/${HOSTNAME_SHORT}_${post}"
  [ -d "$dir1" ] || die "Missing snapshot dir $dir1"
  [ -d "$dir2" ] || die "Missing snapshot dir $dir2"

  cmpdir="${SNAPSHOT_BASE}/${HOSTNAME_SHORT}_compare_${pre}_vs_${post}"
  safe_mkdir "$cmpdir"
  cmpfile="$cmpdir/compare.txt"
  cmpjson="$cmpdir/compare.json"
  cmphtml="$cmpdir/compare.html"

  current_compare_id="$COMPARE_ID"
  if [ -z "$current_compare_id" ]; then
    current_compare_id="${HOSTNAME_SHORT}_${pre}_vs_${post}_$(date '+%Y%m%d%H%M%S' 2>/dev/null || echo now)"
  fi

  compare_facts "$dir1/facts.txt" "$dir2/facts.txt" "$cmpfile"
  build_compare_json "$cmpfile" "$cmpjson" "$pre" "$post" "$current_compare_id"
  build_compare_html "$cmpfile" "$cmphtml" "$pre" "$post"
  send_email "[Oracle Drift] ${HOSTNAME_SHORT} ${pre} vs ${post}" "$cmphtml" || true
  post_json "$FASTAPI_URL/compares" "$cmpjson"
  log "Compare complete: $cmpdir"
  echo "$cmpdir"
}

usage() {
  cat <<EOU
Usage:
  $0 capture <label>
  $0 compare <pre_label> <post_label>
EOU
  exit 1
}

main() {
  cmd="${1:-}"
  case "$cmd" in
    capture)
      [ $# -eq 2 ] || usage
      capture_snapshot "$2"
      ;;
    compare)
      [ $# -eq 3 ] || usage
      compare_snapshots "$2" "$3"
      ;;
    *)
      usage
      ;;
  esac
}

main "$@"
