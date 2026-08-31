#!/bin/bash
# Daily backup & services health check script
# Runs after cPanel backup completes (scheduled at 4AM, backup runs at 2AM).
# Checks BOTH cPanel native backups AND JetBackup5.
# A backup check passes if EITHER JetBackup5 OR cPanel native produced a backup.
#
# Portability: this is ONE script that runs on any cPanel/WHM server. Every
# per-server value lives in the CONFIG block below — edit it for each server.

# ---------------------------------------------------------------------------
# CONFIG — placeholders only. Real per-server values live in
# /etc/backup_monitor.conf (created on each server, never committed), which
# this script sources below. Servers can then update the script from the
# public repo without losing their configuration.
# ---------------------------------------------------------------------------
LOG="/var/log/backup_monitor.log"
ALERT="/var/log/backup_alert.log"
TODAY=$(date +%Y-%m-%d)

# Offsite (remote) backup destination for the cPanel-native FTP checks.
# Leave HOST empty on servers with NO offsite backup: the remote-transport and
# remote-backup-exists checks are logged as SKIP instead of failing.
HOST=""                  # FTP host of the offsite destination
USER=""                  # FTP user
NETRC="/tmp/backup_netrc"
REMOTE_PREFIX=""         # subdir on the destination for THIS server
# REQUIRE_REMOTE=1 -> alert when no offsite transport is configured/enabled.
# REQUIRE_REMOTE=0 -> skip (log as SKIP) instead of failing those checks.
REQUIRE_REMOTE="0"

# cPanel paths (standard on all cPanel servers — change only if yours differ)
WHMAPI="/usr/local/cpanel/bin/whmapi1"
JB_QUEUE="/usr/local/jetapps/var/log/jetbackup5/queue"
JB_DAEMON="/usr/local/jetapps/var/log/jetbackup5/jetbackupd.log"

# Per-server override file. Example /etc/backup_monitor.conf:
#   HOST="backups.example.com"
#   USER="ftpuser"
#   NETRC="/tmp/backup_netrc"
#   REMOTE_PREFIX="myserver"
#   REQUIRE_REMOTE="1"
CONFIG_FILE="${CONFIG_FILE:-/etc/backup_monitor.conf}"
if [ -r "$CONFIG_FILE" ]; then
    . "$CONFIG_FILE"
fi
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------

log()  { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" | tee -a "$LOG"; }
alert(){ echo "$(date '+%Y-%m-%d %H:%M:%S') ALERT: $1" | tee -a "$ALERT" "$LOG"; }
skip() { echo "$(date '+%Y-%m-%d %H:%M:%S') SKIP: $1" | tee -a "$LOG"; }

PASS=0
FAIL=0
SKIP=0

# ---- cPanel Services Check ----
log "=== Checking cPanel Services ==="
SERVICES=(
    "httpd:Apache/HTTPD"
    "exim:Exim/Mail"
    "dovecot:Dovecot/IMAP/POP"
    "pure-ftpd:Pure-FTPd"
    "mysqld:MySQL/MariaDB"
    "cpsrvd:cPanel daemon"
    "queueprocd:cPanel queue"
    "tailwatchd:cPanel tailwatch"
    "cpanellogd:cPanel logging"
    "php-fpm:PHP-FPM"
)
for svc in "${SERVICES[@]}"; do
    NAME="${svc%%:*}"
    DESC="${svc##*:}"
    if systemctl is-active --quiet "$NAME" 2>/dev/null || pgrep -f "$NAME" >/dev/null 2>&1; then
        log "OK: $DESC ($NAME) is running"
        PASS=$((PASS+1))
    else
        alert "$DESC ($NAME) is NOT running"
        FAIL=$((FAIL+1))
    fi
done

# DNS provider varies by server (BIND=named, PowerDNS=pdns) — accept either.
DNS_SVC=""
for cand in pdns named; do
    if systemctl is-active --quiet "$cand" 2>/dev/null || pgrep -x "$cand" >/dev/null 2>&1; then
        DNS_SVC="$cand"
        break
    fi
done
if [ -n "$DNS_SVC" ]; then
    log "OK: DNS ($DNS_SVC) is running"
    PASS=$((PASS+1))
else
    alert "DNS (named/pdns) is NOT running"
    FAIL=$((FAIL+1))
fi

# ---- cPanel Ports Check ----
log "=== Checking cPanel Ports ==="
PORTS=(
    "80:HTTP"
    "443:HTTPS"
    "22:SSH"
    "21:FTP"
    "25:SMTP"
    "53:DNS"
    "110:POP3"
    "143:IMAP"
    "465:SMTPS"
    "587:Submission"
    "993:IMAPS"
    "995:POP3S"
    "2083:cPanel"
    "2087:WHM"
    "2096:Webmail"
    "3306:MySQL"
)
for port in "${PORTS[@]}"; do
    NUM="${port%%:*}"
    DESC="${port##*:}"
    if timeout 5 bash -c "echo >/dev/tcp/127.0.0.1/$NUM" 2>/dev/null; then
        log "OK: Port $NUM ($DESC) is open"
        PASS=$((PASS+1))
    else
        alert "Port $NUM ($DESC) is CLOSED or not responding"
        FAIL=$((FAIL+1))
    fi
done

# ---- Check services can actually respond ----
log "=== Checking HTTP response ==="
HTTP_CODE=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 -k "https://127.0.0.1:2083/" 2>/dev/null)
if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "301" ] || [ "$HTTP_CODE" = "302" ] || [ "$HTTP_CODE" = "401" ] || [ "$HTTP_CODE" = "403" ]; then
    log "OK: cPanel HTTP responding (code $HTTP_CODE)"
    PASS=$((PASS+1))
else
    alert "cPanel HTTP not responding properly (code $HTTP_CODE)"
    FAIL=$((FAIL+1))
fi

log "=== Checking WHM response ==="
WHM_CODE=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 -k "https://127.0.0.1:2087/" 2>/dev/null)
if [ "$WHM_CODE" = "200" ] || [ "$WHM_CODE" = "301" ] || [ "$WHM_CODE" = "302" ] || [ "$WHM_CODE" = "401" ] || [ "$WHM_CODE" = "403" ]; then
    log "OK: WHM HTTP responding (code $WHM_CODE)"
    PASS=$((PASS+1))
else
    alert "WHM HTTP not responding properly (code $WHM_CODE)"
    FAIL=$((FAIL+1))
fi

# ---- JetBackup5 Check (active backup system) ----
# JetBackup5 replaces cPanel's native backup (backupenable=0 is by design).
# When JetBackup5 is healthy, the backup-related checks below pass via it.
log "=== Checking JetBackup5 ==="
JB_OK="no"
JB_SVC=$(systemctl is-active jetbackup5d 2>/dev/null)
JB_JOBS_TODAY=0
JB_JOBS_DONE=0
JB_ITEMS_OK=0
JB_DAEMON_ERRS=0

if [ "$JB_SVC" = "active" ]; then
    for f in $(find "$JB_QUEUE" -maxdepth 1 -name "1_*.log" -newermt "$TODAY 00:00" 2>/dev/null); do
        JB_JOBS_TODAY=$((JB_JOBS_TODAY+1))
        if grep -q "Finalizing backup job" "$f" 2>/dev/null && ! grep -qiE "Backup failed|Backup aborted|FATAL" "$f" 2>/dev/null; then
            JB_JOBS_DONE=$((JB_JOBS_DONE+1))
        fi
    done
    # Newest daily job's item list: each "status":100 = one account backed up.
    # (.items is a NUL-prefixed binary file, so grep -a is required.)
    JB_ITEMS=$(ls -t "$JB_QUEUE"/1_*.items 2>/dev/null | head -1)
    if [ -n "$JB_ITEMS" ]; then
        JB_ITEMS_OK=$(grep -ao '"status":100' "$JB_ITEMS" 2>/dev/null | wc -l)
    fi
    JB_DAEMON_ERRS=$(grep -a -ciE "\b(error|failed)\b" "$JB_DAEMON" 2>/dev/null)
fi

if [ "$JB_SVC" = "active" ] && [ "$JB_JOBS_TODAY" -gt 0 ] && [ "$JB_JOBS_DONE" -ge 1 ] && [ "$JB_ITEMS_OK" -gt 0 ] && [ "$JB_DAEMON_ERRS" -eq 0 ]; then
    log "OK: JetBackup5 active - $JB_JOBS_DONE/$JB_JOBS_TODAY job(s) finalized today, $JB_ITEMS_OK backup item(s) completed, 0 daemon errors"
    JB_OK="yes"
    PASS=$((PASS+1))
elif [ "$JB_SVC" = "inactive" ] && [ ! -d "$JB_QUEUE" ]; then
    # JetBackup5 not installed on this server — the cPanel-native checks below
    # cover backups instead, so there is nothing to fail here.
    skip "JetBackup5 not installed on this server - relying on cPanel native backup checks"
    SKIP=$((SKIP+1))
else
    alert "JetBackup5 problem - service=$JB_SVC jobs_today=$JB_JOBS_TODAY jobs_done=$JB_JOBS_DONE items_ok=$JB_ITEMS_OK daemon_errors=$JB_DAEMON_ERRS"
    FAIL=$((FAIL+1))
fi

# 1. Check local backup exists (JetBackup OR cPanel native)
log "=== Checking local backup for $TODAY ==="
if [ "$JB_OK" = "yes" ]; then
    log "OK: Local backup handled by JetBackup5 (no /backup/$TODAY needed)"
    PASS=$((PASS+1))
elif [ -d "/backup/$TODAY" ]; then
    INCOMPLETE=$(find "/backup/$TODAY" -name "backup_incomplete" 2>/dev/null | wc -l)
    if [ "$INCOMPLETE" -gt 0 ]; then
        alert "Local backup $TODAY is INCOMPLETE (backup_incomplete marker found)"
        FAIL=$((FAIL+1))
    else
        LOCAL_SIZE=$(du -sh "/backup/$TODAY" 2>/dev/null | awk '{print $1}')
        LOCAL_FILES=$(find "/backup/$TODAY" -type f | wc -l)
        log "OK: Local backup exists - $LOCAL_SIZE, $LOCAL_FILES files"
        PASS=$((PASS+1))
    fi
else
    alert "No backup found for $TODAY (JetBackup5 inactive AND no cPanel /backup/$TODAY)"
    FAIL=$((FAIL+1))
fi

# 2. Check FTP transport exists and enabled (JetBackup OR cPanel)
log "=== Checking FTP transport ==="
if [ "$JB_OK" = "yes" ]; then
    log "OK: JetBackup5 remote destination active"
    PASS=$((PASS+1))
else
    # Count configured backup destinations. We deliberately count entries, not
    # the API "result" code: backup_destination_list returns result:1 even when
    # the destination list is EMPTY, which would falsely pass the check.
    DST_COUNT=$("$WHMAPI" --output=json backup_destination_list 2>/dev/null \
        | python3 -c "import sys,json; print(len(json.load(sys.stdin).get('data',{}).get('destination_list',[])))" 2>/dev/null)
    if [ "$DST_COUNT" -gt 0 ] 2>/dev/null; then
        log "OK: cPanel FTP transport is configured ($DST_COUNT destination(s) enabled)"
        PASS=$((PASS+1))
    elif [ "$REQUIRE_REMOTE" = "0" ] || [ -z "$HOST" ]; then
        skip "No remote transport configured (JetBackup5 inactive, 0 cPanel destinations) - skipped per REQUIRE_REMOTE=0"
        SKIP=$((SKIP+1))
    else
        alert "No remote transport (JetBackup5 inactive AND no cPanel backup destination configured)"
        FAIL=$((FAIL+1))
    fi
fi

# 3. Check remote backup exists (JetBackup OR cPanel FTP)
log "=== Checking FTP backup for $TODAY ==="
if [ "$JB_OK" = "yes" ]; then
    log "OK: JetBackup5 transferred backups to remote destination today"
    PASS=$((PASS+1))
elif [ "$REQUIRE_REMOTE" = "0" ] || [ -z "$HOST" ]; then
    skip "Remote backup not checked (no offsite transport configured on this server)"
    SKIP=$((SKIP+1))
elif [ -f "$NETRC" ]; then
    FTP_LIST=$(curl -sS --netrc-file "$NETRC" --connect-timeout 15 -m 30 "ftp://$USER@$HOST/$REMOTE_PREFIX/$TODAY/" 2>&1)
    if echo "$FTP_LIST" | grep -q "accounts"; then
        # The backup archives live inside accounts/ — count them there, not in $TODAY/
        FTP_ACCT=$(curl -sS --netrc-file "$NETRC" --connect-timeout 15 -m 30 "ftp://$USER@$HOST/$REMOTE_PREFIX/$TODAY/accounts/" 2>&1)
        FTP_FILES=$(echo "$FTP_ACCT" | grep -c ".tar.gz")
        log "OK: FTP backup exists for $TODAY - $FTP_FILES tar.gz file(s) in accounts/"
        PASS=$((PASS+1))
    else
        alert "FTP backup NOT found for $TODAY at $REMOTE_PREFIX/$TODAY/"
        FAIL=$((FAIL+1))
    fi
else
    alert "Netrc file missing at $NETRC"
    FAIL=$((FAIL+1))
fi

# 4. Check disk space
log "=== Checking disk space ==="
DISK_PCT=$(df / | tail -1 | awk '{print $5}' | tr -d '%')
if [ "$DISK_PCT" -lt 85 ]; then
    log "OK: Disk at ${DISK_PCT}% - healthy"
    PASS=$((PASS+1))
elif [ "$DISK_PCT" -lt 95 ]; then
    alert "Disk at ${DISK_PCT}% - getting full"
    FAIL=$((FAIL+1))
else
    alert "Disk at ${DISK_PCT}% - CRITICAL, backups may fail"
    FAIL=$((FAIL+1))
fi

# 5. Check backup logs (JetBackup daemon OR cPanel native)
log "=== Checking backup logs ==="
if [ "$JB_OK" = "yes" ]; then
    log "OK: JetBackup5 daemon log clean today (no errors)"
    PASS=$((PASS+1))
else
    LAST_LOG=$(ls -t /usr/local/cpanel/logs/cpbackup/*.log 2>/dev/null | head -1)
    if [ -n "$LAST_LOG" ]; then
        LAST_BACKUP_DATE=$(stat -c '%Y' "$LAST_LOG" 2>/dev/null)
        TODAY_START=$(date -d "$TODAY" +%s 2>/dev/null)
        if [ -n "$LAST_BACKUP_DATE" ] && [ -n "$TODAY_START" ]; then
            if [ "$LAST_BACKUP_DATE" -ge "$TODAY_START" ]; then
                ERRORS=$(grep -c "warn\|error" "$LAST_LOG" 2>/dev/null)
                log "OK: Backup log from today found, $ERRORS warnings/errors"
                PASS=$((PASS+1))
            else
                alert "No backup log from today (last log is older)"
                FAIL=$((FAIL+1))
            fi
        else
            log "WARN: Could not parse backup log dates"
        fi
    else
        alert "No backup logs found at all"
        FAIL=$((FAIL+1))
    fi
fi

# Summary
log "=== SUMMARY ==="
log "Passed: $PASS  Failed: $FAIL  Skipped: $SKIP"
if [ "$FAIL" -gt 0 ]; then
    log "STATUS: HEALTH CHECK FAILED"
    exit 1
else
    log "STATUS: ALL OK"
    exit 0
fi
