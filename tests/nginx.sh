#!/usr/bin/env bash
# nginx のテンプレートを一時ディレクトリに展開し、設定を nginx が読み込めることと、
# バックエンドへ渡すクライアントの IP が正しいことを確認する。
# /etc/nginx とサーバーには触れない。必要なもの: ansible, nginx, openssl, python3, curl
set -euo pipefail

cd "$(dirname "$0")/.."
work_dir=$(mktemp -d)
pids=()
cleanup() {
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$work_dir"
}
trap cleanup EXIT
mkdir -p "$work_dir/conf.d" "$work_dir/ssl/caliphauction.com"

# 証明書はリポジトリにないため、使い捨てのものに差し替える
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" \
  -keyout "$work_dir/ssl/caliphauction.com/cloudflare_origin.key" \
  -out "$work_dir/ssl/caliphauction.com/cloudflare_origin.pem" 2>/dev/null

cat > "$work_dir/nginx.conf" <<CONF
daemon off;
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

# 使い方: render [ansible に渡す追加の引数...]
render() {
  for name in caliph_full other_full; do
    ansible localhost -c local -m template -e @ansible/group_vars/all.yml "$@" \
      -a "src=$PWD/ansible/roles/nginx/templates/$name.conf.j2 dest=$work_dir/conf.d/$name.conf" >/dev/null
  done
  sed -i -e "s#/etc/nginx/ssl#$work_dir/ssl#" -e "s#listen 443#listen 127.0.0.1:8443#" "$work_dir"/conf.d/*.conf
}

echo "== 設定の読み込み"
render
nginx -t -c "$work_dir/nginx.conf"

echo "== クライアントの IP"
# 127.0.0.2 だけを Cloudflare とみなし、受け取った X-Forwarded-For を返すバックエンドにつなぐ
render -e '{"nginx_cloudflare_ip_ranges": ["127.0.0.2/32"], "backend_port": 18080}'
python3 - <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = self.headers.get("X-Forwarded-For", "").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

HTTPServer(("127.0.0.1", 18080), Handler).serve_forever()
PY
pids+=($!)
# 先に nginx が受け付けを始めると 502 になるため、バックエンドの起動を待つ
curl -sf --noproxy '*' --retry 20 --retry-connrefused --retry-delay 1 -o /dev/null http://127.0.0.1:18080/
nginx -c "$work_dir/nginx.conf" &
pids+=($!)

# 使い方: request 接続元 [curl の引数...]
# バックエンドは X-Forwarded-For の最後の値をクライアントの IP として使う
request() {
  local source=$1
  shift
  curl -skf --noproxy '*' --retry 20 --retry-connrefused --retry-delay 1 --interface "$source" \
    --resolve api.caliphauction.com:8443:127.0.0.1 "$@" https://api.caliphauction.com:8443/ | sed 's/.*, *//'
}

expect() {
  if [ "$2" != "$3" ]; then
    echo "NG: $1 (期待: $3, 実際: $2)" >&2
    exit 1
  fi
  echo "OK: $1"
}

expect "Cloudflare 経由ではクライアントの IP を渡す" \
  "$(request 127.0.0.2 -H 'CF-Connecting-IP: 203.0.113.7')" 203.0.113.7
expect "Cloudflare 経由でも X-Forwarded-For の偽装は効かない" \
  "$(request 127.0.0.2 -H 'CF-Connecting-IP: 203.0.113.7' -H 'X-Forwarded-For: 198.51.100.9')" 203.0.113.7
expect "Cloudflare 以外からの CF-Connecting-IP は無視する" \
  "$(request 127.0.0.1 -H 'CF-Connecting-IP: 203.0.113.7')" 127.0.0.1
