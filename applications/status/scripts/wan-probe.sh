#!/bin/sh
set -eu

apk add --no-cache busybox-extras >/dev/null

if [ -z "${SECRET_DOMAIN:-}" ]; then
  echo "FEHLER: SECRET_DOMAIN muss gesetzt sein!" >&2
  exit 1
fi

mkdir -p /www/cgi-bin
printf 'ok\n' > /www/ready

cat << EOF > /www/cgi-bin/health
#!/bin/sh
HOST_V4="ipv4.${SECRET_DOMAIN}"
HOST_V6="ipv6.${SECRET_DOMAIN}"

v4="false"
v6="false"

if ping -4 -c 1 -W 2 "\${HOST_V4}" >/dev/null 2>&1; then
  v4="true"
fi

if ping -6 -c 1 -W 2 "\${HOST_V6}" >/dev/null 2>&1; then
  v6="true"
fi

if [ "\${v4}" = "true" ] || [ "\${v6}" = "true" ]; then
  printf 'Status: 200 OK\r\n'
  status="ok"
else
  printf 'Status: 503 Service Unavailable\r\n'
  status="down"
fi

printf 'Content-Type: application/json\r\n'
printf 'Cache-Control: no-store\r\n\r\n'
printf '{"status":"%s","ipv4":%s,"ipv6":%s}\n' "\${status}" "\${v4}" "\${v6}"
EOF

chmod 755 /www/cgi-bin/health

exec httpd -f -p 8081 -h /www
