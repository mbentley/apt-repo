#!/usr/bin/env bash
# Thin wrapper around reprepro + gpg for a small, signed, personal apt repo.
# See README.md for the mount layout and usage.
set -euo pipefail

REPO_DIR="${REPO_DIR:-/repo}"
PUBLIC_DIR="${PUBLIC_DIR:-/public}"
export GNUPGHOME="${GNUPGHOME:-${REPO_DIR}/gnupg}"
INCOMING_DIR="${REPO_DIR}/incoming"

# only read by `init`, and only when conf/distributions doesn't exist yet
REPO_ORIGIN="${REPO_ORIGIN:-apt-repo}"
REPO_LABEL="${REPO_LABEL:-apt-repo}"
REPO_DESCRIPTION="${REPO_DESCRIPTION:-Personal packages}"
REPO_CODENAMES="${REPO_CODENAMES:-trixie}"
REPO_ARCHITECTURES="${REPO_ARCHITECTURES:-amd64}"
REPO_COMPONENTS="${REPO_COMPONENTS:-main}"
GPG_KEY_UID="${GPG_KEY_UID:-${REPO_LABEL} apt repository signing key}"
PUBLIC_KEY_FILE="${PUBLIC_KEY_FILE:-apt-key.asc}"

# files in PUBLIC_DIR need to be readable by the web server
umask 022

# don't leave a gpg-agent (and its sockets) behind in the bind-mounted GNUPGHOME
cleanup() { gpgconf --kill gpg-agent >/dev/null 2>&1 || true; }
trap cleanup EXIT

rr() {
  reprepro --basedir "${REPO_DIR}" --outdir "${PUBLIC_DIR}" "$@"
}

require_init() {
  if [ ! -f "${REPO_DIR}/conf/distributions" ]; then
    echo "ERROR: ${REPO_DIR}/conf/distributions not found -- run 'init' first" >&2
    exit 1
  fi
}

signing_fpr() {
  # primary key fingerprint of the first secret key in GNUPGHOME
  gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '/^fpr:/ { print $10; exit }'
}

cmd_help() {
  cat <<EOF
Usage: docker run --rm --user <uid>:<gid> \\
         -v <state dir>:${REPO_DIR} -v <web root>:${PUBLIC_DIR} \\
         mbentley/reprepro <command> [args]

Commands:
  init                        create dirs, signing key, conf/distributions,
                              export the public key + empty indexes (idempotent)
  include <codename> <deb>... add .deb(s) to <codename>; bare filenames are
                              read from ${INCOMING_DIR} and removed once added
  list <codename>             list packages in <codename>
  remove <codename> <pkg>...  remove package(s) from <codename>
  export                      regenerate + re-sign indexes (after editing conf/)
  reprepro <args>...          run reprepro directly (basedir/outdir preset)
  shell                       interactive shell
  help                        this message
EOF
}

cmd_init() {
  mkdir -p "${REPO_DIR}/conf" "${REPO_DIR}/db" "${INCOMING_DIR}" "${PUBLIC_DIR}" "${GNUPGHOME}"
  chmod 700 "${GNUPGHOME}"

  if [ -z "$(signing_fpr)" ]; then
    echo "Generating signing key: ${GPG_KEY_UID}"
    # no passphrase: the key only signs this repo and must sign unattended
    gpg --batch --pinentry-mode loopback --passphrase '' \
      --quick-gen-key "${GPG_KEY_UID}" ed25519 sign never
  else
    echo "Signing key already exists, keeping it"
  fi
  FPR="$(signing_fpr)"
  echo "Signing key fingerprint: ${FPR}"

  if [ ! -f "${REPO_DIR}/conf/distributions" ]; then
    echo "Writing ${REPO_DIR}/conf/distributions for: ${REPO_CODENAMES}"
    : > "${REPO_DIR}/conf/distributions"
    for CODENAME in ${REPO_CODENAMES}; do
      cat >> "${REPO_DIR}/conf/distributions" <<EOF
Origin: ${REPO_ORIGIN}
Label: ${REPO_LABEL}
Codename: ${CODENAME}
Architectures: ${REPO_ARCHITECTURES}
Components: ${REPO_COMPONENTS}
Description: ${REPO_DESCRIPTION}
SignWith: ${FPR}

EOF
    done
  else
    echo "${REPO_DIR}/conf/distributions already exists, keeping it"
  fi

  echo "Exporting public key to ${PUBLIC_DIR}/${PUBLIC_KEY_FILE}"
  gpg --batch --armor --export "${FPR}" > "${PUBLIC_DIR}/${PUBLIC_KEY_FILE}"

  rr export
  echo "Done. Back up ${GNUPGHOME} (or 'gpg --export-secret-keys ${FPR}') somewhere safe."
}

cmd_include() {
  require_init
  if [ "$#" -lt 2 ]; then
    echo "Usage: include <codename> <deb>..." >&2
    exit 1
  fi
  CODENAME="$1"; shift
  for DEB in "$@"; do
    case "${DEB}" in
      */*) DEB_PATH="${DEB}"; FROM_INCOMING=false ;;
      *)   DEB_PATH="${INCOMING_DIR}/${DEB}"; FROM_INCOMING=true ;;
    esac
    if [ ! -f "${DEB_PATH}" ]; then
      echo "ERROR: ${DEB_PATH} not found" >&2
      exit 1
    fi
    echo "Adding ${DEB_PATH} to ${CODENAME}"
    rr includedeb "${CODENAME}" "${DEB_PATH}"
    if [ "${FROM_INCOMING}" = "true" ]; then
      rm -f "${DEB_PATH}"
    fi
  done
  rr list "${CODENAME}"
}

CMD="${1:-help}"
[ "$#" -gt 0 ] && shift

case "${CMD}" in
  init)     cmd_init ;;
  include)  cmd_include "$@" ;;
  list)     require_init; rr list "$@" ;;
  remove)   require_init; rr remove "$@" ;;
  export)   require_init; rr export "$@" ;;
  reprepro) rr "$@" ;;
  shell)    exec bash ;;
  help|-h|--help) cmd_help ;;
  *)        exec "${CMD}" "$@" ;;
esac
