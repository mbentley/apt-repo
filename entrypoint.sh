#!/usr/bin/env bash
# Small, signed, personal apt repo built with apt-ftparchive + gpg.
# No database: the .debs under PUBLIC_DIR/pool/ are the source of truth and
# every command regenerates the indexes from them. See README.md.
set -euo pipefail

REPO_DIR="${REPO_DIR:-/repo}"
PUBLIC_DIR="${PUBLIC_DIR:-/public}"
export GNUPGHOME="${GNUPGHOME:-${REPO_DIR}/gnupg}"
INCOMING_DIR="${REPO_DIR}/incoming"
CONF_FILE="${REPO_DIR}/repo.conf"
LOCK_FILE="${REPO_DIR}/.lock"

# defaults for `init`, which writes them to repo.conf; after that repo.conf wins
REPO_ORIGIN="${REPO_ORIGIN:-apt-repo}"
REPO_LABEL="${REPO_LABEL:-${REPO_ORIGIN}}"
REPO_DESCRIPTION="${REPO_DESCRIPTION:-Personal packages}"
REPO_CODENAMES="${REPO_CODENAMES:-trixie}"
REPO_ARCHITECTURES="${REPO_ARCHITECTURES:-amd64}"
REPO_COMPONENT="${REPO_COMPONENT:-main}"
GPG_KEY_UID="${GPG_KEY_UID:-${REPO_LABEL} apt repository signing key}"
PUBLIC_KEY_FILE="${PUBLIC_KEY_FILE:-apt-key.asc}"

# files in PUBLIC_DIR need to be readable by the web server
umask 022

STAGING=()
cleanup() {
  # remove half-built indexes if a publish failed part way
  if [ "${#STAGING[@]}" -gt 0 ]; then rm -rf "${STAGING[@]}"; fi
  # don't leave a gpg-agent (and its sockets) behind in the bind-mounted GNUPGHOME
  gpgconf --kill gpg-agent >/dev/null 2>&1 || true
}
trap cleanup EXIT

die() { echo "ERROR: $*" >&2; exit 1; }

signing_fpr() {
  # primary key fingerprint of the first secret key in GNUPGHOME
  gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '/^fpr:/ { print $10; exit }'
}

load_conf() {
  [ -f "${CONF_FILE}" ] || die "${CONF_FILE} not found -- run 'init' first"
  # shellcheck source=/dev/null
  . "${CONF_FILE}"
  [ -n "${REPO_SIGN_KEY:-}" ] || die "REPO_SIGN_KEY is not set in ${CONF_FILE}"
}

# serialize anything that writes, so overlapping CI jobs can't interleave
take_lock() {
  exec 9>"${LOCK_FILE}"
  flock -w 300 9 || die "timed out waiting for ${LOCK_FILE}"
}

has_word() {
  local WORD="$1" W; shift
  for W in "$@"; do [ "${W}" = "${WORD}" ] && return 0; done
  return 1
}

check_codename() {
  # shellcheck disable=SC2086
  has_word "$1" ${REPO_CODENAMES} || die "unknown codename '$1' (configured: ${REPO_CODENAMES})"
}

pool_dir() { echo "${PUBLIC_DIR}/pool/$1/${REPO_COMPONENT}"; }

# regenerate + sign dists/<codename> from pool/<codename>, then swap it into place
publish() {
  local CODENAME="$1" ARCH
  local POOL_REL="pool/${CODENAME}/${REPO_COMPONENT}"
  local FINAL="${PUBLIC_DIR}/dists/${CODENAME}"
  local STAGE="${PUBLIC_DIR}/dists/.staging-${CODENAME}"
  local OLD="${PUBLIC_DIR}/dists/.old-${CODENAME}"
  # only SHA256/SHA512; apt hasn't trusted MD5/SHA1 for years
  local HASHES=(-o APT::FTPArchive::MD5=false -o APT::FTPArchive::SHA1=false)

  STAGING+=("${STAGE}" "${OLD}")
  rm -rf "${STAGE}" "${OLD}"
  mkdir -p "${PUBLIC_DIR}/${POOL_REL}"

  for ARCH in ${REPO_ARCHITECTURES}; do
    local BIN="${STAGE}/${REPO_COMPONENT}/binary-${ARCH}"
    mkdir -p "${BIN}"
    # --arch also picks up _all.debs; paths are relative to the web root
    (cd "${PUBLIC_DIR}" && apt-ftparchive "${HASHES[@]}" --arch "${ARCH}" packages "${POOL_REL}") > "${BIN}/Packages"
    gzip -9nc "${BIN}/Packages" > "${BIN}/Packages.gz"
  done

  apt-ftparchive "${HASHES[@]}" \
    -o APT::FTPArchive::Release::Origin="${REPO_ORIGIN}" \
    -o APT::FTPArchive::Release::Label="${REPO_LABEL}" \
    -o APT::FTPArchive::Release::Suite="${CODENAME}" \
    -o APT::FTPArchive::Release::Codename="${CODENAME}" \
    -o APT::FTPArchive::Release::Architectures="${REPO_ARCHITECTURES}" \
    -o APT::FTPArchive::Release::Components="${REPO_COMPONENT}" \
    -o APT::FTPArchive::Release::Description="${REPO_DESCRIPTION}" \
    release "${STAGE}" > "${STAGE}.Release"
  mv "${STAGE}.Release" "${STAGE}/Release"

  local SIGN=(gpg --batch --yes --local-user "${REPO_SIGN_KEY}" --digest-algo SHA512)
  "${SIGN[@]}" --clearsign --output "${STAGE}/InRelease" "${STAGE}/Release"
  "${SIGN[@]}" --armor --detach-sign --output "${STAGE}/Release.gpg" "${STAGE}/Release"

  if [ -d "${FINAL}" ]; then mv "${FINAL}" "${OLD}"; fi
  mv "${STAGE}" "${FINAL}"
  rm -rf "${OLD}"
  echo "Published ${CODENAME}"
}

cmd_help() {
  cat <<EOF
Usage: docker run --rm --user <uid>:<gid> \\
         -v <state dir>:${REPO_DIR} -v <web root>:${PUBLIC_DIR} \\
         mbentley/apt-repo <command> [args]

Commands:
  init                          create dirs, signing key and repo.conf, export
                                the public key + empty indexes (idempotent)
  include <codename> <deb>...   add .deb(s) to <codename>; bare filenames are
                                read from ${INCOMING_DIR} and removed once added
  list [<codename>]             list packages (all codenames by default)
  remove <codename> <pkg>[=<version>]...
                                remove a package (every version, or just one)
  export                        regenerate + re-sign all indexes
  shell                         interactive shell
  help                          this message
EOF
}

cmd_init() {
  mkdir -p "${INCOMING_DIR}" "${PUBLIC_DIR}" "${GNUPGHOME}"
  chmod 700 "${GNUPGHOME}"

  if [ -z "$(signing_fpr)" ]; then
    echo "Generating signing key: ${GPG_KEY_UID}"
    # no passphrase: the key only signs this repo and must sign unattended
    gpg --batch --pinentry-mode loopback --passphrase '' \
      --quick-gen-key "${GPG_KEY_UID}" ed25519 sign never
  else
    echo "Signing key already exists, keeping it"
  fi

  if [ ! -f "${CONF_FILE}" ]; then
    echo "Writing ${CONF_FILE}"
    cat > "${CONF_FILE}" <<EOF
# apt repo settings. Edit, then run 'export'.
REPO_ORIGIN="${REPO_ORIGIN}"
REPO_LABEL="${REPO_LABEL}"
REPO_DESCRIPTION="${REPO_DESCRIPTION}"
# space-separated
REPO_CODENAMES="${REPO_CODENAMES}"
REPO_ARCHITECTURES="${REPO_ARCHITECTURES}"
REPO_COMPONENT="${REPO_COMPONENT}"
REPO_SIGN_KEY="$(signing_fpr)"
EOF
  else
    echo "${CONF_FILE} already exists, keeping it"
  fi
  load_conf
  echo "Signing key fingerprint: ${REPO_SIGN_KEY}"

  take_lock
  echo "Exporting public key to ${PUBLIC_DIR}/${PUBLIC_KEY_FILE}"
  gpg --batch --armor --export "${REPO_SIGN_KEY}" > "${PUBLIC_DIR}/${PUBLIC_KEY_FILE}"

  local CODENAME
  for CODENAME in ${REPO_CODENAMES}; do publish "${CODENAME}"; done
  echo "Done. Back up ${GNUPGHOME} (or 'gpg --export-secret-keys ${REPO_SIGN_KEY}') somewhere safe."
}

cmd_include() {
  [ "$#" -ge 2 ] || die "usage: include <codename> <deb>..."
  load_conf
  local CODENAME="$1"; shift
  check_codename "${CODENAME}"
  take_lock

  # validate everything first so a bad file doesn't leave a half-applied batch
  local DEB SRC DEST PKG VER ARCH SOURCE PREFIX
  local SRCS=() DESTS=() CLEANUP=()
  for DEB in "$@"; do
    case "${DEB}" in
      */*) SRC="${DEB}" ;;
      *)   SRC="${INCOMING_DIR}/${DEB}"; CLEANUP+=("${SRC}") ;;
    esac
    [ -f "${SRC}" ] || die "${SRC} not found"
    PKG="$(dpkg-deb --field "${SRC}" Package)" || die "${SRC} is not a valid .deb"
    VER="$(dpkg-deb --field "${SRC}" Version)"
    ARCH="$(dpkg-deb --field "${SRC}" Architecture)"
    SOURCE="$(dpkg-deb --field "${SRC}" Source)"
    SOURCE="${SOURCE%% *}"   # "name (version)" -> "name"
    SOURCE="${SOURCE:-${PKG}}"
    if [ "${ARCH}" != "all" ]; then
      # shellcheck disable=SC2086
      has_word "${ARCH}" ${REPO_ARCHITECTURES} \
        || die "${SRC} is ${ARCH}, but the repo only has: ${REPO_ARCHITECTURES}"
    fi
    case "${SOURCE}" in lib?*) PREFIX="${SOURCE:0:4}" ;; *) PREFIX="${SOURCE:0:1}" ;; esac
    # canonical Debian filename (no epoch), whatever the upload was called
    DEST="$(pool_dir "${CODENAME}")/${PREFIX}/${SOURCE}/${PKG}_${VER#*:}_${ARCH}.deb"

    if [ -e "${DEST}" ]; then
      if cmp -s "${SRC}" "${DEST}"; then
        echo "${PKG} ${VER} ${ARCH} is already in ${CODENAME} (identical), skipping"
        continue
      fi
      die "${PKG} ${VER} ${ARCH} is already in ${CODENAME} with different contents -- bump the version"
    fi
    SRCS+=("${SRC}"); DESTS+=("${DEST}")
  done

  local I
  for I in "${!SRCS[@]}"; do
    echo "Adding ${SRCS[${I}]} -> ${DESTS[${I}]#"${PUBLIC_DIR}"/}"
    mkdir -p "$(dirname "${DESTS[${I}]}")"
    cp "${SRCS[${I}]}" "${DESTS[${I}]}.tmp"
    chmod 644 "${DESTS[${I}]}.tmp"
    mv "${DESTS[${I}]}.tmp" "${DESTS[${I}]}"
  done

  publish "${CODENAME}"
  if [ "${#CLEANUP[@]}" -gt 0 ]; then rm -f "${CLEANUP[@]}"; fi
  cmd_list "${CODENAME}"
}

cmd_list() {
  load_conf
  local CODENAMES="${1:-${REPO_CODENAMES}}" CODENAME DEB
  for CODENAME in ${CODENAMES}; do
    [ -d "$(pool_dir "${CODENAME}")" ] || continue
    find "$(pool_dir "${CODENAME}")" -name '*.deb' -print0 | while IFS= read -r -d '' DEB; do
      dpkg-deb --show --showformat="${CODENAME}\t\${Package}\t\${Version}\t\${Architecture}\n" "${DEB}"
    done
  done | sort -t "$(printf '\t')" -k1,1 -k2,2 -k3,3V -k4,4 | expand -t 12,40,64
}

cmd_remove() {
  [ "$#" -ge 2 ] || die "usage: remove <codename> <pkg>[=<version>]..."
  load_conf
  local CODENAME="$1"; shift
  check_codename "${CODENAME}"
  take_lock

  local POOL ARG PKG VER DEB DEB_VER FOUND
  POOL="$(pool_dir "${CODENAME}")"
  for ARG in "$@"; do
    PKG="${ARG%%=*}"
    VER=""; [ "${ARG}" != "${PKG}" ] && VER="${ARG#*=}"
    FOUND=false
    # package names can't contain '_', so "<pkg>_" only matches that package
    while IFS= read -r -d '' DEB; do
      if [ -n "${VER}" ]; then
        DEB_VER="$(dpkg-deb --field "${DEB}" Version)"
        [ "${DEB_VER}" = "${VER}" ] || [ "${DEB_VER#*:}" = "${VER}" ] || continue
      fi
      echo "Removing ${DEB#"${PUBLIC_DIR}"/}"
      rm -f "${DEB}"
      FOUND=true
    done < <(find "${POOL}" -name "${PKG}_*.deb" -print0 2>/dev/null)
    [ "${FOUND}" = "true" ] || die "${ARG} not found in ${CODENAME}"
  done
  find "${POOL}" -mindepth 1 -type d -empty -delete

  publish "${CODENAME}"
  cmd_list "${CODENAME}"
}

cmd_export() {
  load_conf
  take_lock
  gpg --batch --armor --export "${REPO_SIGN_KEY}" > "${PUBLIC_DIR}/${PUBLIC_KEY_FILE}"
  local CODENAME
  for CODENAME in ${REPO_CODENAMES}; do publish "${CODENAME}"; done
}

CMD="${1:-help}"
[ "$#" -gt 0 ] && shift

case "${CMD}" in
  init)    cmd_init ;;
  include) cmd_include "$@" ;;
  list)    cmd_list "$@" ;;
  remove)  cmd_remove "$@" ;;
  export)  cmd_export ;;
  shell)   exec bash ;;
  help|-h|--help) cmd_help ;;
  *)       exec "${CMD}" "$@" ;;
esac
