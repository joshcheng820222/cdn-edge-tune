#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="1.0.0"
CONF="/etc/sysctl.d/99-zz-cdn-edge-tuning.conf"
LIMITS="/etc/security/limits.d/99-cdn-edge-tuning.conf"
STATE="/var/lib/cdn-edge-tune"
BACKUP="$STATE/backup"

log(){ printf '[cdn-edge-tune] %s\n' "$*"; }
die(){ printf '[cdn-edge-tune] ERROR: %s\n' "$*" >&2; exit 1; }
need_root(){ [[ ${EUID:-$(id -u)} -eq 0 ]] || die "must run as root"; }
has_sysctl(){ sysctl -aN 2>/dev/null | grep -qx "$1"; }
get(){ sysctl -n "$1" 2>/dev/null || printf 'unsupported'; }

profile(){
  local mem_kb cpu
  mem_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo)
  cpu=$(nproc)
  if (( mem_kb < 700000 )); then echo tiny
  elif (( mem_kb < 4194304 )); then echo small
  elif (( cpu >= 16 || mem_kb >= 16777216 )); then echo large
  else echo medium
  fi
}

values(){
  case "$1" in
    tiny)   BUF=8388608;  SOMAX=4096;  BACKLOG=4096;  SYN=4096;  CT=65536;  NOFILE=131072 ;;
    small)  BUF=16777216; SOMAX=8192;  BACKLOG=8192;  SYN=8192;  CT=131072; NOFILE=262144 ;;
    medium) BUF=33554432; SOMAX=16384; BACKLOG=16384; SYN=16384; CT=262144; NOFILE=524288 ;;
    large)  BUF=67108864; SOMAX=32768; BACKLOG=32768; SYN=32768; CT=524288; NOFILE=1048576 ;;
    *) die "unknown profile: $1" ;;
  esac
}

backup_once(){
  mkdir -p "$BACKUP"
  [[ -e "$BACKUP/done" ]] && return
  sysctl -a 2>/dev/null > "$BACKUP/sysctl.before" || true
  cp -a "$CONF" "$BACKUP/conf.before" 2>/dev/null || true
  cp -a "$LIMITS" "$BACKUP/limits.before" 2>/dev/null || true
  touch "$BACKUP/done"
}

render(){
  local p=$1 cc=cubic qdisc=fq_codel
  values "$p"
  modprobe tcp_bbr 2>/dev/null || true
  if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then cc=bbr; qdisc=fq; fi
  cat <<EOF
# Managed by cdn-edge-tune v$VERSION; profile=$p
# Conservative tuning for HTTP/HTTPS reverse-proxy and CDN edge workloads.
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc
net.core.somaxconn = $SOMAX
net.core.netdev_max_backlog = $BACKLOG
net.ipv4.tcp_max_syn_backlog = $SYN
net.core.rmem_max = $BUF
net.core.wmem_max = $BUF
net.ipv4.tcp_rmem = 4096 131072 $BUF
net.ipv4.tcp_wmem = 4096 131072 $BUF
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_local_port_range = 10000 65535
EOF
  if has_sysctl net.netfilter.nf_conntrack_max; then
    printf 'net.netfilter.nf_conntrack_max = %s\n' "$CT"
  fi
}

status(){
  local p; p=$(profile); values "$p"
  printf 'version=%s profile=%s cpu=%s mem_kb=%s\n' "$VERSION" "$p" "$(nproc)" "$(awk '/MemTotal/{print $2}' /proc/meminfo)"
  for k in net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.somaxconn net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog net.core.rmem_max net.core.wmem_max net.ipv4.tcp_mtu_probing net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max fs.file-max; do
    printf '%s=%s\n' "$k" "$(get "$k")"
  done
  ss -s 2>/dev/null || true
}

apply(){
  need_root
  local p=${1:-$(profile)} tmp
  values "$p"; backup_once
  tmp=$(mktemp)
  render "$p" > "$tmp"
  install -m 0644 "$tmp" "$CONF"
  rm -f "$tmp"
  mkdir -p "$(dirname "$LIMITS")"
  cat > "$LIMITS" <<EOF
* soft nofile $NOFILE
* hard nofile $NOFILE
root soft nofile $NOFILE
root hard nofile $NOFILE
EOF
  sysctl -p "$CONF"
  log "applied profile=$p; existing sessions keep their old nofile limit"
  verify
}

verify(){
  local p=${1:-$(profile)} bad=0
  values "$p"
  [[ $(get net.core.somaxconn) == "$SOMAX" ]] || { log "somaxconn mismatch"; bad=1; }
  [[ $(get net.core.rmem_max) == "$BUF" ]] || { log "rmem_max mismatch"; bad=1; }
  [[ $(get net.ipv4.tcp_mtu_probing) == 1 ]] || { log "tcp_mtu_probing mismatch"; bad=1; }
  if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    [[ $(get net.ipv4.tcp_congestion_control) == bbr ]] || { log "BBR available but inactive"; bad=1; }
  fi
  (( bad == 0 )) || die "verification failed"
  log "verification passed"
}

rollback(){
  need_root
  [[ -e "$BACKUP/done" ]] || die "no backup found"
  rm -f "$CONF" "$LIMITS"
  [[ -e "$BACKUP/conf.before" ]] && cp -a "$BACKUP/conf.before" "$CONF"
  [[ -e "$BACKUP/limits.before" ]] && cp -a "$BACKUP/limits.before" "$LIMITS"
  sysctl --system
  # Restore the exact pre-apply runtime values for keys managed by this tool.
  if [[ -s "$BACKUP/sysctl.before" ]]; then
    while read -r key; do
      local line value
      line=$(grep -m1 -F "$key = " "$BACKUP/sysctl.before" 2>/dev/null || true)
      [[ -n "$line" ]] || continue
      value=${line#* = }
      sysctl -w "$key=$value" >/dev/null 2>&1 || true
    done <<'EOF'
net.core.default_qdisc
net.ipv4.tcp_congestion_control
net.core.somaxconn
net.core.netdev_max_backlog
net.ipv4.tcp_max_syn_backlog
net.core.rmem_max
net.core.wmem_max
net.ipv4.tcp_rmem
net.ipv4.tcp_wmem
net.ipv4.tcp_mtu_probing
net.ipv4.tcp_slow_start_after_idle
net.ipv4.tcp_syncookies
net.ipv4.tcp_tw_reuse
net.ipv4.ip_local_port_range
net.netfilter.nf_conntrack_max
fs.file-max
EOF
  fi
  log "rolled back managed files and restored pre-apply runtime values"
}

usage(){ cat <<EOF
cdn-edge-tune v$VERSION
Usage: $0 status | apply [tiny|small|medium|large] | verify [profile] | rollback | render [profile]
EOF
}

case "${1:-status}" in
  status) status ;;
  apply) apply "${2:-$(profile)}" ;;
  verify) verify "${2:-$(profile)}" ;;
  rollback) rollback ;;
  render) render "${2:-$(profile)}" ;;
  -h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac
