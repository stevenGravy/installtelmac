#!/bin/bash
# installtelmac.sh: install Teleport's macOS packages from cdn.teleport.dev.
# See README at https://github.com/stevenGravy/installtelmac
#
# Works with the bash 3.2 that ships with macOS: no associative arrays,
# mapfile or ${var,,}.

# Use the system copies of curl, grep, shasum and installer.
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH

PROG=$(basename "$0")
CDN_URL=${INSTALLTELMAC_CDN_URL:-https://cdn.teleport.dev}
CDN_URL=${CDN_URL%/}
# The download page embeds the official list of releases, grouped by major
# version. GitHub releases and tags lag behind it, so they aren't used.
RELEASES_URL=${INSTALLTELMAC_RELEASES_URL:-https://goteleport.com/download/}
# where the pkgs put tsh.app and tctl.app (overridable for testing)
APPS_DIR=${INSTALLTELMAC_APPS_DIR:-/Applications}
UNINSTALL_DOCS=https://goteleport.com/docs/installation/uninstall-teleport/
# optional whitespace, used in the JSON patterns
S='[[:space:]]*'

enterprise=true
edition_set=false
checksum=true
installtshpkg=true
proxy=""
version=""
mode=""          # install, interactive or check
dry_run=false
WORKDIR=""

usage() {
  cat <<EOF
Usage: $PROG [options]

Downloads the Teleport macOS .pkg from cdn.teleport.dev, checks its
SHA-256 checksum and installs it. Before v17, tsh came in its own signed
.pkg; for those versions it is installed after Teleport so Touch ID works.

Run with no options to be offered interactive mode.

What to install:
  -v, --version VERSION   install a specific version, e.g. 18.11.16
  -p, --proxy HOST        install the version a Teleport proxy runs,
                          e.g. teleport.example.com
  -i, --interactive       show your installed version and the upgrades
                          available, then pick one to install
      --check             show your installed version and the upgrades
                          available, then exit

Options:
  -e, --enterprise        install Teleport Enterprise (the default)
      --community, --oss  install Teleport Community Edition
      --no-checksum       don't check the SHA-256 of downloaded packages
      --no-tsh-pkg        don't install the separate tsh package (before v17)
  -n, --dry-run           check the packages exist and show what would be
                          installed, without downloading or installing
  -h, --help              show this help

With --interactive or --check, --proxy names the cluster to compare with.
Without it, the cluster comes from \$TELEPORT_PROXY or your current tsh
profile.

Older forms still work: -e true|false, -c true|false, -i true|false.

Environment:
  INSTALLTELMAC_RELEASES_URL  page to read the release list from
                              (default https://goteleport.com/download/)
  INSTALLTELMAC_CDN_URL       where to download packages from
                              (default https://cdn.teleport.dev)

Installing a .pkg needs sudo.
EOF
}

die() {
  echo "$PROG: $*" >&2
  exit 1
}

warn() {
  echo "Warning: $*" >&2
}

usage_error() {
  echo "$PROG: $*" >&2
  echo "Run '$PROG --help' for usage." >&2
  exit 2
}

# ask VAR PROMPT: read a line into VAR. At end of input (Ctrl-D, or a closed
# pipe) stop, rather than carry on as if the default had been chosen.
ask() {
  local __reply
  if ! read -r -p "$2" __reply; then
    echo ""
    die "no answer (end of input), so stopping"
  fi
  printf -v "$1" '%s' "$__reply"
}

is_bool() {
  [ "$1" = true ] || [ "$1" = false ]
}

# check whether a named program exists
check_exists() {
  type "$1" >/dev/null 2>&1
}

set_mode() {
  if [ -n "$mode" ] && [ "$mode" != "$1" ]; then
    usage_error "--$mode and --$1 can't be used together"
  fi
  mode=$1
}

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
  opt=$1
  val=""
  has_val=false
  case $opt in
    --*=*)
      val=${opt#*=}
      opt=${opt%%=*}
      has_val=true
      ;;
    -[vpeci]?*)
      # attached short value, e.g. -v18.11.16
      val=${opt:2}
      opt=${opt:0:2}
      has_val=true
      ;;
  esac

  case $opt in
    -h|--help)
      usage
      exit 0
      ;;
    -v|--version|-p|--proxy)
      if ! $has_val; then
        if [ $# -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
          usage_error "$opt needs a value"
        fi
        val=$2
        shift
      fi
      case $opt in
        -v|--version) version=$val ;;
        *) proxy=$val ;;
      esac
      ;;
    -e|--enterprise|-c|--checksum|--tsh-pkg)
      # on their own these switch the setting on; true|false may follow
      if ! $has_val; then
        val=true
        if [ $# -ge 2 ] && is_bool "$2"; then
          val=$2
          shift
        fi
      fi
      is_bool "$val" || usage_error "$opt takes true or false, not '$val'"
      case $opt in
        -e|--enterprise) enterprise=$val; edition_set=true ;;
        -c|--checksum) checksum=$val ;;
        *) installtshpkg=$val ;;
      esac
      ;;
    -i|--interactive)
      # "-i true|false" is the older install-the-tsh-pkg option
      if [ "$opt" = -i ] && { $has_val || { [ $# -ge 2 ] && is_bool "$2"; }; }; then
        if ! $has_val; then
          val=$2
          shift
        fi
        is_bool "$val" || usage_error "-i takes true or false, not '$val'"
        installtshpkg=$val
      else
        $has_val && usage_error "$opt doesn't take a value"
        set_mode interactive
      fi
      ;;
    --community|--oss|--no-checksum|--skip-checksum|--no-tsh-pkg|--check|-n|--dry-run)
      $has_val && usage_error "$opt doesn't take a value"
      case $opt in
        --community|--oss) enterprise=false; edition_set=true ;;
        --no-checksum|--skip-checksum) checksum=false ;;
        --no-tsh-pkg) installtshpkg=false ;;
        --check) set_mode check ;;
        *) dry_run=true ;;
      esac
      ;;
    --)
      shift
      [ $# -eq 0 ] || usage_error "unexpected argument: $1"
      break
      ;;
    -*)
      usage_error "unknown option: $opt"
      ;;
    *)
      usage_error "unexpected argument: $opt"
      ;;
  esac
  shift
done

if [ -n "$mode" ]; then
  [ -z "$version" ] || usage_error "--$mode picks the version for you, so leave out --version"
elif [ -n "$version" ] && [ -n "$proxy" ]; then
  usage_error "use --version or --proxy, not both"
elif [ -n "$version" ] || [ -n "$proxy" ]; then
  mode=install
elif [ -t 0 ] && [ -t 1 ]; then
  ask answer "No version given. Check your installed Teleport and see the upgrades available? [Y/n] "
  case $answer in
    [nN]*)
      echo ""
      usage
      exit 0
      ;;
  esac
  mode=interactive
else
  usage >&2
  exit 1
fi

if [ "$mode" = interactive ] && ! [ -t 0 ]; then
  die "--interactive needs a terminal. Use --check to only print the upgrades available."
fi

for BINARY in curl shasum; do
  check_exists "$BINARY" || die "$BINARY must be installed, it was not found"
done

# Everything downloaded goes here, and it's removed however the script ends.
tmproot=${TMPDIR:-/tmp}
WORKDIR=$(mktemp -d "${tmproot%/}/installtelmac.XXXXXX") || die "couldn't create a temporary directory in $tmproot"
trap 'rm -rf "$WORKDIR"' EXIT
trap 'echo ""; exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Downloads
# ---------------------------------------------------------------------------

# a hint for a curl exit code, or nothing
curl_hint() {
  case $1 in
    5|6) echo "check the host name, DNS and your network connection" ;;
    7) echo "the server refused the connection or can't be reached" ;;
    18|56) echo "the connection dropped part way through" ;;
    23) echo "couldn't write the file; check free disk space" ;;
    35|51|53|54|58|59|60|77|80|83|90|91)
      echo "TLS problem: the certificate may not be trusted, or something on the network is intercepting HTTPS" ;;
  esac
}

# a readable reason for a failed curl, from the message it wrote to
# $WORKDIR/curl.err plus a hint
curl_reason() {
  local msg hint
  msg=$(sed -n 's/^curl: ([0-9]*) //p' "$WORKDIR/curl.err" 2>/dev/null | tail -1)
  [ -n "$msg" ] || msg="curl exit code $1"
  hint=$(curl_hint "$1")
  if [ -n "$hint" ]; then
    echo "$msg ($hint)"
  else
    echo "$msg"
  fi
}

# http_get URL FILE [MAX_SECONDS]: fetch a small file, retrying transient
# failures. On failure returns 1 and sets HTTP_ERROR, plus HTTP_CODE when
# the server answered with an error status.
http_get() {
  local rc
  HTTP_ERROR=""
  : > "$WORKDIR/curl.err"
  HTTP_CODE=$(curl -sS -L --connect-timeout 10 --max-time "${3:-30}" --retry 2 --retry-delay 1 \
    -o "$2" -w '%{http_code}' "$1" 2>"$WORKDIR/curl.err")
  rc=$?
  if [ $rc -ne 0 ]; then
    HTTP_CODE=""
    HTTP_ERROR=$(curl_reason $rc)
    return 1
  fi
  case $HTTP_CODE in
    2??) return 0 ;;
  esac
  HTTP_ERROR="HTTP $HTTP_CODE"
  return 1
}

# the first N printable characters of a file, for error messages
file_start() {
  head -c "${2:-80}" "$1" 2>/dev/null | tr '\r\n\t' '   ' | tr -cd '[:print:]'
}

# ---------------------------------------------------------------------------
# Versions
# ---------------------------------------------------------------------------

# v18.11.16 -> 18.11.16
normalize_version() {
  local v=${1#v}
  echo "${v#V}"
}

is_version() {
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]
}

# a published release, not an rc, alpha or dev build
is_stable() {
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

major_of() {
  echo "${1%%.*}"
}

# 18.11.16 -> 18.11
minor_of() {
  echo "$1" | cut -d. -f1,2
}

# 18.11.16 -> 18011016, ignoring any -rc/-dev suffix, so versions compare as numbers
ver_num() {
  local IFS=.
  set -- ${1%%-*}
  echo $(( 10#$1 * 1000000 + 10#$2 * 1000 + 10#$3 ))
}

# newer_than A B: true if version A is newer than B. A pre-release such as
# 19.0.3-rc.1 or 19.0.3-dev is older than 19.0.3 itself.
newer_than() {
  local a b
  [ -n "$1" ] && [ -n "$2" ] || return 1
  a=$(ver_num "$1")
  b=$(ver_num "$2")
  [ "$a" -gt "$b" ] && return 0
  [ "$a" -lt "$b" ] && return 1
  # same numbers: only a release beats a pre-release
  [ "$1" = "${1%%-*}" ] && [ "$2" != "${2%%-*}" ]
}

# the newest of the versions given, ignoring empty ones
newest_of() {
  local best="" v
  for v in "$@"; do
    [ -n "$v" ] || continue
    if [ -z "$best" ] || newer_than "$v" "$best"; then
      best=$v
    fi
  done
  echo "$best"
}

# pull a version out of "Teleport Enterprise v18.11.16 git:..."
extract_version() {
  printf '%s\n' "$1" | LC_ALL=C grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[-.0-9A-Za-z]*' | head -1 | sed 's/^v//'
}

# Reads the release list from the download page. Sets RELEASES (stable
# versions, one per line, oldest first), LATEST and SUPPORTED_MAJORS
# (e.g. "19 18"). On failure returns 1 and sets RELEASES_ERROR.
fetch_releases() {
  local page=$WORKDIR/download.html flat meta versions_json page_latest found nm majors
  RELEASES=""
  LATEST=""
  SUPPORTED_MAJORS=""
  RELEASES_ERROR=""

  if ! http_get "$RELEASES_URL" "$page" 30; then
    case $HTTP_CODE in
      403|429|503)
        RELEASES_ERROR="$RELEASES_URL answered $HTTP_ERROR. The site may be rate limiting or blocking scripted requests; try again later." ;;
      ?*)
        RELEASES_ERROR="$RELEASES_URL answered $HTTP_ERROR." ;;
      *)
        RELEASES_ERROR="couldn't download $RELEASES_URL: $HTTP_ERROR." ;;
    esac
    return 1
  fi
  if [ ! -s "$page" ]; then
    RELEASES_ERROR="$RELEASES_URL returned an empty page."
    return 1
  fi

  # The data is minified JSON in the page, but don't rely on it being on one line.
  flat=$(tr '\r\n\t' '   ' < "$page")
  meta=$(printf '%s' "$flat" | LC_ALL=C grep -oE "\"versionMetadata\"$S:$S\{($S\"[A-Za-z]+\"$S:$S(\{[^}]*\}|\[[^]]*\]|\"[^\"]*\")$S,?)+$S\}" | head -1)
  if [ -z "$meta" ]; then
    if printf '%s' "$flat" | LC_ALL=C grep -q 'versionMetadata'; then
      RELEASES_ERROR="couldn't parse the release list on $RELEASES_URL: its versionMetadata isn't in the format this script expects. The page may have changed."
    elif printf '%s' "$flat" | LC_ALL=C grep -q '__NEXT_DATA__'; then
      RELEASES_ERROR="couldn't find the release list on $RELEASES_URL: the page no longer has the versionMetadata data this script reads. The page may have changed."
    else
      RELEASES_ERROR="$RELEASES_URL doesn't look like the Teleport download page (it starts: $(file_start "$page" 60)). A proxy, VPN or captive portal may have answered instead."
    fi
    return 1
  fi

  versions_json=$(printf '%s' "$meta" | LC_ALL=C grep -oE "\"versions\"$S:$S\{[^}]*\}" | head -1)
  if [ -z "$versions_json" ]; then
    RELEASES_ERROR="couldn't parse the release list on $RELEASES_URL: versionMetadata has no versions."
    return 1
  fi
  RELEASES=$(printf '%s' "$versions_json" | LC_ALL=C grep -oE '"[0-9]+\.[0-9]+\.[0-9]+"' | tr -d '"' | sort -u -t. -k1,1n -k2,2n -k3,3n)
  if [ -z "$RELEASES" ]; then
    RELEASES_ERROR="couldn't parse the release list on $RELEASES_URL: its versions list has no release versions in it."
    return 1
  fi
  LATEST=$(printf '%s\n' "$RELEASES" | tail -1)

  page_latest=$(printf '%s' "$meta" | LC_ALL=C grep -oE "\"latest\"$S:$S\"[^\"]*\"" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  if [ -n "$page_latest" ] && [ "$page_latest" != "$LATEST" ]; then
    warn "the download page says the latest release is $page_latest, but the newest version it lists is $LATEST. Using $LATEST."
  fi

  # keep only supported majors that have releases in the list
  majors=$(printf '%s\n' "$RELEASES" | cut -d. -f1 | sort -un | tr '\n' ' ')
  found=$(printf '%s' "$meta" | LC_ALL=C grep -oE "\"supportedMajors\"$S:$S\[[^]]*\]" | head -1 | LC_ALL=C grep -oE '[0-9]+')
  for nm in $found; do
    case " $majors" in
      *" $nm "*) SUPPORTED_MAJORS="${SUPPORTED_MAJORS:+$SUPPORTED_MAJORS }$nm" ;;
      *) warn "the download page lists v$nm as supported, but has no v$nm releases. Ignoring it." ;;
    esac
  done
  if [ -z "$SUPPORTED_MAJORS" ]; then
    warn "the download page doesn't say which major versions are supported, so every newer major is listed."
  fi
  return 0
}

# newest release starting with a prefix: "18" or "18.11"
latest_in() {
  printf '%s\n' "$RELEASES" | LC_ALL=C grep -E "^${1//./\\.}\." | tail -1
}

is_supported_major() {
  [ -z "$SUPPORTED_MAJORS" ] && return 0
  case " $SUPPORTED_MAJORS " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# Sets INSTALLED_VERSION, INSTALLED_EDITION and TSH_VERSION, the versions of
# tsh.app and tctl.app (TSH_APP_VERSION, TCTL_APP_VERSION), and
# NEWEST_INSTALLED, the newest of them. Each is empty if missing.
detect_installed() {
  local line
  INSTALLED_VERSION=""
  INSTALLED_EDITION=""
  TSH_VERSION=""
  TSH_APP_VERSION=$(app_version "$APPS_DIR/tsh.app")
  TCTL_APP_VERSION=$(app_version "$APPS_DIR/tctl.app")
  if check_exists teleport; then
    line=$(teleport version 2>/dev/null | head -1)
    INSTALLED_VERSION=$(extract_version "$line")
    if [ -n "$INSTALLED_VERSION" ]; then
      case $line in
        *Enterprise*) INSTALLED_EDITION=enterprise ;;
        *) INSTALLED_EDITION=community ;;
      esac
    else
      warn "found $(command -v teleport) but couldn't read its version, so it's ignored."
    fi
  fi
  if check_exists tsh; then
    # --client skips contacting the proxy; older tsh doesn't have it
    line=$(tsh version --client 2>/dev/null | head -1)
    [ -n "$line" ] || line=$(tsh version 2>/dev/null | head -1)
    TSH_VERSION=$(extract_version "$line")
    if [ -z "$TSH_VERSION" ]; then
      warn "found $(command -v tsh) but couldn't read its version, so it's ignored."
    fi
  fi
  NEWEST_INSTALLED=$(newest_of "$INSTALLED_VERSION" "$TSH_VERSION" "$TSH_APP_VERSION" "$TCTL_APP_VERSION")
}

# the version of an app bundle such as tsh.app, or nothing
app_version() {
  local v
  [ -d "$1" ] || return 0
  v=$(defaults read "$1/Contents/Info" CFBundleShortVersionString 2>/dev/null)
  v=$(normalize_version "$v")
  if is_version "$v"; then
    echo "$v"
  else
    warn "found $1 but couldn't read its version, so it's ignored."
  fi
}

# downgrade_error VERSION: stop, because VERSION is older than what's installed
downgrade_error() {
  {
    echo "$PROG: can't install $1: $NEWEST_INSTALLED is installed, and the macOS installer can't downgrade Teleport."
    echo "To install an older version, uninstall Teleport first ($UNINSTALL_DOCS):"
    echo "  sudo rm -f /usr/local/bin/tbot /usr/local/bin/tctl /usr/local/bin/teleport /usr/local/bin/tsh /usr/local/bin/fdpass-teleport /usr/local/bin/teleport-update"
    echo "  sudo rm -rf $APPS_DIR/tsh.app $APPS_DIR/tctl.app"
    echo "then run $PROG again."
  } >&2
  exit 1
}

# https://teleport.example.com:443/ -> teleport.example.com:443
normalize_proxy() {
  local p=${1#https://}
  p=${p#http://}
  p=${p%%,*}
  echo "${p%%/*}"
}

# proxy_version PROXY: sets PROXY_VERSION to the version the proxy reports at
# /webapi/find. On failure returns 1 and sets PROXY_ERROR.
proxy_version() {
  local host url ver
  PROXY_VERSION=""
  PROXY_ERROR=""
  host=$(normalize_proxy "$1")
  if [ -z "$host" ]; then
    PROXY_ERROR="'$1' isn't a proxy address"
    return 1
  fi
  url="https://$host/webapi/find"
  if ! http_get "$url" "$WORKDIR/find.json" 15; then
    case $HTTP_CODE in
      404) PROXY_ERROR="$url answered HTTP 404. Is $host a Teleport proxy?" ;;
      ?*) PROXY_ERROR="$url answered $HTTP_ERROR." ;;
      *) PROXY_ERROR="couldn't reach $url: $HTTP_ERROR" ;;
    esac
    return 1
  fi
  ver=$(tr '\r\n' '  ' < "$WORKDIR/find.json" | LC_ALL=C grep -oE "\"server_version\"$S:$S\"[^\"]*\"" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  if [ -z "$ver" ]; then
    PROXY_ERROR="$url didn't return a Teleport version (it starts: $(file_start "$WORKDIR/find.json" 60)). Is $host a Teleport proxy?"
    return 1
  fi
  ver=$(normalize_version "$ver")
  if ! is_version "$ver"; then
    PROXY_ERROR="$url returned a version this script doesn't understand: '$ver'"
    return 1
  fi
  PROXY_VERSION=$ver
}

# the proxy tsh would use: $TELEPORT_PROXY, then the current tsh profile
default_proxy() {
  if [ -n "$TELEPORT_PROXY" ]; then
    normalize_proxy "$TELEPORT_PROXY"
  elif [ -s "$HOME/.tsh/current-profile" ]; then
    head -1 "$HOME/.tsh/current-profile"
  fi
}

edition_name() {
  if [ "$enterprise" = true ]; then
    echo "Teleport Enterprise"
  else
    echo "Teleport Community Edition"
  fi
}

# ---------------------------------------------------------------------------
# Upgrade options
# ---------------------------------------------------------------------------

# build_options CURRENT CLUSTER_VERSION
# Fills OPT_V (versions) and OPT_L (labels), oldest first, and sets REC (the
# recommended version, empty if none) and REC_INDEX (its 1-based menu
# number). Options are the latest patch of the current minor, the latest
# release of the current major, the latest of each newer supported major,
# and the release that matches the cluster. All are newer than CURRENT.
build_options() {
  local cur=$1 cluster_ver=$2 cands="" cm="" m="" minor="" v label nm majors merged
  OPT_V=()
  OPT_L=()
  REC=""
  REC_INDEX=""
  [ -n "$cluster_ver" ] && cm=$(major_of "$cluster_ver")

  if [ -n "$cur" ]; then
    m=$(major_of "$cur")
    minor=$(minor_of "$cur")
    v=$(latest_in "$minor")
    if newer_than "$v" "$cur"; then
      cands="$cands$v|latest patch for $minor"$'\n'
    fi
    v=$(latest_in "$m")
    if newer_than "$v" "$cur" && [ "$(minor_of "$v")" != "$minor" ]; then
      cands="$cands$v|latest v$m release"$'\n'
    fi
  fi

  # newer majors: the supported ones, plus the cluster's
  majors=$(for nm in $SUPPORTED_MAJORS $cm; do echo "$nm"; done | sort -un)
  [ -z "$SUPPORTED_MAJORS" ] && majors=$(printf '%s\n' "$RELEASES" | cut -d. -f1 | sort -un)
  for nm in $majors; do
    if [ -n "$m" ] && [ "$nm" -le "$m" ]; then
      continue
    fi
    v=$(latest_in "$nm")
    [ -n "$v" ] || continue
    if [ -n "$cur" ]; then
      label="newest v$nm (major upgrade)"
    else
      label="newest v$nm"
    fi
    if [ -n "$cm" ] && [ "$nm" -gt "$cm" ]; then
      label="$label, newer than your cluster, so upgrade the cluster first"
    fi
    cands="$cands$v|$label"$'\n'
  done

  # The release that matches the cluster, if it's an upgrade. The macOS
  # installer can't downgrade, so nothing older than what's installed is
  # offered. CLUSTER_POS is behind, same or ahead: where the installed
  # version stands against the cluster's release.
  CLUSTER_POS=""
  if [ -n "$cluster_ver" ]; then
    if is_stable "$cluster_ver"; then
      v=$cluster_ver
      label="matches your cluster"
    else
      # dev and rc builds aren't on the CDN
      v=$(latest_in "$cm")
      label="newest release in your cluster's major (v$cm)"
    fi
    if [ -n "$v" ]; then
      if [ -z "$cur" ] || newer_than "$v" "$cur"; then
        CLUSTER_POS=behind
        REC=$v
        cands="$cands$v|$label"$'\n'
      elif newer_than "$cur" "$v"; then
        CLUSTER_POS=ahead
      else
        CLUSTER_POS=same
      fi
    fi
  fi

  if [ -z "$REC" ] && [ -z "$CLUSTER_POS" ]; then
    if [ -z "$cur" ]; then
      REC=$LATEST
    elif is_supported_major "$m"; then
      REC=$(latest_in "$m")
    else
      # the oldest supported major that's newer than the installed one
      for nm in $(for v in $SUPPORTED_MAJORS; do echo "$v"; done | sort -n); do
        if [ "$nm" -gt "$m" ]; then
          REC=$(latest_in "$nm")
          break
        fi
      done
    fi
    # only ever recommend an upgrade
    if [ -n "$cur" ] && ! newer_than "$REC" "$cur"; then
      REC=""
    fi
  fi

  # one line per version, labels joined, oldest first
  merged=$(printf '%s' "$cands" | awk -F'|' 'NF {
      if ($1 in lab) { lab[$1] = lab[$1] "; " $2 } else { lab[$1] = $2; order[++n] = $1 }
    } END { for (i = 1; i <= n; i++) print order[i] "|" lab[order[i]] }' |
    sort -t. -k1,1n -k2,2n -k3,3n)

  while IFS='|' read -r v label; do
    [ -n "$v" ] || continue
    OPT_V+=("$v")
    if [ "$v" = "$REC" ]; then
      label="$label  <- recommended"
      REC_INDEX=${#OPT_V[@]}
    fi
    OPT_L+=("$label")
  done <<EOF
$merged
EOF
}

# show_versions: the installed version, the cluster and the upgrades
# available. Sets CUR, CLUSTER_VER and RELEASES_OK (false when the release
# list couldn't be read; interactive mode then asks for a version).
show_versions() {
  local cluster="" answer supported="" i nm has_major=false

  detect_installed
  # upgrades are measured from the newest installed piece, since the
  # installer can't take any of them backwards
  CUR=$NEWEST_INSTALLED
  CLUSTER_VER=""
  if ! $edition_set && [ -n "$INSTALLED_EDITION" ]; then
    if [ "$INSTALLED_EDITION" = enterprise ]; then
      enterprise=true
    else
      enterprise=false
    fi
  fi

  if [ -n "$INSTALLED_VERSION" ]; then
    if [ "$INSTALLED_EDITION" = enterprise ]; then
      echo "Installed:  Teleport Enterprise $INSTALLED_VERSION"
    else
      echo "Installed:  Teleport Community Edition $INSTALLED_VERSION"
    fi
    if [ -n "$TSH_VERSION" ] && [ "$TSH_VERSION" != "$INSTALLED_VERSION" ]; then
      echo "            tsh is $TSH_VERSION"
    fi
  elif [ -n "$TSH_VERSION" ]; then
    echo "Installed:  tsh $TSH_VERSION (no teleport binary found)"
  elif [ -n "$CUR" ]; then
    echo "Installed:  no teleport or tsh found on your PATH"
  else
    echo "Installed:  Teleport isn't installed"
  fi
  if [ -n "$TSH_APP_VERSION" ] && [ "$TSH_APP_VERSION" != "${INSTALLED_VERSION:-$TSH_VERSION}" ]; then
    echo "            $APPS_DIR/tsh.app is $TSH_APP_VERSION"
  fi
  if [ -n "$TCTL_APP_VERSION" ] && [ "$TCTL_APP_VERSION" != "${INSTALLED_VERSION:-$TSH_VERSION}" ]; then
    echo "            $APPS_DIR/tctl.app is $TCTL_APP_VERSION"
  fi

  echo "Checking $RELEASES_URL for releases..."
  RELEASES_OK=true
  if fetch_releases; then
    for nm in $SUPPORTED_MAJORS; do
      supported="${supported:+$supported, }v$nm"
    done
    echo "Releases:   newest is $LATEST${supported:+; Teleport supports $supported}"
  else
    [ "$mode" = check ] && die "$RELEASES_ERROR"
    RELEASES_OK=false
    echo "$PROG: $RELEASES_ERROR" >&2
    echo "Without the release list there are no recommendations, but you can still enter a version."
  fi

  if [ -n "$proxy" ]; then
    cluster=$proxy
  else
    cluster=$(default_proxy)
    if [ "$mode" = interactive ]; then
      if [ -n "$cluster" ]; then
        ask answer "Cluster to compare with [$cluster] (Enter to use it, 'none' to skip, or another proxy): "
      else
        ask answer "Teleport proxy to compare with, e.g. teleport.example.com (Enter to skip): "
      fi
      case $answer in
        "") ;;
        none|n|no|-) cluster="" ;;
        *) cluster=$answer ;;
      esac
    fi
  fi
  while [ -n "$cluster" ]; do
    if proxy_version "$cluster"; then
      CLUSTER_VER=$PROXY_VERSION
      echo "Cluster:    $cluster runs $CLUSTER_VER"
      break
    fi
    echo "Cluster:    $PROXY_ERROR"
    if [ "$mode" != interactive ]; then
      echo "            Carrying on without the cluster's version."
      break
    fi
    ask cluster "Another proxy to compare with (Enter to carry on without one): "
  done

  [ "$RELEASES_OK" = true ] || return 0

  build_options "$CUR" "$CLUSTER_VER"

  echo ""
  if [ -n "$CUR" ] && ! is_supported_major "$(major_of "$CUR")"; then
    echo "Teleport no longer supports v$(major_of "$CUR")."
    echo ""
  fi
  if [ ${#OPT_V[@]} -eq 0 ]; then
    case $CLUSTER_POS in
      ahead) echo "Nothing to upgrade: $CUR is installed and your cluster runs $CLUSTER_VER." ;;
      same) echo "Nothing to upgrade: $CUR is the newest release for your cluster." ;;
      *) echo "Nothing to upgrade: $CUR is the newest release." ;;
    esac
    return 0
  fi

  if [ -n "$CUR" ]; then
    echo "Upgrades for $(edition_name) $CUR:"
  else
    echo "Versions of $(edition_name) to install:"
  fi
  i=0
  while [ $i -lt ${#OPT_V[@]} ]; do
    printf '  %d) %-9s %s\n' $((i + 1)) "${OPT_V[$i]}" "${OPT_L[$i]}"
    case ${OPT_L[$i]} in
      *"major upgrade"*) has_major=true ;;
    esac
    i=$((i + 1))
  done
  case $CLUSTER_POS in
    ahead)
      echo ""
      echo "Nothing is recommended: $CUR is already past your cluster's $CLUSTER_VER."
      ;;
    same)
      echo ""
      echo "Nothing is recommended: $CUR already matches your cluster."
      ;;
  esac
  if $has_major; then
    echo ""
    echo "tsh and tctl can be one major version older than the cluster, but not newer."
    if [ -z "$CLUSTER_VER" ]; then
      echo "Check your cluster's version before a major upgrade, or pass --proxy."
    fi
  fi
  return 0
}

# ask_version [DEFAULT]: ask for a version to install and set PICKED. q, or
# Enter with no default, quits.
ask_version() {
  local def=$1 v example=${LATEST:-${CUR:-18.11.16}}
  while :; do
    if [ -n "$def" ]; then
      ask v "Version to install [$def] (q to quit): "
    else
      ask v "Version to install, e.g. $example (q to quit): "
    fi
    v=${v:-$def}
    case $v in
      ""|q|Q|quit) exit 0 ;;
    esac
    v=$(normalize_version "$v")
    if ! is_version "$v"; then
      echo "'$v' isn't a Teleport version, expected something like 18.11.16"
      continue
    fi
    if [ -n "$CUR" ] && newer_than "$CUR" "$v"; then
      echo "$v is older than the installed $CUR, and the macOS installer can't downgrade Teleport. Enter $CUR or newer."
      continue
    fi
    break
  done
  if [ "$RELEASES_OK" = true ] && ! printf '%s\n' "$RELEASES" | grep -qxF "$v"; then
    echo "Note: $v isn't in the list of published releases; the CDN check will confirm whether it exists."
  fi
  PICKED=$v
}

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------

# checkurl URL DESCRIPTION: check a package exists on the CDN
checkurl() {
  local code rc
  : > "$WORKDIR/curl.err"
  code=$(curl -sS -I -L --connect-timeout 10 --max-time 30 --retry 2 --retry-delay 1 \
    -o /dev/null -w '%{http_code}' "$1" 2>"$WORKDIR/curl.err")
  rc=$?
  [ $rc -eq 0 ] || die "couldn't check $1: $(curl_reason $rc)"
  case $code in
    200) ;;
    403|404) die "$1 doesn't exist (HTTP $code). $2. Check version" ;;
    *) die "$1 answered HTTP $code. $2." ;;
  esac
  echo "Confirmed URL $1. $2."
}

# fetch_checksum URL DESCRIPTION: fetch a .sha256 file and set SIG to the
# checksum in it
fetch_checksum() {
  local file=$WORKDIR/checksum
  if ! http_get "$1" "$file" 30; then
    case $HTTP_CODE in
      403|404) die "$1 doesn't exist (HTTP $HTTP_CODE). $2. Check version" ;;
      ?*) die "$1 answered $HTTP_ERROR. $2." ;;
      *) die "couldn't download $1: $HTTP_ERROR" ;;
    esac
  fi
  SIG=$(awk '{ print $1; exit }' "$file" | tr 'A-F' 'a-f')
  [[ $SIG =~ ^[0-9a-f]{64}$ ]] || die "$1 doesn't contain a SHA-256 checksum (it starts: $(file_start "$file" 80))"
  echo "Confirmed $1. $2."
}

# install_pkg PKG DESCRIPTION EXPECTED_SHA256
install_pkg() {
  local pkg=$1 desc=$2 sig=$3 file=$WORKDIR/$1 file_sig rc hint
  echo "Downloading $desc pkg to $WORKDIR"
  # give up on a download that stays under 1 KB/s for a minute
  curl -fL --progress-bar --connect-timeout 15 --retry 3 --retry-delay 2 \
    --speed-limit 1024 --speed-time 60 -o "$file" "$CDN_URL/$pkg"
  rc=$?
  if [ $rc -ne 0 ]; then
    case $rc in
      22) die "couldn't download $CDN_URL/$pkg: the CDN returned an error (see above)" ;;
      28) die "couldn't download $CDN_URL/$pkg: it stalled or timed out" ;;
    esac
    hint=$(curl_hint $rc)
    die "couldn't download $CDN_URL/$pkg: curl exit code $rc${hint:+, $hint} (see above)"
  fi
  [ -s "$file" ] || die "the download of $CDN_URL/$pkg is empty"

  if [ "$checksum" = true ]; then
    file_sig=$(shasum -a 256 "$file" | awk '{ print $1 }')
    [ -n "$file_sig" ] || die "couldn't work out the checksum of $file"
    if [ "$sig" != "$file_sig" ]; then
      echo "Mismatch in checksums for $pkg" >&2
      echo "Expected:  $sig" >&2
      echo "File:      $file_sig" >&2
      die "not installing $pkg: the download doesn't match its published checksum"
    fi
    echo "Checksum confirmed"
  fi
  echo "Install $desc: sudo installer -pkg $file -target /"
  sudo installer -pkg "$file" -target / || die "installer failed for $pkg"
}

install_version() {
  local v=$1 ent="" tshpkg=$installtshpkg tel_pkg tsh_pkg tel_sig="" tsh_sig=""
  [ "$enterprise" = true ] && ent=-ent
  # from v17 the Teleport pkg includes the signed tsh
  if [ "$(major_of "$v")" -ge 17 ]; then
    tshpkg=false
  fi
  tel_pkg="teleport$ent-$v.pkg"
  tsh_pkg="tsh-$v.pkg"

  # The installer won't replace tsh.app or tctl.app with an older version,
  # so an older install would leave the newer tsh in place.
  detect_installed
  if [ -n "$NEWEST_INSTALLED" ] && newer_than "$NEWEST_INSTALLED" "$v"; then
    downgrade_error "$v"
  fi

  echo "Validating files for install"
  if [ "$checksum" = true ]; then
    fetch_checksum "$CDN_URL/$tel_pkg.sha256" "Used for confirming Teleport checksum"
    tel_sig=$SIG
    if [ "$tshpkg" = true ]; then
      fetch_checksum "$CDN_URL/$tsh_pkg.sha256" "Used for confirming tsh checksum"
      tsh_sig=$SIG
    fi
  else
    echo "Skipping confirming checksum"
  fi
  checkurl "$CDN_URL/$tel_pkg" "Teleport package"
  if [ "$tshpkg" = true ]; then
    checkurl "$CDN_URL/$tsh_pkg" "tsh install package"
  fi

  if [ "$dry_run" = true ]; then
    echo ""
    echo "Dry run, so nothing was downloaded or installed. A real run would:"
    echo "  download $CDN_URL/$tel_pkg"
    echo "  sudo installer -pkg $tel_pkg -target /"
    if [ "$tshpkg" = true ]; then
      echo "  download $CDN_URL/$tsh_pkg"
      echo "  sudo installer -pkg $tsh_pkg -target /"
    fi
    return 0
  fi

  install_pkg "$tel_pkg" "Teleport $v" "$tel_sig"
  echo "Teleport version available:"
  teleport version

  if [ "$tshpkg" = true ]; then
    install_pkg "$tsh_pkg" "Teleport tsh $v" "$tsh_sig"
  fi

  echo " "
  echo "Version confirmation"
  tsh version
  echo " "
  echo "Confirm Touch ID enabled"
  tsh touchid diag

  echo " "
  echo "Successful install. Removing pkg files"
  rm -f "$WORKDIR"/*.pkg

  echo "Install complete of version: $v!"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

case $mode in
  install)
    if [ -n "$proxy" ]; then
      echo "Proxy is $proxy"
      proxy_version "$proxy" || die "$PROXY_ERROR"
      version=$PROXY_VERSION
      echo "Installing to match $proxy version $version enterprise version: $enterprise"
      if ! is_stable "$version"; then
        echo "Note: $version isn't a published release, so it's probably not on the CDN."
        echo "Run '$PROG --interactive --proxy $proxy' to pick the closest release."
      fi
    else
      version=$(normalize_version "$version")
      is_version "$version" || usage_error "'$version' isn't a Teleport version, expected something like 18.11.16"
      echo "Installing version $version enterprise version: $enterprise"
    fi
    install_version "$version"
    ;;

  check)
    show_versions
    ;;

  interactive)
    show_versions
    echo ""
    PICKED=""
    if [ "$RELEASES_OK" = true ]; then
      echo "  m) enter a version"
      echo "  q) quit"
      default=${REC_INDEX:-q}
      while [ -z "$PICKED" ]; do
        ask choice "Choose [$default]: "
        choice=${choice:-$default}
        case $choice in
          q|Q|quit)
            exit 0
            ;;
          m|M)
            ask_version ""
            ;;
          *[!0-9]*)
            echo "Pick a number from the list, m or q."
            ;;
          *)
            if [ "$choice" -ge 1 ] && [ "$choice" -le ${#OPT_V[@]} ]; then
              PICKED=${OPT_V[$((choice - 1))]}
            else
              echo "Pick a number from the list, m or q."
            fi
            ;;
        esac
      done
    else
      # no release list: offer the cluster's version if it's a release and
      # an upgrade
      default=""
      if is_stable "$CLUSTER_VER" && { [ -z "$CUR" ] || newer_than "$CLUSTER_VER" "$CUR"; }; then
        default=$CLUSTER_VER
      fi
      ask_version "$default"
    fi

    if [ "$dry_run" = true ]; then
      prompt="Check $(edition_name) $PICKED (dry run, nothing is installed)? [Y/n] "
    else
      prompt="Install $(edition_name) $PICKED? The installer runs with sudo. [Y/n] "
    fi
    ask answer "$prompt"
    case $answer in
      [nN]*) exit 0 ;;
    esac
    echo ""
    install_version "$PICKED"
    ;;
esac
