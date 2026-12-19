#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: Jan Wiebe Klijnsma (jwklijnsma)
# License: MIT | https://github.com/community-scripts/DevScripts/raw/main/LICENSE
# Source: https://github.com/aliasvault/aliasvault

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  nginx \
  libkrb5-3 \
  libgssapi-krb5-2
msg_ok "Installed Dependencies"

PG_VERSION="16" setup_postgresql
PG_DB_NAME="aliasvault" PG_DB_USER="aliasvault" PG_DB_CREDS_FILE="/dev/null" setup_postgresql_db
DOTNET_VERSION="10" DOTNET_TYPE="aspnetcore" setup_dotnet

fetch_and_deploy_gh_release "aliasvault" "jwklijnsma/aliasvault-lxc" "prebuild" "latest" "/opt/aliasvault" "aliasvault-*.tar.gz"

msg_info "Configuring AliasVault"
mkdir -p /opt/aliasvault_data/secrets
ADMIN_PASS=$(random_password 16)
cat <<EOF >/opt/aliasvault_data/secrets/postgres_password
${PG_DB_PASS}
EOF
cat <<EOF >/opt/aliasvault_data/secrets/jwt_key
$(openssl rand -base64 32 | tr -d '\n')
EOF
cat <<EOF >/opt/aliasvault_data/secrets/data_protection_cert_pass
$(openssl rand -base64 32 | tr -d '\n')
EOF
cat <<EOF >/opt/aliasvault_data/secrets/admin_password_hash
$(dotnet /opt/aliasvault/installcli/AliasVault.InstallCli.dll hash-password "$ADMIN_PASS")|$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
chmod 600 /opt/aliasvault_data/secrets/*
cat <<EOF >/opt/aliasvault_data/.env
DOTNET_RUNNING_IN_CONTAINER=true
SECRETS_PATH=/opt/aliasvault_data/secrets
POSTGRES_HOST=127.0.0.1
POSTGRES_PORT=5432
POSTGRES_USER=aliasvault
POSTGRES_DATABASE=aliasvault
PUBLIC_REGISTRATION_ENABLED=true
IP_LOGGING_ENABLED=true
PRIVATE_EMAIL_DOMAINS=
HIDDEN_PRIVATE_EMAIL_DOMAINS=
SMTP_TLS_ENABLED=false
ADMIN_PASSWORD=${ADMIN_PASS}
EOF
chmod 600 /opt/aliasvault_data/.env
msg_ok "Configured AliasVault"

msg_info "Configuring Nginx"
create_self_signed_cert "aliasvault"
cat <<'EOF' >/etc/nginx/sites-available/aliasvault
server {
    listen 80 default_server;
    server_name _;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl default_server;
    http2 on;
    server_name _;

    ssl_certificate /etc/ssl/aliasvault/aliasvault.crt;
    ssl_certificate_key /etc/ssl/aliasvault/aliasvault.key;

    client_max_body_size 100M;
    root /opt/aliasvault/client/wwwroot;

    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;

    location /api {
        proxy_pass http://127.0.0.1:3001;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $remote_addr;
    }

    location /admin {
        proxy_pass http://127.0.0.1:3002;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Prefix /admin/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 86400;
    }

    location ~* ^/(index\.html|appsettings\.json|service-worker\.js)$ {
        add_header Cache-Control "no-store, no-cache, must-revalidate, max-age=0";
        try_files $uri =404;
    }

    location ^~ /assets/ {
        add_header Cache-Control "public, max-age=31536000, immutable";
        try_files $uri =404;
    }

    location / {
        add_header Cache-Control "no-cache";
        try_files $uri $uri/ /index.html;
    }
}
EOF
nginx_enable_site "aliasvault"
msg_ok "Configured Nginx"

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/aliasvault-api.service
[Unit]
Description=AliasVault API
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=simple
WorkingDirectory=/opt/aliasvault/api
EnvironmentFile=/opt/aliasvault_data/.env
Environment=ASPNETCORE_URLS=http://127.0.0.1:3001
Environment=ASPNETCORE_PATHBASE=/api
ExecStart=/usr/bin/dotnet /opt/aliasvault/api/AliasVault.Api.dll
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/aliasvault-admin.service
[Unit]
Description=AliasVault Admin
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=simple
WorkingDirectory=/opt/aliasvault/admin
EnvironmentFile=/opt/aliasvault_data/.env
Environment=ASPNETCORE_URLS=http://127.0.0.1:3002
Environment=ASPNETCORE_PATHBASE=/admin
ExecStart=/usr/bin/dotnet /opt/aliasvault/admin/AliasVault.Admin.dll
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/aliasvault-smtp.service
[Unit]
Description=AliasVault SMTP
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=simple
WorkingDirectory=/opt/aliasvault/smtp
EnvironmentFile=/opt/aliasvault_data/.env
ExecStart=/usr/bin/dotnet /opt/aliasvault/smtp/AliasVault.SmtpService.dll
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/aliasvault-taskrunner.service
[Unit]
Description=AliasVault Task Runner
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=simple
WorkingDirectory=/opt/aliasvault/taskrunner
EnvironmentFile=/opt/aliasvault_data/.env
ExecStart=/usr/bin/dotnet /opt/aliasvault/taskrunner/AliasVault.TaskRunner.dll
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now aliasvault-api aliasvault-admin aliasvault-smtp aliasvault-taskrunner
msg_ok "Created Services"

motd_ssh
customize
cleanup_lxc
