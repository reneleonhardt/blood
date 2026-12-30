#!/bin/sh
# The installation path must protect private directories from replacement.
# For releases predating the bootstrap command, use v0.0.30's install.sh.
set -eu

die() { printf 'blood-install: %s\n' "$*" >&2; exit 1; }

# Snapshot the opened regular file. One extra byte detects growth.
copy_local_input() (
  kind=$1 source_path=$2 dest_path=$3 limit=$4
  exec 3< "$source_path" || die "cannot open $kind: $source_path"
  [ -f /dev/fd/3 ] || die "$kind must be a regular file: $source_path"
  if [ "$system_os" = Darwin ]; then set -- /usr/bin/stat -Lf %z; else set -- stat -Lc %s; fi
  size=$("$@" /dev/fd/3) || die "cannot inspect $kind: $source_path"
  case "$size" in ''|*[!0-9]*) die "invalid $kind size: $source_path" ;; esac
  [ "$size" -le "$limit" ] || die "$kind exceeds maximum size of $limit bytes: $source_path"
  # Copy full MiB blocks in bulk, leaving the bounded tail to head.
  block=1048576
  {
    if [ "$size" -ge "$block" ]; then dd bs=$block count=$((size / block)) 2>/dev/null; fi &&
      head -c "$((size % block + 1))"
  } <&3 > "$dest_path" || die "failed to copy $kind: $source_path"
  sizes=$("$@" /dev/fd/3 "$dest_path") || die "cannot inspect $kind snapshot"
  [ "$sizes" = "$size
$size" ] || die "$kind changed size while copying: $source_path"
)

# Only the checksum list may use latest. Pin the archive to the selected tag.
fetch() {
  file=$1 limit=$4
  if [ -n "$2" ]; then copy_local_input "$3" "$2" "$work_tmp/$file" "$limit"; return; fi
  printf 'Downloading %s from %s...\n' "$file" "$repo"
  case "$ver" in
    latest) route=latest/download; set -- ;;
    *) route="download/v$ver"; set -- "v$ver" ;;
  esac
  if command -v curl >/dev/null 2>&1 && curl -q --proto '=https' --tlsv1.2 --max-redirs 5 \
    -fsSL --connect-timeout 30 --max-time 600 --max-filesize "$limit" --retry 3 --retry-delay 2 \
    -o "$work_tmp/$file" -- "https://github.com/$repo/releases/$route/$file"; then return; fi
  rm -f "$work_tmp/$file"
  gh release download "$@" -R "$repo" -p "$file" --dir "$work_tmp" ||
    die "could not download $file from $repo ($ver)"
}

segment='(0|[1-9][0-9]*)'
version_pattern="^${segment}[.]${segment}[.]$segment$"

select_archive() {
  LC_ALL=C awk -v host="$host" -v want="$ver" -v pattern="$version_pattern" '
    { sub(/\r$/, "") }
    length {
      digest = tolower(substr($0, 1, 64))
      if (length < 67 || digest ~ /[^0-9a-f]/ || substr($0, 65, 2) !~ /^ [ *]$/) exit 1
      version = substr($0, 67); sub(/^\.\//, "", version)
      if (!sub(/^blood-/, "", version) || !sub("-" host "[.]tar[.]gz$", "", version)) next
      if (version !~ pattern || (want != "latest" && want != version)) next
      entry = version " " digest
      if (found != "" && found != entry) exit 1
      found = entry
    }
    END { if (!found) exit 1; print found }
  ' "$work_tmp/SHA256SUMS.txt" || die "missing, malformed or conflicting checksums for $host ($ver)"
}

extract_bootstrap() {
  # Use 1 MiB records for both GNU tar extractions without requiring -b on other hosts.
  export TAR_OPTIONS=--blocking-factor=2048
  tar_src=$archive_path tar_z=z input=archive
  if command -v gzip >/dev/null 2>&1; then
    tar_src="$work_tmp/archive.tar" tar_z="" input=tar
    gzip -dc < "$archive_path" > "$tar_src" || die "failed to unpack archive: $archive_name"
    rm -f -- "$archive_path"
  fi
  tar -t"${tar_z}"f "$tar_src" > "$work_tmp/names" || die "cannot list $archive_name"
  tar -tv"${tar_z}"f "$tar_src" > "$work_tmp/types" || die "cannot inspect $archive_name"
  member=$(LC_ALL=C awk '
    FILENAME == ARGV[1] { if (!/^[-d]/) exit 1; next }
    {
      name = $0; gsub(/\\/, "/", name)
      if (name ~ /^(\/|[A-Za-z]:)/ || name ~ /(^|\/)\.\.(\/|$)/) exit 1
      sub(/^\.\//, "", name)
      if (name == "blood") { member = $0; count++ }
      if (name == "std-store/sysroot.k2") store++
    }
    END { if (count != 1 || store != 1) exit 1; print member }
  ' "$work_tmp/types" "$work_tmp/names") || die "unsafe or incomplete release archive: $archive_name"
  tar -xO"${tar_z}"f "$tar_src" "$member" > "$work_tmp/blood" || die "cannot extract blood from $archive_name"
  [ -s "$work_tmp/blood" ] || die "missing or empty blood executable"
}

main() {
  ver="${BLOOD_VERSION:-latest}" repo="${BLOOD_TOOLCHAIN_REPO:-${BLOOD_RELEASE_REPO:-anomalyco/blood}}"
  root="${BLOOD_HOME:-}" local_archive="" local_sums="" mode=default

  while [ $# -gt 0 ]; do
    case "$1" in
      --version) [ $# -ge 2 ] || die "--version requires a value"; ver=$2; shift 2 ;;
      --repo) [ $# -ge 2 ] || die "--repo requires a value"; repo=$2; shift 2 ;;
      --root) [ -n "${2:-}" ] || die "--root requires a directory"; root=$2; shift 2 ;;
      --archive) [ -n "${2:-}" ] || die "--archive requires a file"; local_archive=$2; shift 2 ;;
      --checksums) [ -n "${2:-}" ] || die "--checksums requires a file"; local_sums=$2; shift 2 ;;
      --no-default) mode=install; shift ;;
      -h|--help)
        printf '%s\n' "Usage: install.sh [--version X.Y.Z|latest] [--repo OWNER/REPO] [--root DIR] [--no-default]" \
          "Defaults: $ver from $repo into ${root:-\$HOME/.blood}. --no-default leaves default and bin unchanged." \
          "Automatic toolchain selection still uses \$HOME/.blood when --root or BLOOD_HOME is set." \
          "Offline: --version X.Y.Z --archive FILE (.tar.gz, max 512 MiB) --checksums FILE (SHA256SUMS.txt, max 1 MiB)"
        exit 0 ;;
      *) die "unknown option: $1 (run with --help)" ;;
    esac
  done

  if [ -n "$local_archive" ] || [ -n "$local_sums" ]; then
    if [ "$ver" = latest ] || [ ! -f "$local_archive" ] || [ ! -f "$local_sums" ]; then
      die "offline installation requires --version X.Y.Z, --archive FILE and --checksums FILE"
    fi
  fi

  case "$repo" in
    *..*|/*|*/|*/*/*|*[!A-Za-z0-9._/-]*) die "invalid repository '$repo'" ;;
    */*) ;;
    *) die "expected owner/repo" ;;
  esac
  if [ "$ver" != latest ]; then
    ver=${ver#v}
    VERSION="$ver" LC_ALL=C awk -v pattern="$version_pattern" 'BEGIN { exit !(ENVIRON["VERSION"] ~ pattern) }' ||
      die "invalid version '$ver': expected X.Y.Z"
  fi
  case "$(uname -sm)" in
    "Darwin arm64") host=macos-arm64 ;;
    "Linux x86_64") host=linux-x86_64 ;;
    "Linux aarch64") host=linux-arm64 ;;
    *) die "no prebuilt Blood toolchain for this host (supported: macOS arm64, Linux x86_64, Linux arm64)" ;;
  esac

  # Stage on the destination filesystem, without creating an unverified install.
  caller_dir=$(pwd -P)
  base=${root:-${HOME:?set HOME or pass --root}/.blood}
  case "$base" in /*) ;; *) base=$caller_dir/$base ;; esac
  case "$base/" in */../*) die "toolchain root must not contain '..'" ;; esac
  dest=$base
  while [ "$base" != / ]; do
    case "$base" in */|*/.) ;; *) if [ -e "$base" ] || [ -L "$base" ]; then break; fi ;; esac
    base=${base%/*}; base=${base:-/}
  done
  [ -d "$base" ] || die "not a directory: $base"
  # Resolve a trusted ancestor once for both staging and publication, never the root.
  if [ -L "$base" ]; then
    [ ! -d "$dest" ] || die "refusing symlinked root '$dest'"
    suffix=${dest#"$base"}
    base=$(CDPATH='' cd -P -- "$base" && printf '%s/' "$PWD")
    root=${base%/}$suffix
  fi
  install_umask=$(umask); umask 077
  work_tmp=$(mktemp -d "$base/blood-install.XXXXXX")
  trap 'rmdir -- "$work_tmp" 2>/dev/null || :' EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM
  # A Darwin ACL can grant access even to a mode-0700 directory.
  system_os=$(command -p uname -s)
  if [ "$system_os" = Darwin ]; then
    /bin/chmod -N "$work_tmp"
    /bin/chmod 0700 "$work_tmp"
    [ "$(/usr/bin/stat -f '%u:%Lp' "$work_tmp")" = "$(id -u):700" ] || die "temporary directory must be private"
  fi
  first_entry=$(find -P "$work_tmp" -mindepth 1 -maxdepth 1 -print -quit)
  [ -z "$first_entry" ] || die "temporary directory is not empty"
  trap 'rm -rf -- "$work_tmp"' EXIT

  fetch SHA256SUMS.txt "$local_sums" checksums 1048576
  entry=$(select_archive)
  ver=${entry% *} expected=${entry#* }
  archive_name="blood-$ver-$host.tar.gz"
  archive_path="$work_tmp/$archive_name"
  fetch "$archive_name" "$local_archive" archive 536870912
  if command -v sha256sum >/dev/null 2>&1; then set -- sha256sum; else set -- shasum -a 256; fi
  actual=$("$@" < "$archive_path")
  [ "${actual%% *}" = "$expected" ] || die "SHA-256 mismatch for $archive_name"
  extract_bootstrap
  chmod 0700 "$work_tmp/blood"
  umask "$install_umask"
  (
    CDPATH='' cd -P -- "$work_tmp"
    private_dir=$(pwd -P)
    set -- /usr/bin/env -i PATH=/usr/bin:/bin HOME="$private_dir" TMPDIR="$private_dir" TAR_OPTIONS="$TAR_OPTIONS" \
      BLOOD_TOOLCHAIN=local BLOOD_TOOLCHAIN_AUTO=0 BLOOD_CALLS=off BLOOD_TOOLCHAIN_REPO="$repo" "$private_dir/blood"
    version=$("$@" --version) || die "blood --version failed (exit $?)"
    case "$version" in "blood $ver"|"blood $ver "*) ;; *) die "expected blood $ver, got: $version" ;; esac
    "$@" toolchain bootstrap -- "$ver" "$root" "$private_dir" "$mode" "${HOME:-}" "$caller_dir" "${PATH:-}" "$input"
  )
}

main "$@"
