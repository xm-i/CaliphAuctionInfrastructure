#!/usr/bin/env bash
# nginx のテンプレートを一時ディレクトリに展開し、nginx が読み込めることを確認する。
# /etc/nginx とサーバーには触れない。必要なもの: ansible, nginx, openssl
set -euo pipefail

cd "$(dirname "$0")/.."
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
mkdir -p "$work_dir/conf.d" "$work_dir/ssl/caliphauction.com"

for name in caliph_full other_full; do
  ansible localhost -c local -m template \
    -e @ansible/group_vars/all.yml \
    -a "src=$PWD/ansible/roles/nginx/templates/$name.conf.j2 dest=$work_dir/conf.d/$name.conf" >/dev/null
done

# 証明書はリポジトリにないため、使い捨てのものに差し替える
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" \
  -keyout "$work_dir/ssl/caliphauction.com/cloudflare_origin.key" \
  -out "$work_dir/ssl/caliphauction.com/cloudflare_origin.pem" 2>/dev/null
sed -i -e "s#/etc/nginx/ssl#$work_dir/ssl#" -e "s#listen 443#listen 127.0.0.1:8443#" "$work_dir"/conf.d/*.conf

cat > "$work_dir/nginx.conf" <<CONF
pid $work_dir/nginx.pid;
error_log stderr;
events {}
http {
    access_log off;
    client_body_temp_path $work_dir/body;
    proxy_temp_path $work_dir/proxy;
    fastcgi_temp_path $work_dir/fastcgi;
    uwsgi_temp_path $work_dir/uwsgi;
    scgi_temp_path $work_dir/scgi;
    include $work_dir/conf.d/*.conf;
}
CONF

nginx -t -c "$work_dir/nginx.conf"
