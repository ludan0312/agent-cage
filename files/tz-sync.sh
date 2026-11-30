#!/bin/sh
# 时区随出口 IP 同步：每整点 + 开机跑一次
TZ=$(curl -fsS --max-time 10 https://ipinfo.io/json 2>/dev/null | jq -r '.timezone // empty')
if [ -n "$TZ" ]; then
  CUR=$(timedatectl show -p Timezone --value)
  [ "$CUR" != "$TZ" ] && timedatectl set-timezone "$TZ" && echo "tz-sync: $CUR -> $TZ"
fi
