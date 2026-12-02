#!/bin/bash
set -euo pipefail

# install_librenms.sh — Install LibreNMS on SLES 16 (nginx + php-fpm + MariaDB)
#
# Prerequisites:
#   - SLES 16.x, registered (SLE-Product-SLES repo; no Package Hub needed)
#   - Static IP + DNS already in place (librenms.homelab.kubernerdes.com
#     -> 10.10.12.12, see Files/nuc-00/var/lib/named/master/)
#   - Run as root ON the LibreNMS host:
#       sudo bash install_librenms.sh
#
# What this does (adapted from the LibreNMS RHEL install guide):
#   1. Installs packages, sets PHP/system timezone
#   2. Creates the librenms user and clones LibreNMS to /opt/librenms
#   3. Installs PHP (composer) and Python dependencies
#   4. Configures MariaDB and creates the librenms database
#   5. Configures a php-fpm pool and an nginx vhost
#   6. SELinux labels/booleans/fping module (SLES 16 ships SELinux enforcing)
#   7. snmpd (local SNMP so LibreNMS can monitor itself), cron, scheduler,
#      logrotate, lnms completion, firewalld
#   8. Writes .env, migrates the DB, creates the admin user, adds localhost
#
# Generated secrets (DB password, admin password, SNMP community) are kept in
# /root/librenms-credentials (0600) and reused on re-runs.

FQDN="${LIBRENMS_FQDN:-librenms.homelab.kubernerdes.com}"
TZ_NAME="${LIBRENMS_TZ:-America/New_York}"
LIBRENMS_DIR=/opt/librenms
CREDS=/root/librenms-credentials

[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }

# --- secrets ---------------------------------------------------------------
# (not "tr </dev/urandom | head": tr dies of SIGPIPE and pipefail aborts the script)
gen() { openssl rand -hex "$(( ${1:-24} / 2 ))"; }
if [ -f "$CREDS" ]; then
  # shellcheck disable=SC1090
  . "$CREDS"
else
  DB_PASS="$(gen 24)"; ADMIN_PASS="$(gen 16)"; SNMP_COMMUNITY="$(gen 16)"
  umask 077
  cat > "$CREDS" <<EOF
DB_PASS='$DB_PASS'
ADMIN_USER='admin'
ADMIN_PASS='$ADMIN_PASS'
SNMP_COMMUNITY='$SNMP_COMMUNITY'
EOF
  umask 022
fi
ADMIN_USER="${ADMIN_USER:-admin}"

# --- 1. packages / timezone ------------------------------------------------
echo "### Installing packages"
zypper --non-interactive --quiet refresh
zypper --non-interactive --quiet install --no-recommends \
  nginx mariadb mariadb-client \
  php8 php8-fpm php8-cli php8-bcmath php8-ctype php8-curl php8-dom \
  php8-fileinfo php8-gd php8-gmp php8-iconv php8-intl php8-mbstring \
  php8-mysql php8-openssl php8-pcntl php8-pdo php8-phar php8-posix \
  php8-snmp php8-sockets php8-sodium php8-tokenizer php8-xmlreader \
  php8-xmlwriter php8-zip php8-zlib \
  net-snmp snmp-mibs rrdtool fping graphviz whois nmap ImageMagick unzip \
  cronie git-core acl logrotate curl \
  python313-pip python313-PyMySQL python313-python-dotenv python313-redis \
  python313-setuptools python313-psutil \
  policycoreutils-python-utils selinux-policy-devel

timedatectl set-timezone "$TZ_NAME"
for ini in /etc/php8/fpm/php.ini /etc/php8/cli/php.ini; do
  sed -i "s|^;\?date.timezone *=.*|date.timezone = \"$TZ_NAME\"|" "$ini"
done

# --- 2. user + code ----------------------------------------------------------
echo "### LibreNMS user and code"
id librenms >/dev/null 2>&1 || useradd librenms -d "$LIBRENMS_DIR" -M -r -s /bin/bash
[ -d "$LIBRENMS_DIR/.git" ] || git clone https://github.com/librenms/librenms.git "$LIBRENMS_DIR"
chown -R librenms:librenms "$LIBRENMS_DIR"
chmod 771 "$LIBRENMS_DIR"
RW_DIRS="$LIBRENMS_DIR/rrd $LIBRENMS_DIR/logs $LIBRENMS_DIR/bootstrap/cache $LIBRENMS_DIR/storage"
# shellcheck disable=SC2086
setfacl -d -m g::rwx $RW_DIRS
# shellcheck disable=SC2086
setfacl -R -m g::rwx $RW_DIRS

# --- 3. dependencies ---------------------------------------------------------
echo "### PHP and Python dependencies"
su - librenms -c "cd $LIBRENMS_DIR && ./scripts/composer_wrapper.php install --no-dev"
# SLES python is PEP 668 "externally managed"; rpm covers most of
# requirements.txt, pip --user fills the rest (e.g. command_runner).
su - librenms -c "cd $LIBRENMS_DIR && python3 -m pip install --user --break-system-packages -q -r requirements.txt"

# --- 4. MariaDB --------------------------------------------------------------
echo "### MariaDB"
cat > /etc/my.cnf.d/librenms.cnf <<'EOF'
[mysqld]
innodb_file_per_table=1
lower_case_table_names=0
EOF
systemctl enable --now mariadb
mysql -u root <<EOF
CREATE DATABASE IF NOT EXISTS librenms CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'librenms'@'localhost' IDENTIFIED BY '$DB_PASS';
ALTER USER 'librenms'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON librenms.* TO 'librenms'@'localhost';
FLUSH PRIVILEGES;
EOF

# --- 5. php-fpm + nginx ------------------------------------------------------
echo "### php-fpm and nginx"
# The stock "www" pool (127.0.0.1:9000, wwwrun) is not needed.
[ -f /etc/php8/fpm/php-fpm.d/www.conf ] && mv /etc/php8/fpm/php-fpm.d/www.conf /etc/php8/fpm/php-fpm.d/www.conf.disabled
cat > /etc/php8/fpm/php-fpm.d/librenms.conf <<'EOF'
[librenms]
user = librenms
group = librenms
listen = /run/php-fpm-librenms.sock
listen.owner = nginx
listen.group = nginx
listen.mode = 0660
pm = dynamic
pm.max_children = 20
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 5
EOF

cat > /etc/nginx/vhosts.d/librenms.conf <<EOF
server {
    listen      80 default_server;
    server_name $FQDN;
    root        $LIBRENMS_DIR/html;
    index       index.php;

    charset utf-8;
    gzip on;
    gzip_types text/css application/javascript text/javascript application/x-javascript image/svg+xml text/plain text/xsd text/xsl text/xml image/x-icon;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }
    location ~ [^/]\.php(/|\$) {
        fastcgi_pass unix:/run/php-fpm-librenms.sock;
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        include fastcgi.conf;
    }
    location ~ /\.(?!well-known).* {
        deny all;
    }
}
EOF
# nginx.conf's stock "server_name localhost" block stays; ours is default_server.
nginx -t

# --- 6. SELinux ----------------------------------------------------------------
echo "### SELinux"
semanage fcontext -a -t httpd_sys_content_t    "$LIBRENMS_DIR/html(/.*)?"                     2>/dev/null || true
semanage fcontext -a -t httpd_sys_rw_content_t "$LIBRENMS_DIR/(rrd|storage|bootstrap/cache)(/.*)?" 2>/dev/null || true
semanage fcontext -a -t httpd_log_t            "$LIBRENMS_DIR/logs(/.*)?"                     2>/dev/null || true
semanage fcontext -a -t bin_t                  "$LIBRENMS_DIR/librenms-service.py"            2>/dev/null || true
semanage fcontext -a -t httpd_sys_rw_content_t "$LIBRENMS_DIR/\.env"                          2>/dev/null || true
restorecon -RF "$LIBRENMS_DIR"
setsebool -P httpd_can_sendmail=1 httpd_execmem=1 httpd_can_network_connect=1

# Web UI pings devices via fping (raw sockets).
SEDIR=$(mktemp -d)
cat > "$SEDIR/http_fping.te" <<'EOF'
module http_fping 1.0;
require {
  type httpd_t;
  class capability net_raw;
  class rawip_socket { getopt create setopt write read };
}
allow httpd_t self:capability net_raw;
allow httpd_t self:rawip_socket { getopt create setopt write read };
EOF
( cd "$SEDIR" && checkmodule -M -m -o http_fping.mod http_fping.te \
  && semodule_package -o http_fping.pp -m http_fping.mod && semodule -i http_fping.pp )
rm -rf "$SEDIR"

# --- 7. snmpd / cron / scheduler / logrotate / firewall ------------------------
echo "### snmpd, cron, scheduler, logrotate, firewall"
[ -f /etc/snmp/snmpd.conf.orig ] || cp -p /etc/snmp/snmpd.conf /etc/snmp/snmpd.conf.orig 2>/dev/null || true
sed "s/RANDOMSTRINGGOESHERE/$SNMP_COMMUNITY/" "$LIBRENMS_DIR/snmpd.conf.example" > /etc/snmp/snmpd.conf
chmod 600 /etc/snmp/snmpd.conf
curl -fsSo /usr/bin/distro https://raw.githubusercontent.com/librenms/librenms-agent/master/snmp/distro
chmod +x /usr/bin/distro
systemctl enable --now snmpd
systemctl restart snmpd

cp "$LIBRENMS_DIR/dist/librenms.cron" /etc/cron.d/librenms
cp "$LIBRENMS_DIR/dist/librenms-scheduler.service" "$LIBRENMS_DIR/dist/librenms-scheduler.timer" /etc/systemd/system/
cp "$LIBRENMS_DIR/misc/librenms.logrotate" /etc/logrotate.d/librenms
ln -sf "$LIBRENMS_DIR/lnms" /usr/bin/lnms
mkdir -p /etc/bash_completion.d
cp "$LIBRENMS_DIR/misc/lnms-completion.bash" /etc/bash_completion.d/

systemctl daemon-reload
# SLES 16: nginx's first start after the package install fails with
# 'open() "/run/nginx.pid" failed (13: Permission denied)' (no AVC logged)
# until the SELinux policy is rebuilt. Seen on librenms and jarvis.
semodule -B
systemctl enable --now cron librenms-scheduler.timer php-fpm nginx
systemctl restart php-fpm nginx

if systemctl is-active -q firewalld; then
  firewall-cmd -q --permanent --add-service=http --add-service=https
  firewall-cmd -q --reload
fi

# --- 8. LibreNMS config ----------------------------------------------------------
echo "### LibreNMS configuration"
ENV="$LIBRENMS_DIR/.env"
setenv() {  # setenv KEY VALUE — add or replace a line in .env
  if grep -q "^$1=" "$ENV"; then sed -i "s|^$1=.*|$1=$2|" "$ENV"; else echo "$1=$2" >> "$ENV"; fi
}
setenv DB_HOST localhost
setenv DB_DATABASE librenms
setenv DB_USERNAME librenms
setenv DB_PASSWORD "$DB_PASS"
setenv APP_URL "http://$FQDN"
# composer's post-install writes INSTALL=true to .env when config.php is
# missing (LibreNMS/Util/EnvHelper.php), which sends the UI to the web
# installer. This script does the installer's work, so drop it. The installer would
# also copy config.php.default -> config.php, which SELinux blocks httpd
# from doing ("Could not write config.php"), so do that here too.
sed -i '/^INSTALL=/d' "$ENV"
chown librenms:librenms "$ENV"; chmod 660 "$ENV"
restorecon -F "$ENV"
[ -f "$LIBRENMS_DIR/config.php" ] || su - librenms -c "cp $LIBRENMS_DIR/config.php.default $LIBRENMS_DIR/config.php"

su - librenms -c "lnms migrate --force --seed --no-interaction"
# fping lives in /usr/sbin on SLES; LibreNMS searches /usr/sbin itself
# (LibreNMS/Util/Binaries.php), so no path setting is needed.

if ! su - librenms -c "lnms user:list" 2>/dev/null | grep -qw "$ADMIN_USER"; then
  su - librenms -c "lnms user:add --role=admin --password='$ADMIN_PASS' --email=root@localhost $ADMIN_USER"
fi
su - librenms -c "lnms device:add --v2c -c '$SNMP_COMMUNITY' localhost" || true

echo
echo "### Done. Validate with:  sudo su - librenms -c './validate.php'"
echo "### UI: http://$FQDN   credentials: $CREDS"
