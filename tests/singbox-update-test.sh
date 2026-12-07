#!/usr/bin/env bash
# sing-box 更新逻辑测试：纯 bash，不连 VPS、不碰生产路径。
# 用法：bash tests/singbox-update-test.sh <用例名>|all
# 做法：把 argox.sh 去掉末尾入口两行后 source 成函数库，用临时 SB_BIN + 桩跑。

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${ROOT}/argox.sh"
PASS=0 FAIL=0

t_ok()  { printf '  \033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
t_bad() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
eq()    { local name="$1" want="$2" got="$3"; if [[ "$want" == "$got" ]]; then t_ok "$name"; else t_bad "$name (want=[$want] got=[$got])"; fi; }
truth() { local name="$1" cond="$2"; if eval "$cond"; then t_ok "$name"; else t_bad "$name"; fi; }

# ---- 加载函数库（剥离入口两行，避免 self_relocate/main 执行）----
LIB="$(mktemp)"
TMP=""
trap 'rm -rf "$LIB" "${TMP:-}"' EXIT
grep -v '^self_relocate "\$@"$' "$SRC" | grep -v '^main "\$@"$' > "$LIB"
# shellcheck disable=SC1090
source "$LIB"
# argox.sh 的 die() 会 exit，测试里改为返回
die() { err "$*"; return 1; }

# Git Bash 的 mktemp 返回 C:\...，tar -C 会把反斜杠转义；测试统一用 POSIX 路径
mktemp() {
  local p
  p="$(command mktemp "$@")" || return 1
  if command -v cygpath >/dev/null 2>&1; then p="$(cygpath -u "$p")"; fi
  printf '%s\n' "$p"
}

# ---- 桩 ----
write_sb_stub() { # $1=路径 $2=版本
  local p="$1" v="$2"
  cat > "$p" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
  version) echo "sing-box version ${v}" ;;
  check)
    if [[ "\${STUB_CHECK_OK:-1}" == "1" ]]; then exit 0; fi
    echo "invalid config" >&2
    exit 1
    ;;
esac
STUB
  chmod +x "$p"
}

fetch() { # 只模拟 sing-box 下载：生成带版本号的 tar.gz
  local out="$1" ver="${STUB_FETCH_VER:-1.14.8}" d
  [[ "${STUB_FETCH_MODE:-ok}" == "ok" ]] || return 1
  d="${TMP:-/tmp}/sb-fetch-$$-$RANDOM"
  mkdir -p "$d/sing-box-${ver}-linux-amd64"
  write_sb_stub "$d/sing-box-${ver}-linux-amd64/sing-box" "$ver"
  tar -czf "$out" -C "$d" "sing-box-${ver}-linux-amd64" || return 1
  return 0
}

curl() { # 模拟 releases/latest 的 302：只回 url_effective
  local w="" arg
  [[ "${STUB_CURL_FAIL:-0}" == "1" ]] && return 1
  while (( $# )); do
    case "$1" in
      -w) w="${2:-}"; shift 2 ;;
      *)  shift ;;
    esac
  done
  if [[ "$w" == "%{url_effective}" ]]; then
    printf 'https://github.com/SagerNet/sing-box/releases/tag/v%s\n' "${STUB_LATEST:-1.14.8}"
    return 0
  fi
  return 1
}

setup_env() {
  # Git Bash 的 mktemp 返回 C:\...，GNU tar 会把 C: 当远程主机；强制按本地路径处理
  export TAR_OPTIONS="--force-local"
  TMP="$(mktemp -d)"
  if command -v cygpath >/dev/null 2>&1; then TMP="$(cygpath -u "$TMP")"; fi
  SB_BIN="$TMP/argox-sb"
  SBCONF="$TMP/sb.json"
  GH_PROXY_CACHE="$TMP/gh_proxy"
  : > "$GH_PROXY_CACHE"       # 空行 = 直连，跳过探测
  echo '{}' > "$SBCONF"

  export STUB_FETCH_MODE=ok STUB_FETCH_VER=1.14.8 STUB_CHECK_OK=1
  export STUB_LATEST=1.14.8 STUB_CURL_FAIL=0
  write_sb_stub "$SB_BIN" 1.12.0
}

# ---- 用例 ----
case_ver() {
  printf '[ver_gt]\n'
  truth '1.14.8 > 1.12.0' 'ver_gt 1.14.8 1.12.0'
  truth '1.9.0 < 1.14.0' '! ver_gt 1.9.0 1.14.0'
  truth '1.14.8 = 1.14.8' '! ver_gt 1.14.8 1.14.8'
  truth '1.14.10 > 1.14.8' 'ver_gt 1.14.10 1.14.8'
  truth '1.12 = 1.12.0' '! ver_gt 1.12 1.12.0'
}

case_latest() {
  printf '[sb_latest_ver]\n'
  setup_env
  eq '解析 tag v1.14.8' '1.14.8' "$(sb_latest_ver)"
  setup_env
  STUB_LATEST=1.13.2
  eq '解析 tag v1.13.2' '1.13.2' "$(sb_latest_ver)"
  setup_env
  STUB_CURL_FAIL=1
  if sb_latest_ver >/dev/null 2>&1; then t_bad '全部源失败应返回非 0'; else t_ok '全部源失败返回非 0'; fi
}

case_install() {
  printf '[install_singbox]\n'

  setup_env
  STUB_FETCH_MODE=fail
  if install_singbox update 1.14.8; then t_bad '下载失败应返回非 0'; else t_ok '下载失败返回非 0'; fi
  eq '下载失败保留旧版' 'sing-box version 1.12.0' "$("$SB_BIN" version)"

  setup_env
  STUB_CHECK_OK=0
  if install_singbox update 1.14.8; then t_bad 'check 失败应返回非 0'; else t_ok 'check 失败返回非 0'; fi
  eq 'check 失败回滚旧版' 'sing-box version 1.12.0' "$("$SB_BIN" version)"
  eq '备份仍是旧版' 'sing-box version 1.12.0' "$("${SB_BIN}.bak" version)"

  setup_env
  if install_singbox update 1.14.8; then t_ok 'check 通过返回 0'; else t_bad 'check 通过返回 0'; fi
  eq '成功安装新版' 'sing-box version 1.14.8' "$("$SB_BIN" version)"
  eq '备份保留旧版' 'sing-box version 1.12.0' "$("${SB_BIN}.bak" version)"
}

case_wiring() {
  printf '[do_update wiring]\n'
  truth 'do_update 调 sb_latest_ver' 'grep -q "sb_latest_ver" "$SRC"'
  truth 'do_update 用 ver_gt 比较' 'grep -Fq "ver_gt \"\$latest\" \"\$cur\"" "$SRC"'
  truth 'do_update 把 want 传给 install_singbox' 'grep -Fq "install_singbox update \"\$want\"" "$SRC"'
  truth '上游失败只升不降' 'grep -Fq "ver_gt \"\$SB_VER_DEFAULT\" \"\$cur\"" "$SRC"'
  truth '非交互不自动升级' 'grep -Fq "非交互环境不自动升级" "$SRC"'
  truth '不再出现「脚本内置版本），跳过」' '! grep -Fq "脚本内置版本），跳过" "$SRC"'
}

case "${1:-all}" in
  ver)     case_ver ;;
  latest)  case_latest ;;
  install) case_install ;;
  wiring)  case_wiring ;;
  all)
    case_ver
    case_latest
    case_install
    case_wiring
    ;;
  *) printf '用法：%s <ver|latest|install|wiring|all>\n' "$0"; exit 2 ;;
esac

printf '\nTOTAL %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
