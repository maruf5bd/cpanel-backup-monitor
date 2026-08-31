# cpanel-backup-monitor

Daily backup & services health check for cPanel/WHM servers.

A single script that runs on any cPanel server. It checks that the box is
healthy *and* that a backup actually happened — via **JetBackup5** *or*
cPanel native backups. A backup check passes if EITHER system produced a
backup, so it works on both JetBackup-heavy and native-backup servers.

The repo copy of the script contains **placeholder config only**. Real
per-server values live in `/etc/backup_monitor.conf` on each server (see
[Config](#config)), so servers can update the script from this repo without
clobbering their own configuration — and no credentials or server-specific
values are ever committed.

## What it checks

| # | Check | Passes when |
|---|-------|-------------|
| 1 | 11 cPanel services (httpd, exim, dovecot, mysqld, …; DNS accepts **BIND** or **PowerDNS**) | each is active |
| 2 | 16 TCP ports (80, 443, 22, 21, 25, 53, 110, 143, 465, 587, 993, 995, 2083, 2087, 2096, 3306) | each responds on 127.0.0.1 |
| 3 | cPanel (2083) & WHM (2087) HTTPS | respond 200/301/302/401/403 |
| 4 | JetBackup5 daemon | active, ≥1 job finalized today, ≥1 item completed, 0 daemon errors — **SKIP** if JetBackup5 isn't installed (cPanel-native checks cover it) |
| 5 | Local backup exists | JetBackup5 OK, *or* `/backup/$TODAY/` present & not incomplete |
| 6 | Remote transport | JetBackup5 OK, *or* cPanel has ≥1 configured backup destination |
| 7 | Remote backup exists | JetBackup5 OK, *or* FTP listing of the destination has today's files |
| 8 | Disk usage on `/` | < 85% |
| 9 | Backup logs | JetBackup5 daemon log clean, *or* cPanel cpbackup log from today |

Results are written to `/var/log/backup_monitor.log`; failures additionally to
`/var/log/backup_alert.log`. Exit code is `0` = all OK, `1` = one or more
failures. Scheduled at 4AM (after a 2AM cPanel backup) via cron.

## Install

```bash
scp backup_check.sh root@SERVER:/usr/local/bin/backup_check.sh
ssh root@SERVER '
    chmod +x /usr/local/bin/backup_check.sh
    grep -q backup_check.sh /var/spool/cron/root 2>/dev/null \
        || echo "0 4 * * * /usr/local/bin/backup_check.sh" >> /var/spool/cron/root
'
```

Then create the per-server config file (see below) and run the script once to
smoke test.

## Config

The script sources `/etc/backup_monitor.conf` if it exists, overriding the
placeholder defaults.

| Variable | Meaning | Example |
|----------|---------|---------|
| `HOST` / `USER` | FTP host & user of the offsite destination | `backups.example.com` / `ftpuser` |
| `NETRC` | path to a curl netrc file holding the FTP password | `/tmp/backup_netrc` |
| `REMOTE_PREFIX` | subdirectory on the destination for *this* server | `myserver` → `ftp://$USER@$HOST/myserver/$TODAY/` |
| `REQUIRE_REMOTE` | `1` = alert when no offsite transport is configured; `0` = log those checks as **SKIP** | `1` |

Example `/etc/backup_monitor.conf` (chmod 600):

```bash
HOST="backups.example.com"
USER="ftpuser"
NETRC="/tmp/backup_netrc"
REMOTE_PREFIX="myserver"
REQUIRE_REMOTE="1"
```

Servers with no JetBackup and no offsite destination:

```bash
HOST=""
USER=""
NETRC="/tmp/backup_netrc"
REMOTE_PREFIX=""
REQUIRE_REMOTE="0"
```

> Note: check #6 counts the *entries* in `backup_destination_list`, not the
> API's `result:` code. `whmapi1 backup_destination_list` returns `result: 1`
> even with an empty destination list, which would falsely pass the check.

## Requirements

- cPanel/WHM with `whmapi1` (any recent 11.x)
- `python3` (for the destination-list count)
- `curl` with FTP support (for the remote-backup check)
