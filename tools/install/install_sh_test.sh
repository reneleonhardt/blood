#!/bin/sh
# Self-contained offline tests for tools/install/install.sh (POSIX sh).
set -eu
unset BLOOD_VERSION BLOOD_TOOLCHAIN_REPO BLOOD_RELEASE_REPO BLOOD_HOME

SCRIPT_DIR=$(CDPATH="" cd -- "$(dirname -- "$0")" && pwd)
INSTALLER="$SCRIPT_DIR/install.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/blood-install-test.XXXXXX")
cleanup() {
  [ -n "$tmp" ] || return 0
  find -P "$tmp" -type d -exec chmod u+w {} + 2>/dev/null || :
  rm -rf "$tmp"
}
trap cleanup EXIT
tmp_phys=$(CDPATH='' cd -P -- "$tmp" && pwd -P)
tmp=$tmp_phys
TMPDIR=$tmp; export TMPDIR

host_platform=$(uname -sm)
case "$host_platform" in
  "Darwin arm64") host=macos-arm64 ;;
  "Linux x86_64") host=linux-x86_64 ;;
  "Linux aarch64") host=linux-arm64 ;;
  *) echo "skip: unsupported host $host_platform"; exit 0 ;;
esac

sha_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# With a freshly built compiler, exercise the real handoff and activation offline.
if [ "$#" -gt 0 ]; then
  mkdir -p "$tmp/home" "$tmp/release/std-store"
  ln -s "$tmp/home" "$tmp/linked home"
  HOME="$tmp/linked home"; export HOME
  compiler=$1
  cp "$compiler" "$tmp/release/blood"
  printf 'k2\n' > "$tmp/release/std-store/sysroot.k2"
  compiler_version=$(BLOOD_TOOLCHAIN=local "$compiler" --version)
  version=${compiler_version#blood }; version=${version%% *}
  archive="blood-$version-$host.tar.gz"
  tar -cf "$tmp/${archive%.gz}" -C "$tmp/release" blood std-store
  gzip -1n "$tmp/${archive%.gz}"
  digest=$(sha_of "$tmp/$archive")
  printf '%s  %s\n' "$digest" "$archive" > "$tmp/SHA256SUMS.txt"
  set -- --version "$version" --archive "$tmp/$archive" --checksums "$tmp/SHA256SUMS.txt"
  for pass in install reinstall; do
    echo "Testing $pass of blood $version with a symlinked HOME"
    sh "$INSTALLER" "$@"
    [ "$(readlink "$HOME/.blood/default")" = "toolchains/v$version" ]
    [ "$(cat "$HOME/.blood/default/.archive-sha256")" = "$digest" ]
    [ "$(cat "$HOME/.blood/default/.source-repo")" = anomalyco/blood ]
    cmp "$compiler" "$HOME/.blood/bin/blood"
    BLOOD_TOOLCHAIN=local "$HOME/.blood/bin/blood" --version
  done
  # The printed command must select this binary even with a different version pinned.
  side="$tmp/user's \$HOME"
  mkdir -p "$side" "$HOME/.local/bin"
  touch "$HOME/.local/bin/blood"
  ln -s toolchains/v0.0.1 "$side/default"
  out=$(sh "$INSTALLER" "$@" --no-default --root "$side")
  [ "$(readlink "$side/default")" = toolchains/v0.0.1 ]
  [ ! -e "$side/bin" ]
  case "$out" in *"may shadow"*|*"export PATH="*) exit 1 ;; esac
  hint=$(printf '%s\n' "$out" | tail -n 1)
  direct=$(BLOOD_OFFLINE=1 BLOOD_TOOLCHAIN=0.0.1 sh -c "$hint --version")
  [ "$direct" = "$compiler_version" ]
  exit 0
fi

# Write an executable fake curl at $1 that parses -o and the URL, then runs the body from stdin.
# Pass --log-args as $2 to append raw argv (one per line, ending with ---) to $TEST_LOG first.
write_fake_curl() {
  {
    printf '#!/bin/sh\n'
    if [ "${2:-}" = "--log-args" ]; then
      cat <<'CURL_LOG'
for a in "$@"; do
  printf '%s\n' "$a"
done >> "$TEST_LOG"
printf '%s\n' '---' >> "$TEST_LOG"
CURL_LOG
    fi
    cat <<'CURL_ARGS'
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w|--proto|--connect-timeout|--max-time|--retry|--retry-delay|--max-redirs) shift 2 ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
CURL_ARGS
    cat
  } > "$1"
  chmod +x "$1"
}

# The fake compiler records the handoff. No other archive member may be unpacked.
mkdir -p "$tmp/p99/std-store"
cat > "$tmp/p99/blood" <<'STUB'
#!/bin/sh
set -eu
if [ "$1" = --version ]; then echo "blood 0.0.99 (fixture)"; exit 0; fi
[ "$#" = 11 ] && [ "$1 $2 $3" = "toolchain bootstrap --" ] || exit 91
shift
[ "$HOME" = "$5" ] && [ "$TMPDIR" = "$5" ] && [ "$(pwd -P)" = "$5" ] || exit 92
[ "$BLOOD_TOOLCHAIN" = local ] && [ "$BLOOD_TOOLCHAIN_AUTO" = 0 ] || exit 93
[ "$TAR_OPTIONS" = --blocking-factor=2048 ] || exit 93
[ "${10}" = tar ] && [ -f "$5/archive.tar" ] && [ -f "$5/SHA256SUMS.txt" ] || exit 94
for file in "$5"/*.tar.gz; do [ ! -e "$file" ] || exit 94; done
[ ! -e "$5/std-store" ] && [ ! -e "$5/blood-dev" ] || exit 94
[ "$6" = default ] || [ "$6" = install ] || exit 95
[ -n "$9" ] && [ "$PATH" = /usr/bin:/bin ] || exit 96
case "$4" in
  "") marker=$7 ;;
  /*) marker=$4 ;;
  *) marker=$8 ;;
esac
mkdir -p "$marker"
printf '%s %s %s %s\n' "$3" "$BLOOD_TOOLCHAIN_REPO" "$6" "$4" > "$marker/handoff"
STUB
printf 'k2\n' > "$tmp/p99/std-store/sysroot.k2"
: > "$tmp/p99/blood-dev"
chmod +x "$tmp/p99/blood" "$tmp/p99/blood-dev"
arch99="$tmp/blood-0.0.99-$host.tar.gz"
tar -czf "$arch99" -C "$tmp/p99" blood blood-dev std-store
sha99=$(sha_of "$arch99")

printf '%s  blood-0.0.99-%s.tar.gz\n' "$sha99" "$host" > "$tmp/SHA256SUMS.txt"

fake_home="$tmp/home"
mkdir -p "$fake_home/.local/bin"
printf '#!/bin/sh\necho GUARD\nexit 77\n' > "$fake_home/.local/bin/blood"
chmod +x "$fake_home/.local/bin/blood"

# Tampered checksum fails closed before creating toolchains dir
printf '0000000000000000000000000000000000000000000000000000000000000000  blood-0.0.99-%s.tar.gz\n' "$host" > "$tmp/BADSUMS.txt"
if HOME="$fake_home" sh "$INSTALLER" --version 0.0.99 --archive "$arch99" --checksums "$tmp/BADSUMS.txt" >/dev/null 2>&1; then
  echo "FAIL: tampered checksum succeeded" >&2; exit 1
fi
[ ! -e "$fake_home/.blood/toolchains/v0.0.99" ] || { echo "FAIL: left target on bad checksum" >&2; exit 1; }

# An existing compiler cannot replace explicit release verification.
cached="$fake_home/.blood/toolchains/v0.0.99"
mkdir -p "$cached"
cp "$tmp/p99/blood" "$cached/blood"
if HOME="$fake_home" sh "$INSTALLER" --version 0.0.99 --archive "$arch99" --checksums "$tmp/BADSUMS.txt" >/dev/null 2>&1; then
  echo "FAIL: skipped verification on rerun" >&2; exit 1
fi
rm -rf "$fake_home/.blood"

# Conflicting checksum fails closed and leaves no target
printf '%s  blood-0.0.99-%s.tar.gz\n%s  blood-0.0.99-%s.tar.gz\n' "$sha99" "$host" "1111111111111111111111111111111111111111111111111111111111111111" "$host" > "$tmp/CONFLICT.txt"
if HOME="$fake_home" sh "$INSTALLER" --version 0.0.99 --archive "$arch99" --checksums "$tmp/CONFLICT.txt" >/dev/null 2>&1; then
  echo "FAIL: conflicting checksum succeeded" >&2; exit 1
fi
[ ! -e "$fake_home/.blood/toolchains/v0.0.99" ] || { echo "FAIL: left target on conflicting checksum" >&2; exit 1; }

ln -s "$tmp/home" "$tmp/root-link"
if HOME="$fake_home" sh "$INSTALLER" --root "$tmp/root-link/." --version 0.0.99 --archive "$arch99" --checksums "$tmp/SHA256SUMS.txt" 2>/dev/null; then
  echo "FAIL: accepted symlinked root" >&2; exit 1
fi

# The private workspace follows the installation even with an unusable TMPDIR.
TMPDIR="$tmp/missing" HOME="$fake_home" sh "$INSTALLER" --version 0.0.99 --archive "$arch99" --checksums "$tmp/SHA256SUMS.txt" >/dev/null
[ "$(cat "$fake_home/handoff")" = "0.0.99 anomalyco/blood default " ]
[ ! -e "$fake_home/.blood/toolchains" ] && [ ! -e "$fake_home/.blood/bin" ] || exit 1
# A backslash in the staging path makes GNU sha256sum escape filename output.
caller="$tmp/caller\\dir"
mkdir "$caller"
(cd "$caller" && HOME="$fake_home" TAR_OPTIONS=--exclude=blood sh "$INSTALLER" --version 0.0.99 --repo example-org/blood \
  --root 'custom root' --no-default --archive "$arch99" --checksums "$tmp/SHA256SUMS.txt")
[ "$(cat "$caller/handoff")" = "0.0.99 example-org/blood install custom root" ]

reject_fixture() {
  diagnostic=$1
  shift
  tar -czf "$tmp/fail.tar.gz" -C "$tmp/p99" "$@"
  printf '%s  blood-0.0.99-%s.tar.gz\n' "$(sha_of "$tmp/fail.tar.gz")" "$host" > "$tmp/fail.txt"
  rc=0
  err=$(HOME="$fake_home" sh "$INSTALLER" --version 0.0.99 --archive "$tmp/fail.tar.gz" --checksums "$tmp/fail.txt" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] || ! printf '%s\n' "$err" | grep -qF "$diagnostic"; then
    echo "FAIL: expected $diagnostic, got exit $rc: $err" >&2; exit 1
  fi
  [ -z "$(find "$tmp" -name 'blood-install.*')" ]
}
printf '#!/bin/sh\nexit 42\n' > "$tmp/p99/blood"
reject_fixture 'incomplete release archive' blood
reject_fixture 'incomplete release archive' blood blood std-store
ln -s blood "$tmp/p99/alias"
reject_fixture 'unsafe or incomplete' blood std-store alias
reject_fixture 'failed (exit 42)' blood std-store
printf '#!/bin/sh\necho "blood 0.0.98"\n' > "$tmp/p99/blood"
reject_fixture 'expected blood 0.0.99' blood std-store
cat > "$tmp/p99/blood" <<'FAIL'
#!/bin/sh
if [ "$1" = --version ]; then echo "blood 0.0.99"; exit 0; fi
echo "bootstrap failed" >&2
exit 42
FAIL
reject_fixture 'bootstrap failed' blood std-store
[ "$rc" = 42 ]

# Invalid version rejected
if HOME="$fake_home" sh "$INSTALLER" --version "../evil" --archive "$arch99" --checksums "$tmp/SHA256SUMS.txt" >/dev/null 2>&1; then
  echo "FAIL: invalid version succeeded" >&2; exit 1
fi

# Symlinked blood entry in archive is rejected
mkdir -p "$tmp/sym/std-store"
ln -s /bin/sh "$tmp/sym/blood"
printf 'k2\n' > "$tmp/sym/std-store/sysroot.k2"
arch_sym="$tmp/blood-0.0.97-$host.tar.gz"
tar -czf "$arch_sym" -C "$tmp/sym" blood std-store
printf '%s  blood-0.0.97-%s.tar.gz\n' "$(sha_of "$arch_sym")" "$host" > "$tmp/SYMSUMS.txt"
if HOME="$fake_home" sh "$INSTALLER" --version 0.0.97 --archive "$arch_sym" --checksums "$tmp/SYMSUMS.txt" >/dev/null 2>&1; then exit 1; fi
[ ! -e "$fake_home/.blood/toolchains/v0.0.97" ] || { echo "FAIL: left target on symlink archive" >&2; exit 1; }

mkdir -p "$tmp/fallback"
write_fake_curl "$tmp/fallback/curl" <<'CURL'
: > "$HOME/curl-called"
exit 22
CURL
cat > "$tmp/fallback/gh" <<'GH'
#!/bin/sh
set -eu
[ "$1 $2" = "release download" ]
shift 2
case "$1" in
  -R) src=$TEST_SUMS ;;
  v0.0.99) src=$TEST_ARCH; shift ;;
  *) exit 1 ;;
esac
[ "$1 $2 $3 $5" = "-R example-org/blood -p --dir" ]
cp "$src" "$6/$4"
GH
chmod +x "$tmp/fallback/"*
reject_before_download() {
  if PATH="$tmp/fallback:$PATH" HOME="$fake_home" sh "$INSTALLER" "$@" >/dev/null 2>&1 || [ -e "$fake_home/curl-called" ]; then
    echo "FAIL: expected rejection before download: $*" >&2; exit 1
  fi
}
reject_before_download --archive ""
reject_before_download --checksums ""
reject_before_download --root ""
reject_before_download --root "$arch99/subdir"

# A single host must select one version and digest, even for latest.
fallback_install() {
  PATH="$tmp/fallback:$PATH" TEST_SUMS="$1" TEST_ARCH="$arch99" HOME="$fake_home" \
    sh "$INSTALLER" --repo example-org/blood --root "$2"
}
printf '%s *./blood-0.0.99-%s.tar.gz\r\n%s  UPGRADE.md\n' \
  "$(printf '%s' "$sha99" | tr 'a-f' 'A-F')" "$host" "$sha99" > "$tmp/mixed"
fallback_install "$tmp/mixed" "$tmp/gh-ok" >/dev/null
[ "$(cat "$tmp/gh-ok/handoff")" = "0.0.99 example-org/blood default $tmp/gh-ok" ]
cp "$tmp/SHA256SUMS.txt" "$tmp/ambiguous"
printf '%s  blood-0.0.100-%s.tar.gz\n' "$sha99" "$host" >> "$tmp/ambiguous"
if fallback_install "$tmp/ambiguous" "$tmp/gh-bad" >/dev/null 2>&1; then
  echo "FAIL: accepted multiple releases for the same host" >&2; exit 1
fi
[ ! -e "$tmp/gh-bad" ]
HOME="$fake_home" sh "$INSTALLER" --version v0.0.99 --archive "$arch99" \
  --checksums "$tmp/ambiguous" --root "$tmp/pinned" >/dev/null
[ "$(cat "$tmp/pinned/handoff")" = "0.0.99 anomalyco/blood default $tmp/pinned" ]

# SIGTERM during download exits 143 and cleans up dl_tmp blood-install.*
mkdir -p "$tmp/bin16" "$tmp/tmp16"
cat > "$tmp/bin16/curl" <<'CURL16'
#!/bin/sh
kill -TERM "$PPID"
exit 1
CURL16
cat > "$tmp/bin16/gh" <<'GH16'
#!/bin/sh
exit 1
GH16
chmod +x "$tmp/bin16/curl" "$tmp/bin16/gh"
rc16=0
PATH="$tmp/bin16:$PATH" TMPDIR="$tmp/tmp16" HOME="$fake_home" \
  sh "$INSTALLER" --version 0.0.99 --repo example-org/blood --root "$tmp/tmp16/r16" >/dev/null 2>&1 || rc16=$?
[ "$rc16" -eq 143 ] || { echo "FAIL: expected exit 143 on SIGTERM, got $rc16" >&2; exit 1; }
[ ! -e "$tmp/tmp16/r16/toolchains/v0.0.99" ] || { echo "FAIL: continued installing after SIGTERM" >&2; exit 1; }
leftover16=$(find "$tmp/tmp16" -name 'blood-install*')
[ -z "$leftover16" ] || { echo "FAIL: left download temp files after SIGTERM: $leftover16" >&2; exit 1; }

# Linux aarch64 maps to canonical linux-arm64 asset name
mkdir -p "$tmp/fake-uname-bin"
cat > "$tmp/fake-uname-bin/uname" <<'UNAME_EOF'
#!/bin/sh
case "$*" in
  -sm) printf 'Linux aarch64\n' ;;
  -s) printf 'Linux\n' ;;
  -m) printf 'aarch64\n' ;;
  *) exec /usr/bin/uname "$@" ;;
esac
UNAME_EOF
chmod +x "$tmp/fake-uname-bin/uname"
mkdir -p "$tmp/arm-fixture"
arch99_arm="$tmp/arm-fixture/blood-0.0.99-linux-arm64.tar.gz"
cp "$arch99" "$arch99_arm"
sha99_arm=$(sha_of "$arch99_arm")
printf '%s  blood-0.0.99-linux-arm64.tar.gz\n' "$sha99_arm" > "$tmp/arm-fixture/SHA256SUMS.txt"
PATH="$tmp/fake-uname-bin:$PATH" HOME="$fake_home" sh "$INSTALLER" --version 0.0.99 --root "$tmp/r24" --archive "$arch99_arm" --checksums "$tmp/arm-fixture/SHA256SUMS.txt" >/dev/null
[ -f "$tmp/r24/handoff" ] || { echo "FAIL: Linux aarch64 install failed" >&2; exit 1; }

# curl_fetch hardens every curl call (-q first, https-only proto, TLS 1.2, max-redirs 5, -- before URL)
mkdir -p "$tmp/bin25"
write_fake_curl "$tmp/bin25/curl" --log-args <<'CURL25'
if [ -n "${TEST_DOWNLOAD_ACLS:-}" ]; then
  case "$url" in
    */releases/download/*) ls -lde "$(dirname "$out")" >> "$TEST_DOWNLOAD_ACLS" ;;
  esac
fi
case "$url" in
  https://github.com/example-org/blood/releases/latest/download/SHA256SUMS.txt|*/releases/download/v0.0.99/SHA256SUMS.txt)
    cp "$TEST_SUMS" "$out"
    ;;
  */releases/download/v0.0.99/blood-0.0.99-*.tar.gz)
    cp "$TEST_ARCH" "$out"
    ;;
  *)
    echo "unexpected url: $url" >&2
    exit 1
    ;;
esac
CURL25
rm -f "$tmp/curl25.log"
PATH="$tmp/bin25:$PATH" TEST_LOG="$tmp/curl25.log" TEST_SUMS="$tmp/SHA256SUMS.txt" TEST_ARCH="$arch99" \
  HOME="$fake_home" sh "$INSTALLER" --repo example-org/blood --root "$tmp/r25" >/dev/null
[ -f "$tmp/r25/handoff" ] || { echo "FAIL: curl_fetch test install failed" >&2; exit 1; }
[ -f "$tmp/curl25.log" ] || { echo "FAIL: curl_fetch test recorded no curl calls" >&2; exit 1; }
awk '
function fail(msg) { printf "FAIL: curl_fetch call %d %s\n", calls + 1, msg > "/dev/stderr"; bad = 1 }
function check(   i, proto, redirs, tls) {
  if (n == 0) return
  if (a[1] != "-q") fail("first arg is not -q: " a[1])
  proto = 0; redirs = 0; tls = 0
  for (i = 1; i <= n; i++) {
    if (a[i] == "--proto" && a[i + 1] == "=https") proto = 1
    if (a[i] == "--tlsv1.2") tls = 1
    if (a[i] == "--max-redirs" && a[i + 1] == "5") redirs = 1
  }
  if (!proto) fail("missing --proto =https")
  if (!tls) fail("missing --tlsv1.2")
  if (!redirs) fail("missing --max-redirs 5")
  if (a[n - 1] != "--") fail("second-to-last arg is not --: " a[n - 1])
  if (a[n] !~ /^https:\/\//) fail("last arg is not an https URL: " a[n])
}
$0 == "---" { check(); calls++; n = 0; next }
{ a[++n] = $0 }
END {
  if (calls != 2) { printf "FAIL: expected 2 curl_fetch calls, got %d\n", calls > "/dev/stderr"; bad = 1 }
  exit bad
}
' "$tmp/curl25.log" || exit 1

# The shell decompresses once for the two inspections and extraction.
mkdir -p "$tmp/bin26" "$tmp/tmp26"
real_gzip=$(command -v gzip)
cat > "$tmp/bin26/gzip" <<GZIP26
#!/bin/sh
printf '%s\n' gzip >> "\$TEST_GZIP_LOG"
exec "$real_gzip" "\$@"
GZIP26
chmod +x "$tmp/bin26/gzip"
rc26=0
PATH="$tmp/bin26:$PATH" TMPDIR="$tmp/tmp26" TEST_GZIP_LOG="$tmp/gzip26.log" HOME="$fake_home" \
  sh "$INSTALLER" --version 0.0.99 --no-default --root "$tmp/tmp26/r26" --archive "$arch99" --checksums "$tmp/SHA256SUMS.txt" >/dev/null 2>&1 || rc26=$?
[ "$rc26" -eq 0 ] || { echo "FAIL: gzip-once install failed ($rc26)" >&2; exit 1; }
[ -f "$tmp/gzip26.log" ] || { echo "FAIL: gzip wrapper was not called" >&2; exit 1; }
gzip_calls26=$(wc -l < "$tmp/gzip26.log" | tr -d ' ')
[ "$gzip_calls26" = "1" ] || { echo "FAIL: expected gzip to be called once, got $gzip_calls26" >&2; exit 1; }
[ -f "$tmp/tmp26/r26/handoff" ]
leftover26=$(find "$tmp/tmp26" \( -name 'blood-tar*' -o -name 'blood-install*' \))
[ -z "$leftover26" ] || { echo "FAIL: left temp files after gzip-once install: $leftover26" >&2; exit 1; }

# A matching checksum cannot make corrupt gzip data unpackable.
mkdir -p "$tmp/corrupt27" "$tmp/tmp27"
arch_bad="$tmp/corrupt27/blood-0.0.95-$host.tar.gz"
printf 'not-a-gzip-stream' > "$arch_bad"
printf '%s  blood-0.0.95-%s.tar.gz\n' "$(sha_of "$arch_bad")" "$host" > "$tmp/corrupt27/SHA256SUMS.txt"
rc27=0
err27=$(TMPDIR="$tmp/tmp27" HOME="$fake_home" \
  sh "$INSTALLER" --version 0.0.95 --no-default --root "$tmp/tmp27/r27" --archive "$arch_bad" --checksums "$tmp/corrupt27/SHA256SUMS.txt" 2>&1) || rc27=$?
[ "$rc27" -ne 0 ] || { echo "FAIL: corrupt gzip archive succeeded" >&2; exit 1; }
printf '%s\n' "$err27" | grep -q "failed to unpack archive" || { echo "FAIL: missing unpack diagnostic: $err27" >&2; exit 1; }
leftover27=$(find "$tmp/tmp27" \( -name 'blood-tar*' -o -name 'blood-install*' \))
[ -z "$leftover27" ] || { echo "FAIL: left temp files after corrupt gzip: $leftover27" >&2; exit 1; }
[ ! -e "$tmp/tmp27/r27/toolchains/v0.0.95" ] || { echo "FAIL: left target on corrupt gzip" >&2; exit 1; }

# Replacing the caller's archive after hashing cannot change what is smoke-run or installed
mkdir -p "$tmp/bin35" "$tmp/tmp35" "$tmp/replacement35/std-store"
cat > "$tmp/replacement35/blood" <<'BLOOD35'
#!/bin/sh
: > "${0%/*}/.replacement-smoked"
echo "blood 0.0.99 (replacement)"
BLOOD35
chmod +x "$tmp/replacement35/blood"
printf 'k2\n' > "$tmp/replacement35/std-store/sysroot.k2"
replacement35="$tmp/replacement35.tar.gz"
tar -czf "$replacement35" -C "$tmp/replacement35" blood std-store
real_tar35=$(command -v tar)
if [ "$host" = macos-arm64 ]; then
  chmod +a 'everyone allow list,add_file,search,add_subdirectory,delete_child,file_inherit,directory_inherit,only_inherit' "$tmp/tmp35"
  cat > "$tmp/bin35/tar" <<'TAR35'
#!/bin/sh
set -eu
find "$TMPDIR" -mindepth 1 -exec ls -lde {} + >> "$TEST_TEMP_ACLS"
exec "$TEST_REAL_TAR" "$@"
TAR35
  chmod +x "$tmp/bin35/tar"
fi
source35="$tmp/local archive 35.tar.gz"
cp "$arch99" "$source35"
chmod 0666 "$source35"
if command -v sha256sum >/dev/null 2>&1; then hash35=sha256sum; else hash35=shasum; fi
real_hash35=$(command -v "$hash35")
cat > "$tmp/bin35/$hash35" <<'HASH35'
#!/bin/sh
set -eu
"$TEST_REAL_HASH" "$@"
cp "$TEST_REPLACEMENT" "$TEST_ARCHIVE.swap"
mv -f "$TEST_ARCHIVE.swap" "$TEST_ARCHIVE"
HASH35
chmod +x "$tmp/bin35/$hash35"
(umask 000; PATH="$tmp/bin35:$PATH" TMPDIR="$tmp/tmp35" HOME="$fake_home" \
  TEST_REAL_TAR="$real_tar35" TEST_TEMP_ACLS="$tmp/acl35.log" \
  TEST_REAL_HASH="$real_hash35" TEST_REPLACEMENT="$replacement35" TEST_ARCHIVE="$source35" \
  sh "$INSTALLER" --version 0.0.99 --no-default --root "$tmp/tmp35/r35" --archive "$source35" --checksums "$tmp/SHA256SUMS.txt" >/dev/null)
[ "$(sha_of "$source35")" = "$(sha_of "$replacement35")" ] || { echo "FAIL: caller's archive was not replaced" >&2; exit 1; }
[ "$(cat "$tmp/tmp35/r35/handoff")" = "0.0.99 anomalyco/blood install $tmp/tmp35/r35" ]
[ -z "$(find "$tmp/tmp35" -name 'blood-install.*')" ] || { echo "FAIL: left temporary files after archive swap" >&2; exit 1; }
if [ "$host" = macos-arm64 ]; then
  [ -s "$tmp/acl35.log" ] || { echo "FAIL: did not inspect temporary archive permissions" >&2; exit 1; }
  if grep -Eq '^[[:space:]]*[0-9]+:' "$tmp/acl35.log"; then
    echo "FAIL: temporary archive or derived tar files inherited ACLs" >&2; exit 1
  fi
fi

# Mocked downloads use one private directory before writing sums/archive and
# throughout post-hash archive inspection, even with inherited Darwin ACLs.
mkdir -p "$tmp/bin36" "$tmp/tmp36"
chmod 1777 "$tmp/tmp36"
acl36=""
if [ "$host" = macos-arm64 ]; then
  acl36="$tmp/acl36.log"
  chmod +a 'everyone allow list,add_file,search,add_subdirectory,delete_child,file_inherit,directory_inherit,only_inherit' "$tmp/tmp36"
fi
cat > "$tmp/bin36/$hash35" <<'HASH36'
#!/bin/sh
set -eu
"$TEST_REAL_HASH" "$@"
set -- "$TMPDIR"/blood-install.*/blood-*.tar.gz
archive=$1
workspace=${archive%/*}
printf '%s\n' "$workspace" > "$TEST_WORKSPACE"
if [ -n "$TEST_DOWNLOAD_ACLS" ]; then
  ls -lde "$workspace" "$archive" "$workspace/SHA256SUMS.txt" >> "$TEST_DOWNLOAD_ACLS"
fi
# The hook runs as the installer; model the external writer only when the
# fixture's known permissive ACL survived, or the directory is not mode 0700.
if [ -z "$(find -P "$workspace" -prune -perm 0700 -print)" ] ||
   { [ -n "$TEST_DOWNLOAD_ACLS" ] && grep -Eq '^[[:space:]]*[0-9]+:' "$TEST_DOWNLOAD_ACLS"; }; then
  cp "$TEST_REPLACEMENT" "$archive.swap"
  mv -f "$archive.swap" "$archive"
  printf '%s\n' replaced > "$TEST_SWAP_RESULT"
else
  printf '%s\n' private > "$TEST_SWAP_RESULT"
fi
HASH36
cat > "$tmp/bin36/tar" <<'TAR36'
#!/bin/sh
set -eu
workspace=$(cat "$TEST_WORKSPACE")
[ "$(find -P "$TMPDIR" -mindepth 1 -maxdepth 1 -print)" = "$workspace" ] || {
  echo "FAIL: download or derived tar files escaped private temp directory" >&2; exit 1
}
if [ -n "$TEST_DOWNLOAD_ACLS" ]; then
  find -P "$TMPDIR" -mindepth 1 -exec ls -lde {} + >> "$TEST_DOWNLOAD_ACLS"
fi
exec "$TEST_REAL_TAR" "$@"
TAR36
chmod +x "$tmp/bin36/$hash35" "$tmp/bin36/tar"
(umask 000; PATH="$tmp/bin36:$tmp/bin25:$PATH" TMPDIR="$tmp/tmp36" HOME="$fake_home" \
  TEST_LOG="$tmp/curl36.log" TEST_SUMS="$tmp/SHA256SUMS.txt" TEST_ARCH="$arch99" \
  TEST_REAL_HASH="$real_hash35" TEST_REAL_TAR="$real_tar35" TEST_REPLACEMENT="$replacement35" \
  TEST_DOWNLOAD_ACLS="$acl36" TEST_WORKSPACE="$tmp/workspace36" TEST_SWAP_RESULT="$tmp/swap36" \
  sh "$INSTALLER" --version 0.0.99 --repo example-org/blood --root "$tmp/tmp36/r36" --no-default >/dev/null)
[ "$(cat "$tmp/swap36")" = private ] || { echo "FAIL: downloaded archive exposed to post-hash replacement" >&2; exit 1; }
[ "$(cat "$tmp/tmp36/r36/handoff")" = "0.0.99 example-org/blood install $tmp/tmp36/r36" ]
[ -z "$(find "$tmp/tmp36" -name 'blood-install.*')" ] || { echo "FAIL: left downloaded temp files" >&2; exit 1; }
if [ -n "$acl36" ]; then
  [ -s "$acl36" ] || { echo "FAIL: did not inspect download permissions" >&2; exit 1; }
  if grep -Eq '^[[:space:]]*[0-9]+:' "$acl36"; then
    echo "FAIL: downloaded archive, sums or derived files inherited ACLs" >&2; exit 1
  fi
fi

# Swapping either local input to a device after the pathname checks must
# fail before copying. Limit output even if the original unbounded copy returns.
mkdir -p "$tmp/bin37" "$tmp/tmp37"
real_find37=$(command -v find)
cat > "$tmp/bin37/find" <<'FIND37'
#!/bin/sh
set -eu
case " $* " in
  *' -mindepth 1 -maxdepth 1 -print -quit '*)
    if [ ! -e "$TEST_SWAPPED" ]; then
      ln -sf /dev/zero "$TEST_INPUT"
      : > "$TEST_SWAPPED"
    fi
    ;;
esac
exec "$TEST_REAL_FIND" "$@"
FIND37
chmod +x "$tmp/bin37/find"
for kind in checksums archive; do
  archive37="$tmp/arch37-$kind"
  sums37="$tmp/sums37-$kind"
  cp "$arch99" "$archive37"
  cp "$tmp/SHA256SUMS.txt" "$sums37"
  input37=$archive37
  if [ "$kind" = checksums ]; then input37=$sums37; fi
  rc37=0
  err37=$(ulimit -f 1024; PATH="$tmp/bin37:$PATH" TMPDIR="$tmp/tmp37" HOME="$fake_home" \
    TEST_REAL_FIND="$real_find37" TEST_INPUT="$input37" TEST_SWAPPED="$tmp/swapped37-$kind" \
    sh "$INSTALLER" --version 0.0.99 --no-default --root "$tmp/tmp37/r37-$kind" --archive "$archive37" --checksums "$sums37" 2>&1) || rc37=$?
  if [ ! -e "$tmp/swapped37-$kind" ] || [ "$rc37" -eq 0 ] ||
    ! printf '%s\n' "$err37" | grep -qF "$kind must be a regular file"; then
    echo "FAIL: device $kind: $err37" >&2; exit 1
  fi
done
rmdir "$tmp/tmp37"

# The opened length bounds the copy, and a size change after the read is
# still rejected. Exercise both inputs, including all cleanup paths.
mkdir -p "$tmp/bin38" "$tmp/tmp38"
real_head38=$(command -v head)
cat > "$tmp/bin38/head" <<'HEAD38'
#!/bin/sh
set -eu
copy=0
if [ -f "$TEST_COUNT" ]; then IFS= read -r copy < "$TEST_COUNT"; fi
copy=$((copy + 1))
printf '%s\n' "$copy" > "$TEST_COUNT"
if [ "$copy" -ne "$TEST_COPY" ]; then exec "$TEST_REAL_HEAD" "$@"; fi
if [ "$TEST_CHANGE" = grow ]; then
  dd if=/dev/zero bs=65536 count=4 >> "$TEST_INPUT" 2>/dev/null
fi
"$TEST_REAL_HEAD" "$@"
if [ "$TEST_CHANGE" = shrink ]; then : > "$TEST_INPUT"; fi
set -- "$TMPDIR"/blood-install.*/"$TEST_SNAPSHOT"
wc -c < "$1" > "$TEST_COPIED"
HEAD38
chmod +x "$tmp/bin38/head"
for kind in checksums archive; do
  for change in grow shrink; do
    case38="$kind-$change"
    archive38="$tmp/arch38-$case38"
    sums38="$tmp/sums38-$case38"
    cp "$arch99" "$archive38"
    cp "$tmp/SHA256SUMS.txt" "$sums38"
    if [ "$kind" = checksums ]; then
      input38=$sums38; copy38=1; snapshot38=SHA256SUMS.txt
    else
      dd if=/dev/zero bs=1048576 count=1 >> "$archive38" 2>/dev/null
      input38=$archive38; copy38=2; snapshot38="blood-0.0.99-$host.tar.gz"
    fi
    size38=$(wc -c < "$input38")
    rc38=0
    err38=$(PATH="$tmp/bin38:$PATH" TMPDIR="$tmp/tmp38" HOME="$fake_home" \
      TEST_REAL_HEAD="$real_head38" TEST_COUNT="$tmp/count38-$case38" TEST_COPY="$copy38" \
      TEST_CHANGE="$change" TEST_INPUT="$input38" TEST_SNAPSHOT="$snapshot38" TEST_COPIED="$tmp/copied38-$case38" \
      sh "$INSTALLER" --version 0.0.99 --no-default --root "$tmp/tmp38/r38-$case38" --archive "$archive38" --checksums "$sums38" 2>&1) || rc38=$?
    if [ "$rc38" -eq 0 ] || ! printf '%s\n' "$err38" | grep -qF "$kind changed size while copying"; then
      echo "FAIL: $case38: $err38" >&2; exit 1
    fi
    copied38=$(cat "$tmp/copied38-$case38")
    expected38=$((size38 + 1))
    if [ "$change" = shrink ]; then expected38=$((size38 + 0)); fi
    [ "$copied38" -eq "$expected38" ] || { echo "FAIL: $case38 copied $copied38, expected $expected38" >&2; exit 1; }
  done
done
rmdir "$tmp/tmp38"

# Reject oversized sparse regular inputs before copying them.
mkdir -p "$tmp/tmp39"
for kind in checksums archive; do
  archive39="$tmp/arch39-$kind"
  sums39="$tmp/sums39-$kind"
  cp "$arch99" "$archive39"
  cp "$tmp/SHA256SUMS.txt" "$sums39"
  if [ "$kind" = checksums ]; then input39=$sums39; limit39=1048576
  else input39=$archive39; limit39=536870912; fi
  dd if=/dev/zero of="$input39" bs=1 count=1 seek="$limit39" 2>/dev/null
  rc39=0
  err39=$(ulimit -f 1024; TMPDIR="$tmp/tmp39" HOME="$fake_home" \
    sh "$INSTALLER" --version 0.0.99 --no-default --root "$tmp/tmp39/r39-$kind" --archive "$archive39" --checksums "$sums39" 2>&1) || rc39=$?
  if [ "$rc39" -eq 0 ] || ! printf '%s\n' "$err39" | grep -qF "$kind exceeds maximum size of $limit39 bytes"; then
    echo "FAIL: oversized $kind: $err39" >&2; exit 1
  fi
done
rmdir "$tmp/tmp39"

echo "installer bootstrap tests passed"
