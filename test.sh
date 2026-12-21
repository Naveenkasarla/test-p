- |
        #!/bin/bash
        set -euo pipefail
        set +x
        # 1) the exporter's own login script: yum-installs the PostgreSQL client and logs in with an IAM token.
        #    Its output can contain a token, so it goes to a root-only log, not to the SSM output.
        SCRIPT='{{ LoginScript }}'
        [ -r "$SCRIPT" ] || { echo "$SCRIPT not found on $(hostname)"; exit 1; }
        umask 077
        LOG=/tmp/aur-chaos-{{ TestId }}-login.log
        timeout 300 bash -x "$SCRIPT" </dev/null >"$LOG" 2>&1 || echo "login script exited $? (log $LOG), continuing"
        # 2) pgbench ships in postgresql-contrib, not in @postgresql:15/client
        command -v pgbench >/dev/null || yum install -y -q postgresql-contrib
        # 3) DB user = the one the login script uses. Look in its run trace first (variables already filled in),
        #    then in its text: --username X, psql -U X, or user=X
        find_user() {
          { grep -oE -e '--username[= ]+[^[:space:];|&)]+' "$1"
            grep -E 'psql' "$1" | grep -oE -e '[[:space:]]-U ?[^[:space:];|&)]+'
            grep -oiE -e '(^|[^[:alnum:]])(pg|db_?|rds_?)?user(name)?=[^[:space:];|&)]+' "$1"
          } 2>/dev/null | sed -E "s/^.*(--username[= ]+|-U ?|[uU][sS][eE][rR]([nN][aA][mM][eE])?=)//; s/[\"']//g" | grep -E '^[A-Za-z_][A-Za-z0-9_.@-]*$' | head -n 1 || true
        }
        DB_USER="$(find_user "$LOG")"
        [ -n "$DB_USER" ] || DB_USER="$(find_user "$SCRIPT")"
        [ -n "$DB_USER" ] || { echo "ERROR: could not find the DB user in $SCRIPT (looked for --username, psql -U and user=)"; exit 1; }
        echo "DB user from the login script: $DB_USER"
        # DB name = the last one the login script used while it ran, so a name it looks up on the fly
        # (database=$(...), then dbname=$database) is already filled in. Also reads --dbname X and psql -d X.
        find_db() {
          grep -oiE -e '(psql.*[[:space:]]-d ?|--dbname[= ]+|(^|[^[:alnum:]])(pg|rds_?)?(db_?name|database(_?name)?)=)[^[:space:];|&)]+' \
            | sed -E "s/[\"']//g; s/^psql.*[[:space:]]-d ?//; s/^--dbname[= ]+//; s/^.*=//" | grep -E '^[A-Za-z_][A-Za-z0-9_.-]*$' | tail -n 1 || true
        }
        DB_NAME="$(grep '^+' "$LOG" | find_db)" || true
        [ -n "$DB_NAME" ] || DB_NAME="$(find_db < "$SCRIPT")"
        [ -n "$DB_NAME" ] || { echo "ERROR: could not find the DB name: $SCRIPT did not set dbname when it ran (see $LOG on this host)"; exit 1; }
        echo "DB name from the login script: $DB_NAME"
        # 4) connect the same way: IAM token for that user on the cluster endpoint
        export PGHOST='{{ Resolve.Endpoint }}' PGPORT='{{ Resolve.Port }}' PGDATABASE="$DB_NAME" PGUSER="$DB_USER"
        export PGSSLMODE=require PGCONNECT_TIMEOUT=5 PGAPPNAME=aur-chaos-{{ TestId }}
        token() { aws rds generate-db-auth-token --region '{{ global:REGION }}' --hostname "$PGHOST" --port "$PGPORT" --username "$PGUSER"; }
        PGPASSWORD="$(token)" || { echo "ERROR: could not create an IAM token (is the AWS CLI installed?)"; exit 1; }
        export PGPASSWORD
        psql -tAc 'select 1' >/dev/null || { echo "ERROR: $PGUSER cannot connect to $PGHOST:$PGPORT/$PGDATABASE (psql's reason is in the error output)"; exit 1; }
        echo "$(date -u +%FT%TZ) connected as $PGUSER to $PGHOST/$PGDATABASE from $(hostname)"
        # 5) take every free connection (minus headroom) and burn CPU
        DUR='{{ LoadSeconds }}'
        read -r IS_SU MAXC ACTIVE < <(psql -tA -F' ' -c "select pg_has_role(current_user,'rds_superuser','member'),
            current_setting('max_connections'), (select count(*) from pg_stat_activity)")
        TARGET=$((MAXC - ACTIVE - {{ HeadroomConnections }}))
        echo "max_connections=$MAXC in use=$ACTIVE -> holding $TARGET, leaving {{ HeadroomConnections }} free"
        [ "$IS_SU" = "t" ] && echo "WARNING: $PGUSER is rds_superuser, so it can also take the reserved admin slots"
        [ "$TARGET" -ge 1 ] || { echo "no free connections to take, nothing to do"; exit 0; }
        WORK=$(mktemp -d)
        echo 'SELECT pg_sleep(5);' > "$WORK/hold.sql"
        printf '%s\n' '\set n 3000000' 'SELECT count(*) FROM generate_series(1, :n);' > "$WORK/cpu.sql"
        trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$WORK"; echo "$(date -u +%FT%TZ) load stopped"' EXIT
        trap 'exit 1' INT TERM   # a cancelled run still stops the load
        pgbench -n -c '{{ CpuClients }}' -j 4 -T "$DUR" -f "$WORK/cpu.sql" -P 30 > "$WORK/cpu.log" 2>&1 &
        left=$TARGET
        while [ "$left" -gt 0 ]; do
          b=$(( left < 25 ? left : 25 ))
          pgbench -n -c "$b" -j 1 -T "$DUR" -f "$WORK/hold.sql" >/dev/null 2>&1 &
          left=$((left - b)); sleep 0.2
        done
        echo "$(date -u +%FT%TZ) {{ CpuClients }} CPU clients + $TARGET held connections for ${DUR}s"
        sleep 20
        psql -tAc "select 'connections now: '||count(*) from pg_stat_activity" || echo "cannot connect now: DB is full"
        wait || true
        tail -n 3 "$WORK/cpu.log" || true
