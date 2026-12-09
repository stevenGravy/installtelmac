#!/bin/bash
# installtelmac.sh: install Teleport's macOS packages from cdn.teleport.dev.
# See README at https://github.com/stevenGravy/installtelmac
#
# Works with the bash 3.2 that ships with macOS: no associative arrays,
# mapfile or ${var,,}.

# Use the system copies of curl, grep, shasum and installer.
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH

PROG=$(basename "$0")
CDN_URL=https://cdn.teleport.dev
# The download page embeds the official list of releases, grouped by major
# version. GitHub releases and tags lag behind it, so they aren't used.
RELEASES_URL=https://goteleport.com/download/

enterprise=true
edition_set=false
checksum=true
installtshpkg=true
proxy=""
version=""
mode=""          # install, interactive or check
dry_run=false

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

Installing a .pkg needs sudo.
EOF
}

die() {
  echo "$PROG: $*" >&2
  exit 1
}

usage_error() {
  echo "$PROG: $*" >&2
  echo "Run '$PROG --help' for usage." >&2
  exit 2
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
  read -r -p "No version given. Check your installed Teleport and see the upgrades available? [Y/n] " answer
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

newer_than() {
  [ -n "$1" ] && [ -n "$2" ] && [ "$(ver_num "$1")" -gt "$(ver_num "$2")" ]
}

# pull a version out of "Teleport Enterprise v18.11.16 git:..."
extract_version() {
  printf '%s\n' "$1" | LC_ALL=C grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[-.0-9A-Za-z]*' | head -1 | sed 's/^v//'
}

# Sets RELEASES (stable versions, one per line, oldest first), LATEST and
# SUPPORTED_MAJORS (e.g. "19 18").
fetch_releases() {
  local page meta
  page=$(curl -fsSL --max-time 30 "$RELEASES_URL" 2>/dev/null) || return 1
  meta=$(printf '%s' "$page" | LC_ALL=C grep -oE '"versionMetadata":\{("[A-Za-z]+":(\{[^}]*\}|\[[^]]*\]|"[^"]*"),?)+\}' | head -1)
  [ -n "$meta" ] || return 1
  LATEST=$(printf '%s' "$meta" | LC_ALL=C grep -oE '"latest":"[^"]*"' | cut -d'"' -f4)
  SUPPORTED_MAJORS=$(printf '%s' "$meta" | LC_ALL=C grep -oE '"supportedMajors":\[[^]]*\]' | LC_ALL=C grep -oE '[0-9]+' | tr '\n' ' ')
  SUPPORTED_MAJORS=${SUPPORTED_MAJORS% }
  RELEASES=$(printf '%s' "$meta" | LC_ALL=C grep -oE '"[0-9]+\.[0-9]+\.[0-9]+"' | tr -d '"' | sort -u -t. -k1,1n -k2,2n -k3,3n)
  [ -n "$RELEASES" ]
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

# Sets INSTALLED_VERSION, INSTALLED_EDITION and TSH_VERSION, empty if missing.
detect_installed() {
  local line
  INSTALLED_VERSION=""
  INSTALLED_EDITION=""
  TSH_VERSION=""
  if check_exists teleport; then
    line=$(teleport version 2>/dev/null | head -1)
    INSTALLED_VERSION=$(extract_version "$line")
    if [ -n "$INSTALLED_VERSION" ]; then
      case $line in
        *Enterprise*) INSTALLED_EDITION=enterprise ;;
        *) INSTALLED_EDITION=community ;;
      esac
    fi
  fi
  if check_exists tsh; then
    # --client skips contacting the proxy; older tsh doesn't have it
    line=$(tsh version --client 2>/dev/null | head -1)
    [ -n "$line" ] || line=$(tsh version 2>/dev/null | head -1)
    TSH_VERSION=$(extract_version "$line")
  fi
}

# https://teleport.example.com:443/ -> teleport.example.com:443
normalize_proxy() {
  local p=${1#https://}
  p=${p#http://}
  p=${p%%,*}
  echo "${p%%/*}"
}

# the version a proxy reports at /webapi/find
proxy_version() {
  local json ver
  json=$(curl -fsS --max-time 15 "https://$(normalize_proxy "$1")/webapi/find" 2>/dev/null) || return 1
  ver=$(printf '%s' "$json" | LC_ALL=C grep -oE '"server_version": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  [ -n "$ver" ] || return 1
  echo "$ver"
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
# recommended version) and REC_INDEX (its 1-based menu number, empty if
# it isn't an upgrade). Options are the latest patch of the current minor,
# the latest release of the current major, the latest of each newer
# supported major, and the release that matches the cluster.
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
      REC=$v
      if [ "$v" != "$cur" ]; then
        if [ -n "$cur" ] && newer_than "$cur" "$v"; then
          label="$label (older than what's installed)"
        fi
        cands="$cands$v|$label"$'\n'
      fi
    fi
  fi

  if [ -z "$REC" ]; then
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

# show_versions: the installed version, the cluster and the upgrades available
show_versions() {
  local cur cluster_ver="" cluster="" answer supported="" i nm has_major=false

  detect_installed
  cur=${INSTALLED_VERSION:-$TSH_VERSION}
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
  else
    echo "Installed:  Teleport isn't installed"
  fi

  echo "Checking $RELEASES_URL for releases..."
  fetch_releases || die "couldn't read the list of Teleport releases from $RELEASES_URL. Use --version to install a specific version."
  for nm in $SUPPORTED_MAJORS; do
    supported="${supported:+$supported, }v$nm"
  done
  echo "Releases:   newest is $LATEST${supported:+; Teleport supports $supported}"

  if [ -n "$proxy" ]; then
    cluster=$proxy
  else
    cluster=$(default_proxy)
    if [ "$mode" = interactive ]; then
      if [ -n "$cluster" ]; then
        read -r -p "Cluster to compare with [$cluster] (Enter to use it, 'none' to skip, or another proxy): " answer
      else
        read -r -p "Teleport proxy to compare with, e.g. teleport.example.com (Enter to skip): " answer
      fi
      case $answer in
        "") ;;
        none|n|no|-) cluster="" ;;
        *) cluster=$answer ;;
      esac
    fi
  fi
  if [ -n "$cluster" ]; then
    if cluster_ver=$(proxy_version "$cluster"); then
      echo "Cluster:    $cluster runs $cluster_ver"
    else
      echo "Cluster:    couldn't reach https://$(normalize_proxy "$cluster")/webapi/find, so it's left out"
      cluster_ver=""
    fi
  fi

  build_options "$cur" "$cluster_ver"

  echo ""
  if [ -n "$cur" ] && ! is_supported_major "$(major_of "$cur")"; then
    echo "Teleport no longer supports v$(major_of "$cur")."
    echo ""
  fi
  if [ ${#OPT_V[@]} -eq 0 ]; then
    if [ -n "$cluster_ver" ]; then
      echo "Nothing to upgrade: $cur is the newest release for your cluster."
    else
      echo "Nothing to upgrade: $cur is the newest release."
    fi
    return 0
  fi

  if [ -n "$cur" ]; then
    echo "Upgrades for $(edition_name) $cur:"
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
  if [ -n "$REC" ] && [ -z "$REC_INDEX" ] && [ "$REC" = "$cur" ]; then
    echo ""
    echo "$cur is already the recommended version."
  fi
  if $has_major; then
    echo ""
    echo "tsh and tctl can be one major version older than the cluster, but not newer."
    if [ -z "$cluster_ver" ]; then
      echo "Check your cluster's version before a major upgrade, or pass --proxy."
    fi
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------

# check a package exists on the CDN
checkurl() {
  local code
  code=$(curl -sI -o /dev/null -w '%{http_code}' "$1")
  [ "$code" = 200 ] || die "$1 unavailable (HTTP $code). $2. Check version"
  echo "Confirmed URL $1. $2."
}

# fetch a .sha256 file and set SIG to the checksum in it
fetch_checksum() {
  SIG=$(curl -fsS "$1" 2>/dev/null | awk '{ print $1; exit }')
  [[ $SIG =~ ^[0-9a-f]{64}$ ]] || die "$1 unavailable. $2. Check version"
  echo "Confirmed $1. $2."
}

# install_pkg PKG DESCRIPTION EXPECTED_SHA256
install_pkg() {
  local pkg=$1 desc=$2 sig=$3 file_sig
  echo "Downloading $desc pkg to $WORKDIR"
  curl -fL --progress-bar -o "$WORKDIR/$pkg" "$CDN_URL/$pkg" || die "download failed: $CDN_URL/$pkg"
  if [ "$checksum" = true ]; then
    file_sig=$(shasum -a 256 "$WORKDIR/$pkg" | awk '{ print $1 }')
    if [ "$sig" != "$file_sig" ]; then
      echo "Mismatch in checksums for $pkg" >&2
      echo "Expected:  $sig" >&2
      echo "File:      $file_sig" >&2
      exit 1
    fi
    echo "Checksum confirmed"
  fi
  echo "Install $desc: sudo installer -pkg $WORKDIR/$pkg -target /"
  sudo installer -pkg "$WORKDIR/$pkg" -target / || die "installer failed for $pkg"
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

  WORKDIR=$(mktemp -d) || die "couldn't create a temporary directory"
  trap 'rm -rf "$WORKDIR"' EXIT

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
  rm -rf "$WORKDIR"

  echo "Install complete of version: $v!"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

case $mode in
  install)
    if [ -n "$proxy" ]; then
      echo "Proxy is $proxy"
      version=$(proxy_version "$proxy") || die "couldn't read the Teleport version from https://$(normalize_proxy "$proxy")/webapi/find"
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
    detected_cur=${INSTALLED_VERSION:-$TSH_VERSION}
    echo ""
    echo "  m) enter a version"
    echo "  q) quit"
    if [ -n "$REC_INDEX" ]; then
      default=$REC_INDEX
    else
      default=q
    fi
    while :; do
      read -r -p "Choose [$default]: " choice
      choice=${choice:-$default}
      case $choice in
        q|Q|quit)
          exit 0
          ;;
        m|M)
          read -r -p "Version to install: " picked
          picked=$(normalize_version "$picked")
          if ! is_version "$picked"; then
            echo "'$picked' isn't a Teleport version, expected something like 18.11.16"
            continue
          fi
          if ! printf '%s\n' "$RELEASES" | grep -qxF "$picked"; then
            echo "Note: $picked isn't in the list of published releases; the CDN check will confirm whether it exists."
          fi
          break
          ;;
        *[!0-9]*|"")
          echo "Pick a number from the list, m or q."
          ;;
        *)
          if [ "$choice" -ge 1 ] && [ "$choice" -le ${#OPT_V[@]} ]; then
            picked=${OPT_V[$((choice - 1))]}
            break
          fi
          echo "Pick a number from the list, m or q."
          ;;
      esac
    done

    if [ -n "$detected_cur" ] && newer_than "$detected_cur" "$picked"; then
      echo "Note: $picked is older than the installed $detected_cur, so this is a downgrade."
    fi
    if [ "$dry_run" = true ]; then
      prompt="Check $(edition_name) $picked (dry run, nothing is installed)? [Y/n] "
    else
      prompt="Install $(edition_name) $picked? The installer runs with sudo. [Y/n] "
    fi
    read -r -p "$prompt" answer
    case $answer in
      [nN]*) exit 0 ;;
    esac
    echo ""
    install_version "$picked"
    ;;
esac
