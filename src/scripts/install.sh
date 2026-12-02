#!/bin/bash
#
# Installs Grype for the install command: the Linux amd64 or arm64 build that
# matches this machine, verified against the checksum table in this file
# before it is installed.
#
# Every juburr orb's install.sh has the same three parts:
#   1. tool definition: what to download and how to install it (Grype only)
#   2. shared install logic: identical in every orb
#   3. checksum table: one SHA-512 per release and architecture
#
# Add the checksums for a new release with:
#   src/scripts/install_hash.sh -v <version>

# CircleCI runs steps with /bin/sh when the image has no bash, and macOS ships
# bash 3, which lacks associative arrays.
if [ -z "${BASH_VERSION:-}" ] || [ "${BASH_VERSINFO:-0}" -lt 4 ]; then
    echo "ERROR: Installing Grype needs bash 4 or newer. Use an executor image that has it." >&2
    exit 1
fi
set -euo pipefail

# >>> tool definition >>>
ORB_NAME="grype-orb"
TOOL_NAME="Grype"
TOOL_BINARY="grype"
TOOL_ARCHES="amd64 arm64"
# The default install_path, under HOME.
TOOL_DEFAULT_INSTALL_DIR="bin"

# tool_asset_name VERSION ARCH: the release asset to download.
tool_asset_name() {
    printf 'grype_%s_linux_%s.tar.gz\n' "$1" "$2"
}

# tool_asset_urls VERSION ARCH ASSET: where to download it, one URL per line,
# tried in order.
tool_asset_urls() {
    printf 'https://github.com/anchore/grype/releases/download/v%s/%s\n' "$1" "$3"
}

# tool_archive_member VERSION ARCH: the binary's path inside the asset. The
# checksum table holds the SHA-512 of that file.
tool_archive_member() {
    printf 'grype\n'
}

# tool_version BINARY: prints the installed version without using the network.
tool_version() {
    GRYPE_CHECK_FOR_APP_UPDATE=false "$1" version
}
# <<< tool definition <<<

# >>> shared install logic >>>
# Everything from here to the end marker is identical in the install.sh of
# every juburr orb, so change it in all of them together. Tool-specific
# behavior belongs in the tool definition above.
#
# Parameters arrive as PARAM_VERSION, PARAM_VERIFY_CHECKSUMS,
# PARAM_INSTALL_PATH and PARAM_CACHING. The checksum table (sha512sums) is
# defined after this block.

orb_info() { printf '%s\n' "$*"; }
orb_warn() { printf 'WARN: %s\n' "$*" >&2; }
orb_die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# Expands environment variables in a parameter value. The value is piped in
# on stdin: passed as an argument, a value starting with "-" would be parsed
# as a flag. Without the CircleCI CLI (local runs), the value is used as is.
orb_subst() {
    if command -v circleci > /dev/null 2>&1; then
        printf '%s' "$1" | circleci env subst
    else
        printf '%s\n' "$1"
    fi
}

# CircleCI passes boolean parameters as 1/0; local callers use true/false.
orb_bool() {
    case "$2" in
        1 | true) echo true ;;
        0 | false) echo false ;;
        *) orb_die "${1} must be true or false, not '${2}'." ;;
    esac
}

# Reads an absolute directory parameter: NAME VALUE HOME_SUBDIR. Environment
# variables and a leading ~/ are expanded, trailing slashes are removed, and
# an empty value means $HOME/HOME_SUBDIR.
orb_dir_param() {
    local value
    value=$(orb_subst "$2")
    if [[ -z "${value}" || "${value}" == \~ || "${value}" == \~/* ]]; then
        if [[ -z "${HOME:-}" ]]; then
            orb_die "HOME is not set, so ${1} has no default. Set ${1} to an absolute path."
        fi
        if [[ -z "${value}" ]]; then
            value="${HOME}/${3}"
        else
            value="${HOME}${value:1}"
        fi
    fi
    while [[ "${value}" == */ && "${value}" != "/" ]]; do
        value=${value%/}
    done
    if [[ "${value}" != /* ]]; then
        orb_die "${1} must be an absolute path, not '${value}'."
    fi
    # The directory may be added to the PATH, where ":" separates entries.
    if [[ "${value}" == *:* ]]; then
        orb_die "${1} can't contain ':', which separates PATH entries: '${value}'."
    fi
    printf '%s\n' "${value}"
}

orb_require_tools() {
    local tool package
    for tool in "$@"; do
        if ! command -v "${tool}" > /dev/null 2>&1; then
            case "${tool}" in
                tar | gzip) package=${tool} ;;
                *) package=coreutils ;;
            esac
            orb_die "Installing ${TOOL_NAME} needs '${tool}', which is not available. Install it in an earlier step," \
                "for example with 'microdnf install -y ${package}' on Red Hat UBI images."
        fi
    done
}

# Newest version in the checksum table.
orb_latest_version() {
    local key
    for key in "${!sha512sums[@]}"; do
        printf '%s\n' "${key%/*}"
    done | sort -uV | tail -n 1
}

orb_detect_arch() {
    local os machine
    os=$(uname -s)
    machine=$(uname -m)
    if [[ "${os}" != "Linux" ]]; then
        orb_die "This orb installs Linux builds of ${TOOL_NAME}, but this machine runs ${os}."
    fi
    if [[ "${TOOL_ARCHES}" == "noarch" ]]; then
        ORB_ARCH="noarch"
        orb_info "  platform:         noarch (${os} ${machine})"
        return 0
    fi
    case "${machine}" in
        x86_64 | amd64) ORB_ARCH="amd64" ;;
        aarch64 | arm64) ORB_ARCH="arm64" ;;
        *) orb_die "Unsupported CPU architecture '${machine}'. Supported: x86_64 (amd64), aarch64/arm64 (arm64)." ;;
    esac
    if [[ " ${TOOL_ARCHES} " != *" ${ORB_ARCH} "* ]]; then
        orb_die "${TOOL_NAME} is not published for ${ORB_ARCH}. Supported: ${TOOL_ARCHES}."
    fi
    orb_info "  platform:         linux/${ORB_ARCH} (uname -m: ${machine})"
}

# Decides how this install is verified, before anything is downloaded.
orb_lookup_checksum() {
    ORB_EXPECTED_SHA512=${sha512sums["${ORB_VERSION}/${ORB_ARCH}"]:-}
    if [[ -n "${ORB_EXPECTED_SHA512}" && ! "${ORB_EXPECTED_SHA512}" =~ ^[0-9a-f]{128}$ ]]; then
        orb_die "The checksum table entry for ${ORB_VERSION}/${ORB_ARCH} is malformed."
    fi
    if [[ "${ORB_VERIFY_CHECKSUMS}" == "false" ]]; then
        orb_warn "verify_checksums is false, so ${TOOL_NAME} will be installed WITHOUT checksum verification. This is not recommended."
        ORB_EXPECTED_SHA512=""
    elif [[ -z "${ORB_EXPECTED_SHA512}" ]]; then
        if [[ "${ORB_VERIFY_CHECKSUMS}" == "known_versions" ]]; then
            orb_warn "This orb has no checksum for ${TOOL_NAME} ${ORB_VERSION} (${ORB_ARCH}), and verify_checksums is known_versions."
            orb_warn "Installing an UNVERIFIED binary. Upgrade this orb, or submit a PR with the checksum."
        else
            orb_die "This orb has no checksum for ${TOOL_NAME} ${ORB_VERSION} (${ORB_ARCH}), so it cannot be verified (verify_checksums: strict)." \
                "Use a version this orb lists (the newest is $(orb_latest_version)), upgrade the orb, or opt out with verify_checksums: known_versions."
        fi
    fi
}

orb_init() {
    ORB_VERSION=$(orb_subst "${PARAM_VERSION:-}")
    ORB_VERSION=${ORB_VERSION#v}
    # The version is part of the download URL, so only release versions pass.
    if [[ ! "${ORB_VERSION}" =~ ^[0-9]+(\.[0-9]+){1,2}(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]]; then
        orb_die "Invalid ${TOOL_NAME} version '${ORB_VERSION}'. Expected a release version such as $(orb_latest_version)."
    fi
    ORB_VERIFY_CHECKSUMS=${PARAM_VERIFY_CHECKSUMS:-strict}
    case "${ORB_VERIFY_CHECKSUMS}" in
        strict | known_versions | false) ;;
        *) orb_die "verify_checksums must be strict, known_versions or false, not '${ORB_VERIFY_CHECKSUMS}'." ;;
    esac
    ORB_INSTALL_PATH=$(orb_dir_param install_path "${PARAM_INSTALL_PATH:-}" "${TOOL_DEFAULT_INSTALL_DIR}")
    ORB_BIN_DIR=${ORB_INSTALL_PATH}
    ORB_CACHING=$(orb_bool caching "${PARAM_CACHING:-false}")

    orb_info "Installing ${TOOL_NAME} ${ORB_VERSION}"
    orb_info "  install_path:     ${ORB_INSTALL_PATH}"
    orb_info "  verify_checksums: ${ORB_VERIFY_CHECKSUMS}"
    orb_info "  caching:          ${ORB_CACHING}"
    orb_detect_arch
    orb_lookup_checksum

    ORB_ASSET_NAME=$(tool_asset_name "${ORB_VERSION}" "${ORB_ARCH}")
    ORB_ARCHIVE_MEMBER=$(tool_archive_member "${ORB_VERSION}" "${ORB_ARCH}")
    orb_require_tools mktemp
    # Only verification needs sha512sum, so the opt-out modes run without it.
    if [[ -n "${ORB_EXPECTED_SHA512}" ]]; then
        orb_require_tools sha512sum
    fi
    if [[ -n "${ORB_ARCHIVE_MEMBER}" ]]; then
        orb_require_tools tar gzip
    fi

    ORB_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/${ORB_NAME}.XXXXXX")
    ORB_CLEANUP=("${ORB_WORK_DIR}")
    trap 'rm -rf "${ORB_CLEANUP[@]}"' EXIT

    # Restored and saved by install.yml. Files are stored by version and
    # architecture, so a cache restored for another version is never used.
    # Nothing is created here unless a verified asset is stored, so an
    # unverified install leaves nothing for save_cache to save.
    ORB_CACHE_FILE=""
    if [[ "${ORB_CACHING}" == "true" && -z "${HOME:-}" ]]; then
        orb_warn "HOME is not set, so the cache is not used."
        ORB_CACHING=false
    elif [[ "${ORB_CACHING}" == "true" ]]; then
        ORB_CACHE_FILE="${HOME}/.cache/${ORB_NAME}/${ORB_VERSION}/${ORB_ARCH}/${ORB_ASSET_NAME}"
    fi
}

# orb_use_mirror BASE_URL: the tool definition calls this once it has
# checked that BASE_URL, the mirror it downloads from in place of the
# default host, has no credentials, query or fragment. A mirror that needs a
# login, such as an Artifactory remote repository, gets it from the .netrc
# file go, git, pip and uv read too: the file NETRC names, or ~/.netrc. Only
# the first complete entry for the mirror's host is used, and it is copied,
# alone, into a private file that orb_download hands curl for URLs under
# BASE_URL and nothing else. So curl never reads the rest of the file: not a
# "default" entry or one without a password (which curl 7.76.0 to 8.11.1
# could send the mirror's password to on a redirect, CVE-2024-11053 and
# CVE-2025-0167), and not a token for another host, such as github.com.
orb_use_mirror() {
    local base=${1%/} authority hostport rc=0 mode why line_number="" note=""
    ORB_MIRROR_URL=""
    ORB_MIRROR_NETRC=""
    ORB_MIRROR_HOST=""
    if [[ -z "${base}" ]]; then
        return 0
    fi
    if [[ ! "${base}" =~ ^https://([^/@?#[:space:]]+)(/[^?#[:space:]]*)?$ ]]; then
        orb_die "The download mirror must be an https:// URL without credentials, a query or a fragment."
    fi
    authority=${BASH_REMATCH[1],,}
    ORB_MIRROR_URL=${base}
    ORB_MIRROR_HOST=${authority}
    ORB_MIRROR_PORT=""
    if [[ "${authority}" =~ ^(.+):([0-9]+)$ ]]; then
        ORB_MIRROR_HOST=${BASH_REMATCH[1]}
        ORB_MIRROR_PORT=${BASH_REMATCH[2]}
    fi
    # go names a host with a port as the URL writes them; curl names an IPv6
    # address without the brackets a URL puts around it.
    hostport=""
    if [[ -n "${ORB_MIRROR_PORT}" ]]; then
        hostport="${ORB_MIRROR_HOST}:${ORB_MIRROR_PORT}"
    fi
    if [[ "${ORB_MIRROR_HOST}" =~ ^\[(.+)\]$ ]]; then
        ORB_MIRROR_HOST=${BASH_REMATCH[1]}
    fi
    ORB_MIRROR_NETRC_SOURCE=${NETRC:-}
    if [[ -z "${ORB_MIRROR_NETRC_SOURCE}" && -n "${HOME:-}" ]]; then
        ORB_MIRROR_NETRC_SOURCE="${HOME}/.netrc"
    fi
    if [[ -z "${ORB_MIRROR_NETRC_SOURCE}" || ! -e "${ORB_MIRROR_NETRC_SOURCE}" ]]; then
        orb_info "  mirror login:     none (no ${ORB_MIRROR_NETRC_SOURCE:-.netrc} file)"
        return 0
    fi
    if [[ ! -f "${ORB_MIRROR_NETRC_SOURCE}" || ! -r "${ORB_MIRROR_NETRC_SOURCE}" ]]; then
        orb_warn "Can't read ${ORB_MIRROR_NETRC_SOURCE}, so the mirror is used without a login."
        return 0
    fi
    # The awk program writes the entry straight to the private file, so the
    # login never passes through a shell variable or a command line. It reads
    # the file a word at a time, as every curl release does: comment lines
    # are skipped, an entry can span lines, keywords are read in any case,
    # and a quoted string is one word. The first machine entry named after
    # the host, or the host and port as go names it, wins, as it does for
    # curl and go, and its first login and password are used; a default entry
    # is never used. curl releases read some things differently (a # after a
    # line's first word, a macdef, a quoted keyword, a keyword with no value,
    # text right after a closing quote, a carriage return, form feed or
    # vertical tab inside a line, a line longer than curl 8.5 reads), so any
    # of them up to the entry means no login, and the line goes in a note.
    ORB_MIRROR_NETRC="${ORB_WORK_DIR}/mirror.netrc"
    why="${ORB_WORK_DIR}/mirror.netrc.why"
    (umask 077 && LC_ALL=C awk -v host="${ORB_MIRROR_HOST}" -v hostport="${hostport}" -v why="${why}" '
        function refuse(text) { print NR > why; print text > why; refused = 1; exit }
        function finish() { exit }
        # A comment line, indented or not, is skipped even between a
        # keyword and its value, as every curl release skips it.
        /^[ \t]*#/ { next }
        {
            sub(/\r$/, "")
            line = $0
            n = length(line)
            if (n > 4000) { refuse("over 4000 bytes, more than curl 8.5 reads") }
            if (line ~ /[\r\v\f]/) { refuse("a carriage return, form feed or vertical tab inside the line, which curl releases split differently") }
            p = 1
            while (p <= n) {
                c = substr(line, p, 1)
                if (c == " " || c == "\t") { p++; continue }
                if (c == "\"") {
                    # A quoted string runs to the next quote a backslash
                    # does not escape, on the same line. Its contents are
                    # not needed: a quoted machine name matches nothing.
                    for (p++; p <= n; p++) {
                        c = substr(line, p, 1)
                        if (c == "\\") { p++ } else if (c == "\"") { break }
                    }
                    if (p > n) { refuse("an unclosed quote, which curl refuses") }
                    p++
                    if (p <= n && (c = substr(line, p, 1)) != " " && c != "\t") { refuse("text right after a closing quote, which curl releases split differently") }
                    if (want == "") { refuse("a quoted word where a keyword can stand, which some curl releases read as a keyword") }
                    if (matched && (want == "login" || want == "password")) { refuse("a quoted login or password, which this orb does not read") }
                    want = ""
                    continue
                }
                start = p
                while (p <= n && (c = substr(line, p, 1)) != " " && c != "\t") { p++ }
                token = substr(line, start, p - start)
                key = tolower(token)
                if (substr(token, 1, 1) == "#") { refuse("a word after the first that starts with #, which some curl releases read as a comment") }
                if (want != "") {
                    if (key == "machine" || key == "default" || key == "macdef") { refuse("a " want " with no value before the next keyword") }
                    if (want == "machine") {
                        matched = (key == host || (hostport != "" && key == hostport))
                    } else if (matched && want == "login") {
                        login = token
                    } else if (matched && want == "password") {
                        password = token
                    }
                    want = ""
                    if (matched && login != "" && password != "") { finish() }
                    continue
                }
                if (key == "machine" || key == "default") {
                    if (matched || key == "default") { finish() }
                    want = key
                } else if (key == "login" || key == "password" || key == "account") {
                    want = key
                } else if (key == "macdef") {
                    refuse("a macdef, whose end curl releases find differently")
                }
            }
        }
        END {
            if (refused) { exit 3 }
            if (!matched) { exit 1 }
            if (login == "" || password == "") { exit 2 }
            printf "machine %s login %s password %s\n", host, login, password
        }' "${ORB_MIRROR_NETRC_SOURCE}" > "${ORB_MIRROR_NETRC}") || rc=$?
    case "${rc}" in
        0)
            orb_info "  mirror login:     the entry for ${ORB_MIRROR_HOST} in ${ORB_MIRROR_NETRC_SOURCE}"
            mode=$(stat -c %a "${ORB_MIRROR_NETRC_SOURCE}" 2> /dev/null || true)
            if [[ "${mode}" =~ ^[0-7]+$ ]] && ((8#${mode} & 8#077)); then
                orb_warn "${ORB_MIRROR_NETRC_SOURCE} can be read by other users (mode ${mode}). Restrict it with chmod 600."
            fi
            return 0
            ;;
        1) orb_info "  mirror login:     none (${ORB_MIRROR_NETRC_SOURCE} has no entry for ${ORB_MIRROR_HOST})" ;;
        2) orb_warn "The entry for ${ORB_MIRROR_HOST} in ${ORB_MIRROR_NETRC_SOURCE} has no login or no password, so the mirror is used without a login." ;;
        3)
            { IFS= read -r line_number && IFS= read -r note; } < "${why}" || true
            orb_warn "Line ${line_number:-?} of ${ORB_MIRROR_NETRC_SOURCE} has ${note:-something this orb does not read}, so the mirror is used without a login."
            ;;
        *) orb_warn "Could not read the entry for ${ORB_MIRROR_HOST} from ${ORB_MIRROR_NETRC_SOURCE}, so the mirror is used without a login." ;;
    esac
    rm -f "${ORB_MIRROR_NETRC}"
    ORB_MIRROR_NETRC=""
}

# orb_download DEST URL...: downloads the first URL that works to DEST.
# Transient failures are retried with backoff; a 404 moves on to the next URL.
orb_download() {
    local dest=$1 url help option attempt rc output
    local -a fetch login
    shift
    if command -v curl > /dev/null 2>&1; then
        # A stalled transfer counts as a failure and is retried.
        fetch=(curl -fsSL --proto '=https' --proto-redir '=https' --retry 8 --retry-max-time 300
            --connect-timeout 30 --speed-limit 1 --speed-time 60)
        # curl added --retry-connrefused in 7.52, and lists it under --help all
        # since 7.73. The output is captured, not piped, so curl can't hit a
        # closed pipe.
        help=$({ curl --help all || curl --help; } 2>&1) || true
        if [[ "${help}" == *--retry-connrefused* ]]; then
            fetch+=(--retry-connrefused)
        fi
        output=-o
    elif command -v wget > /dev/null 2>&1; then
        fetch=(wget -q)
        # Only the retry options this wget supports (BusyBox wget has none).
        help=$(wget --help 2>&1) || true
        for option in --tries=20 --waitretry=30 --retry-connrefused --timeout=60 --retry-on-http-error=429,500,502,503,504; do
            if [[ "${help}" == *"${option%%=*}"* ]]; then
                fetch+=("${option}")
            fi
        done
        output=-O
    else
        orb_die "Neither curl nor wget is available. Install one of them in an earlier step."
    fi
    for url in "$@"; do
        login=()
        if [[ -n "${ORB_MIRROR_NETRC:-}" && "${url}" == "${ORB_MIRROR_URL}/"* ]]; then
            # wget reads only ~/.netrc, every entry in it, so it can't be
            # limited to the mirror's.
            if [[ "${fetch[0]}" != "curl" ]]; then
                orb_die "The download mirror needs the login in ${ORB_MIRROR_NETRC_SOURCE}, which this orb sends only" \
                    "with curl, the one client it can limit to the mirror. Install curl in an earlier step."
            fi
            # A redirect to another host, such as the cloud storage an
            # Artifactory redirects downloads to, gets no login, even when a
            # .curlrc says location-trusted. --no-location-trusted also stops
            # curl following redirects, so --location turns that back on.
            login=(--netrc-file "${ORB_MIRROR_NETRC}" --no-location-trusted --location)
        fi
        # curl retries timeouts and HTTP 5xx itself, but not a connection
        # dropped partway through, so that gets two more attempts here. An
        # HTTP error such as a 404 (curl exit code 22) moves on to the next
        # URL. wget retries both itself.
        for attempt in 1 2 3; do
            orb_info "Downloading ${url}"
            rc=0
            "${fetch[@]}" ${login[@]+"${login[@]}"} "${output}" "${dest}.partial" "${url}" || rc=$?
            if [[ "${rc}" -eq 0 ]]; then
                mv -f "${dest}.partial" "${dest}"
                return 0
            fi
            if [[ "${fetch[0]}" != "curl" || "${rc}" -eq 22 || "${attempt}" -eq 3 ]]; then
                break
            fi
            orb_warn "The download failed (curl exit code ${rc}). Retrying in $((attempt * 10)) seconds."
            sleep $((attempt * 10))
        done
        orb_warn "Could not download ${url}."
        if [[ -n "${ORB_MIRROR_URL:-}" && -z "${ORB_MIRROR_NETRC:-}" && "${url}" == "${ORB_MIRROR_URL}/"* ]]; then
            orb_warn "If ${ORB_MIRROR_HOST} needs a login, put an entry for it in ${ORB_MIRROR_NETRC_SOURCE:-the .netrc file}" \
                "(machine ${ORB_MIRROR_HOST} login USER password TOKEN) in an earlier step."
        fi
    done
    rm -f "${dest}.partial"
    return 1
}

# orb_extract ASSET MEMBER: sets ORB_VERIFIED_FILE to the file the checksum
# table describes, which is MEMBER extracted from ASSET, or ASSET itself
# when MEMBER is empty. An empty file is refused, which matters when there
# is no checksum to catch it.
orb_extract() {
    local asset=$1 member=$2 dir
    ORB_VERIFIED_FILE=${asset}
    if [[ -n "${member}" ]]; then
        dir="${ORB_WORK_DIR}/extract"
        rm -rf "${dir}"
        mkdir "${dir}"
        # -o (don't restore the archive's owner) is spelled the same in GNU
        # tar, bsdtar and BusyBox tar, even one built without long options.
        if ! tar -xzf "${asset}" -o -C "${dir}" -- "${member}" 2> "${ORB_WORK_DIR}/tar.log"; then
            orb_warn "Could not extract ${member} from ${ORB_ASSET_NAME}: $(head -c 300 "${ORB_WORK_DIR}/tar.log")"
            return 1
        fi
        ORB_VERIFIED_FILE="${dir}/${member}"
        if [[ ! -f "${ORB_VERIFIED_FILE}" || -L "${ORB_VERIFIED_FILE}" ]]; then
            orb_warn "${member} in ${ORB_ASSET_NAME} is not a regular file."
            return 1
        fi
    fi
    if [[ ! -s "${ORB_VERIFIED_FILE}" ]]; then
        orb_warn "${ORB_VERIFIED_FILE##*/} is empty."
        return 1
    fi
}

# orb_verify FILE: checks FILE against the checksum table, when verifying.
orb_verify() {
    local actual
    if [[ -z "${ORB_EXPECTED_SHA512}" ]]; then
        return 0
    fi
    actual=$(sha512sum "$1" | awk '{ print $1 }')
    orb_info "Verifying the SHA-512 checksum of ${1##*/}..."
    orb_info "  expected: ${ORB_EXPECTED_SHA512}"
    orb_info "  actual:   ${actual}"
    if [[ "${actual}" != "${ORB_EXPECTED_SHA512}" ]]; then
        orb_warn "Checksum verification failed."
        return 1
    fi
    orb_info "Checksum verification passed."
}

# orb_temp_beside FILE: sets ORB_TEMP to a new, empty file in FILE's
# directory, to be renamed over FILE, and registers it for cleanup. mktemp
# creates it exclusively, so a file planted in a shared directory isn't
# written through.
orb_temp_beside() {
    ORB_TEMP=$(mktemp "${1%/*}/.${1##*/}.XXXXXX") || return 1
    ORB_CLEANUP+=("${ORB_TEMP}")
}

# Saves a downloaded asset for save_cache. Only verified assets are kept, so
# the cache never supplies a file the checksum table didn't vouch for.
orb_store_cache() {
    if [[ "${ORB_CACHING}" != "true" ]]; then
        return 0
    fi
    if [[ -z "${ORB_EXPECTED_SHA512}" ]]; then
        orb_info "Not caching ${ORB_ASSET_NAME}, since it was not verified."
        return 0
    fi
    if mkdir -p "${ORB_CACHE_FILE%/*}" && orb_temp_beside "${ORB_CACHE_FILE}" \
        && cp "$1" "${ORB_TEMP}" && mv -f "${ORB_TEMP}" "${ORB_CACHE_FILE}"; then
        return 0
    fi
    orb_warn "Could not save ${ORB_ASSET_NAME} to ${ORB_CACHE_FILE%/*}; continuing without the cache."
}

# Fetches the release asset, from the cache when possible, and verifies it.
# Leaves the verified file in ORB_VERIFIED_FILE. A cached asset that fails
# verification is discarded and downloaded again. The cache is only read
# when there is a checksum to verify the cached asset against.
orb_fetch_verified() {
    local asset="${ORB_WORK_DIR}/${ORB_ASSET_NAME}" use_cache=${ORB_CACHING} from_cache urls
    if [[ -z "${ORB_EXPECTED_SHA512}" ]]; then
        use_cache=false
    fi
    while true; do
        from_cache=false
        rm -f "${asset}"
        if [[ "${use_cache}" == "true" && -f "${ORB_CACHE_FILE}" ]]; then
            if ! cp "${ORB_CACHE_FILE}" "${asset}"; then
                orb_warn "Could not read the cached ${ORB_ASSET_NAME}. Downloading it instead."
                use_cache=false
                continue
            fi
            orb_info "Using ${ORB_ASSET_NAME} from the cache."
            from_cache=true
        else
            mapfile -t urls < <(tool_asset_urls "${ORB_VERSION}" "${ORB_ARCH}" "${ORB_ASSET_NAME}")
            if ! orb_download "${asset}" "${urls[@]}"; then
                orb_die "Could not download ${TOOL_NAME} ${ORB_VERSION} (${ORB_ARCH}). Check that this version" \
                    "was published for ${ORB_ARCH}, or re-run the job if the download host was failing."
            fi
        fi
        if orb_extract "${asset}" "${ORB_ARCHIVE_MEMBER}" && orb_verify "${ORB_VERIFIED_FILE}"; then
            break
        fi
        if [[ "${from_cache}" == "true" ]]; then
            orb_warn "The cached ${ORB_ASSET_NAME} failed verification. Discarding it and downloading it again."
            orb_warn "CircleCI can't replace a saved cache, so later jobs will do the same until it expires." \
                "Set caching to false to skip it until then."
            # Like saving it, removing it is best-effort: a read-only cache
            # directory only means the download isn't cached.
            rm -f "${ORB_CACHE_FILE}" 2> /dev/null || true
            use_cache=false
            continue
        fi
        orb_die "The ${TOOL_NAME} ${ORB_VERSION} (${ORB_ARCH}) download was rejected and not installed."
    done
    if [[ "${from_cache}" == "false" ]]; then
        orb_store_cache "${asset}"
    fi
}

# orb_install_file SOURCE DEST: installs SOURCE as the executable DEST. The
# file is staged under DEST's name in a private directory beside DEST and run
# once (orb_smoke_test) before a single rename replaces DEST, so a binary
# that can't run here leaves an existing install in place.
orb_install_file() {
    local dir=${2%/*} name=${2##*/} staging=""
    if ! mkdir -p "${dir}"; then
        orb_die "Could not create ${dir}. Choose an install_path this job's user can write to without root."
    fi
    if [[ -d "$2" ]]; then
        orb_die "Cannot install to $2, which is a directory."
    fi
    if staging=$(mktemp -d "${dir}/.${name}.XXXXXX"); then
        ORB_CLEANUP+=("${staging}")
    fi
    if [[ -z "${staging}" ]] || ! { cp "$1" "${staging}/${name}" && chmod 0755 "${staging}/${name}"; }; then
        orb_die "Could not install ${TOOL_BINARY} to ${dir}. Choose an install_path this job's user can write to without root."
    fi
    orb_smoke_test "${staging}/${name}"
    if ! mv -f "${staging}/${name}" "$2"; then
        orb_die "Could not install ${TOOL_BINARY} to ${dir}. Choose an install_path this job's user can write to without root."
    fi
}

# The default for tools that ship a single binary.
orb_install_binary() {
    orb_fetch_verified
    orb_install_file "${ORB_VERIFIED_FILE}" "${ORB_INSTALL_PATH}/${TOOL_BINARY}"
}

# Adds DIR to the PATH of later steps, unless it is already there.
orb_export_path() {
    local found
    if [[ ":${PATH}:" == *":$1:"* ]]; then
        # Later steps see this PATH, so an earlier copy of the binary wins.
        # -ef accepts the same file reached through a symlinked directory.
        found=$(command -v "${TOOL_BINARY}" || true)
        if [[ -n "${found}" && ! "${found}" -ef "$1/${TOOL_BINARY}" ]]; then
            orb_warn "${found} comes before $1 on the PATH, so later steps will run it instead of the ${TOOL_BINARY} installed here."
        fi
        return 0
    fi
    if [[ -n "${BASH_ENV:-}" ]]; then
        # ${PATH} is expanded when BASH_ENV is sourced, not now.
        # shellcheck disable=SC2016
        printf 'export PATH=%q:"${PATH}"\n' "$1" >> "${BASH_ENV}"
        orb_info "Added $1 to the PATH for later steps."
    else
        orb_warn "$1 is not on the PATH. Add it to run ${TOOL_BINARY} by name."
    fi
}

# orb_smoke_test FILE: runs the new binary once, which catches a build that
# can't run here: one for another architecture (exit code 126), or one that
# crashes, such as with SIGILL on a CPU it doesn't support. tool_version
# needs no network, so any failure means the binary doesn't work.
orb_smoke_test() {
    local output rc=0 line
    if ! declare -F tool_version > /dev/null; then
        return 0
    fi
    output=$(tool_version "$1" 2>&1) || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        orb_die "The downloaded ${TOOL_BINARY} cannot run on this machine: asking it for its version" \
            "exited with code ${rc}. ${output}"
    fi
    orb_info "${TOOL_BINARY} reports:"
    while IFS= read -r line; do
        orb_info "  ${line}"
    done <<< "${output}"
}

orb_install_main() {
    orb_init
    if declare -F tool_install > /dev/null; then
        tool_install
    else
        orb_install_binary
    fi
    orb_export_path "${ORB_BIN_DIR}"
    orb_info "Installed ${TOOL_NAME} ${ORB_VERSION} to ${ORB_INSTALL_PATH}."
}
# <<< shared install logic <<<

# >>> checksum table >>>
# SHA-512 checksums keyed "<version>/<arch>", newest release first, where arch
# is amd64, arm64, or noarch for a release that is the same everywhere.
# tool_archive_member says which file each checksum covers.
#
# Linux arm64 builds were first published in Grype 0.24.0.
declare -A sha512sums=(
    ["0.122.1/amd64"]="ae6860b6176c4109ebfd19c2356c2583a5b0e8b87f0e53c7342a1841eca7b2678246a5669447c52191b59d53423944095237783863e6f6500a841056ea84699c"
    ["0.122.1/arm64"]="c9a6bbb2f5f54ede80566ca5932389a59318fd14066251d6a30bf8caa8d1d1e85a0f372375d359307ac79e999cdf01f20c980e778d9f622b0dbd73fe95ad911e"
    ["0.122.0/amd64"]="c5e21a30eef52ea2447e978f69cb148658c94a4a1ce67820f067d8269150ec5cdf2ff8ffcc2012ac8227ff7c92181e30849fc4a8aba7dd1502495a9872bc4de9"
    ["0.122.0/arm64"]="29494781ec84c3c5708f0dc763ac4be5b3563592b9d201a2d2445b5ba80e79931666b571b2a31f971d0c67ae049d6242e44a618ed831b9fc1d96f4a4bb087eb9"
    ["0.121.3/amd64"]="1ab3db917473c174a7dd745fb77b1c0dcf5727c1316945be0789e90013e067b7aed62af89caa9ffa30ec01b3cfc9d83427fa4632588739fb769592c5bc530f90"
    ["0.121.3/arm64"]="76f88a4f61642ac0f5a1278ea9f463050a753d9f7290909cc4a9cec0514cf50d6caa2b7877ca4581f9be8810f67e2ac2a53e2d971a87f999fecbeb74f78bb848"
    ["0.121.2/amd64"]="03b4d9603e1a9ce16846b3d9b21f3a1b51bc05ed3e7a6a270fecd3e752073e07a647ae34ebbf735761a03f210e70d47d14411ee6a2a8b87a742601158afbdee1"
    ["0.121.2/arm64"]="ecbeb101d596d2c734d94b34913d79c578b0471774a85fa95e9a7b6b72851e26612b52b1034bc07713964001b5a4e8d482f3fe653ee255240086c7d92ed367a9"
    ["0.121.1/amd64"]="cf0baf65f01e3866d34b7c846cba1465d7f77a34b42f201cc495788256e4b62c21a5ac969d941c55e01af234f9b6266ae95ff911a285a1ed39b8ae9857a493d2"
    ["0.121.1/arm64"]="73b18c357d3a122c987e3ba00476457ff01e66f0450c238df6387583ae22215731ff11787fb115531b31e428fdae8368c7b41acfd6abd0c8879a89c0c9772f7b"
    ["0.121.0/amd64"]="f3bf07b3ba69aafc041180c1b6bef5b25c8cb232dab80fa14ba7a9431d8df00bc57846cbd3cf71036a7e79ab46ec327e3c418db1a5ddc07023368c12de7e876e"
    ["0.121.0/arm64"]="b942945392c4b6c5048251230e91831b3aa3a9a0ec7ea9438ed70bf8f627faa80b9cdebe54c3596ebb35fec8d0921cff065ad13def945a9a9f6d2ae74ab206a3"
    ["0.120.1/amd64"]="85f55687a3d31c396ee09a6f3c7c97a478e86d96e95e165640440bf1918a701f19c01a8774901918fbf12d912bdd276dc2c1837650724cd03a49ef3056292a8d"
    ["0.120.1/arm64"]="3f8aee1851de059e4a1970d6e665fdeede0953b42914ce6a7e9583a1180349f488b119208e0a9126182710eb37ed06ad681ef4eb896ca519760a95975a3365d0"
    ["0.120.0/amd64"]="6fc3500729e3377d9b6f5f6b6aff45824222283069d78be9a981a799149d8a8c2fbb7fede1f793cc366753593b06cfcaa757081865b9730e2a566b87fbfa5e3a"
    ["0.120.0/arm64"]="90eb82f6bdde778a40cf76edc9e1cba677cdace50977b471137611eadc6f3b59d1dfd5cb181db931e83ef222ab70b14191a42227a064441897f08a1f7fdef250"
    ["0.119.0/amd64"]="fb2b5b11eedda281be3f2ff22caeb24b3f8c4456098619e430f865c0a2a8427ae1e47cce3c9d74becd20eef14ac9b85b99e66b9dcbf302bd067717bdc122178b"
    ["0.119.0/arm64"]="ed2abcf24d14d58d4ac45caef9ab60385a43cb6f6f9f75d47640bbf79a49ae914d5f4238010ac12b85369227c4141d7ad3ec5b0f3fc4fe1adf40cfa37f5bce35"
    ["0.118.0/amd64"]="04716da3ba1c2bd570ddb7f4e7ab15f7c769fb704656617ea6fd117a1aa5b0e4eb0c9512ea611e47267b8136364e660d6c395fa3cb51c83e44c028ef296659d0"
    ["0.118.0/arm64"]="fa90a46ff110f32382565b1449472a0f794cdb6bc192877062b833047655ee55056ab812268d23a7265bc2089e659f760a2c41f5d5993d9f285539ff3d4e4d8b"
    ["0.117.0/amd64"]="01388c7f6d72685a6b1921e3f4f1c5c2c9cda33a0533cf9a793281c77c665a85a0c4c1c48f7ed6a27744d2fe0caefccb54993038f7adbbc9b0a1fbc9dc24b14c"
    ["0.117.0/arm64"]="f38d130b80e54c3efbbb1029ad2015b96130dfc9c41e33a6d786e70fc47da27c36ed51bfd988365cbe966736a41612ea39a68fb5b348d69047d2abe15d1b4a3c"
    ["0.116.1/amd64"]="ac511a928eae95123089f778fd0e54c59ae13a22df8b6fc653acdcb69fee767c62be8f67d880e6736563b899a56a19508aad0f25851cea57d2f180873a38e477"
    ["0.116.1/arm64"]="a2bb06495c50a39194e6f66b18c8f16076c34f6ae3b7cf17b2dc4bdec825befdb192d0f6e9925850ee9b962e3582f887c6ff5ec526f2f3db245a654f522e909f"
    ["0.116.0/amd64"]="a2ebea6ba48bc7213269ca20158fbddee996a014f62fff6a7713fce0b8eef14a7e47c7b7f4db37fbefcd4eeb8475cc6844eb152b674f7e80473d676b25a06fcd"
    ["0.116.0/arm64"]="5a5c40768ecdd9c605ac759b48a6034914ba82bc027064f8b19443439e21b4b68f3606271f04fd1f999d8a104846c76cc8f19de251b9b78d816f32fc57d90072"
    ["0.115.0/amd64"]="485589970a9e0f1af5150a901521ebac79de449a48276b6e1559a2ed8599fa0d62ef0f5ce17c0dce28b80760280297ab9fe0e630a4ddf14e7528566d082100c7"
    ["0.115.0/arm64"]="afd30c4d6ab9abefc410bac8e03a3768cd3dd95d70391d47728a21d2d8cd3a4309aee777e9212ef59e934b28267e1b999e4803df974d2107decd392453fdcf51"
    ["0.114.0/amd64"]="8803ed0420400590906c15ccbc86d373ae8dbf4bdd8a1c86101092414fba76e18bc72c11bb0bf1d0987d66dedcb2216ccbb9dd011f152bbb5abf5eca13be37aa"
    ["0.114.0/arm64"]="9f3469bb1914bfbd4b038d165a3b8e16dd203ef2be97ae0a6044ad3dc6a3f834c859185aaff4a96aae48762559e3ff9779f7d61a7577b50ee7445efbb60337ee"
    ["0.113.0/amd64"]="ce46bd49b62ada888ca6f6e94a678e3349186202c184ff9465d08d4e98742a28f28fd0df0cd77abded5aadc992664d2f4c79c18de8bb4090cdfa1044312491e6"
    ["0.113.0/arm64"]="9d00ac89592bd0dd886aafce31eac46f3af720eebd8edcadd1ca5c04c8adf48a64d0a15fa5b4667fd3388edce2d3ed914b46815957af68fb571e2ff0a2aff54e"
    ["0.112.0/amd64"]="82d162a2ffb6f5a3a5c02e20dbb7a28da428047e7f19558a2df5b2ec64eeece63859d11429f90a1bfbe6d2233e8b08b3f141df8042e3c5d24867d7b38d6e8d31"
    ["0.112.0/arm64"]="eaedb221cfa274eef76328e2954672f638cdfe540b99d676d4cc86ddbe01d1613f438bbdd68b824b93cc2344cb6058d112173b417d07d3635310c7182a39f8d2"
    ["0.111.1/amd64"]="09565f3a094ffc263d5fd06032966800f2de34c4b37fba2fd3c27194e5fa605e550d978018f84771f3cbd9d3c1093dd9544700736301faa689a993207434690a"
    ["0.111.1/arm64"]="3bc6e26c45594c2724f641da655e3e46347558b798dbb4e84b0fd77a30907ea64dba03fd8c9402d67c75c75daddc39988fa7458c5c7146d2d185bcb2393da0ae"
    ["0.111.0/amd64"]="f4d759d7fb6871e6619283eeb914281d87579e0a9c3a1d7e0088fcec5f9307cbd0614fc80d98179bf532120503154566b9fd5d9530140a82e71cb01d9f7efeec"
    ["0.111.0/arm64"]="86796f9755fac3af8813711d2b5bf1bba494e1a19ad054f1faa37f51f442d6b0327d8bb1cf23fcb38772b8cbc7f3c303a85e2567325e64b1dae0025dafb6d905"
    ["0.110.0/amd64"]="8e6024dcd6d2a54c53dc409fda957543ee01fadcd59859669bbbaa1c1a1efda53a044356823bb7cad2ca783afe73cab005cdd8e94089fd990a6a066a6834b642"
    ["0.110.0/arm64"]="a370f25c5bba00820cd5a92d3d177fe48324d0d27286b05ed373c689dded919a6b82f942cca3c92cdece87b5834adbf42fd60c3f769e15f66509396f34e27583"
    ["0.109.1/amd64"]="153e5512f75d69102d3cf245f582a8d3a84335b9edd2f168e1a5bafe821812bd7e2bb841ea84b037e0edd4946a92127460034cd21b4041a735e76d8eeb769459"
    ["0.109.1/arm64"]="76ee29fff61d6462255fe324933ef87534fc4dffd84a3334fd4e83f0bbe98de4776497883af9fbcc836333a930141cd080e1651e45618148f4ef818ac8c47764"
    ["0.109.0/amd64"]="63f1a7c0cd5085dcf2184b5521545abd22f7bc5570a0222c39c8c9847661daf235f4e768fca3be70ec30706c498093b8e9347bb613a4a661c013b4216ead40e1"
    ["0.109.0/arm64"]="353675b00ef8fbe2055ce0e20564b4e7b3169958374e5f45569dd2a6a4927f2afa55cd8bc5e479db354e283c16f4163f8163a79c32706dc54a94fd03670ba707"
    ["0.108.0/amd64"]="41a57eb4559caf543d7e5c27905232d87d4ee1de5498dc8c3eef12e440b1b03792048bd8aa248535bce4d3b2f9f0b1324dd4eff2a3f24f83f7f3ff147e3f61af"
    ["0.108.0/arm64"]="f5b2703b058da1fd2751b258311959cd0d74fa4fe966fbf59de2e1677c91681234cb1ba09c2b535830466a9a93e578fb049cec26132195467ec7de97ef9cc060"
    ["0.107.1/amd64"]="df17961cefd444ad44b071d0dc7fbb38189b484f359052504046d7ea849e92a82cf8373336ffb506cb5b66b7326b817151c0e053b05cbbf1d6776ec789ba5be6"
    ["0.107.1/arm64"]="e2b313fad5e7334523a8de9bbc933a4a181e92b5c375a9c66f1f1bd2b08e1d4dbe900b14aa01ff43cb3d2d4a204a744adcb69bfdfeed7cc7a741cceada3d8b98"
    ["0.107.0/amd64"]="b8b88060ba4c5721f21d8372a91e12d5cbbb49912057be1ad4fbb43a6238d461c06af82181ce1e8dc85d676b76bcc8f23ac54665241c74025aa90701cddee803"
    ["0.107.0/arm64"]="a12c6a772bdf6d0a5cb93c6b3d447b0eab387199e0d2c6927b9d4ccd6efc9be9e0fa1cdb193d6cdbc5fd41432a2038483253e9feefe47405fe1f85c19cc551e3"
    ["0.106.0/amd64"]="a7ccaa3762368f0437236f031f1c41066d39a659594ca6f3f249541b560c75947391050d45993a594f7e3b8e1ec680ca2f4fa85d4e220f81f8e36886f390a902"
    ["0.106.0/arm64"]="b5603d513ba247f0af173aee96b766701cc40ea4cf5ad10cfa26496abc19e9832aaac954c53aa3bf89dda57491be9a587bd4d08ec35ad0c09f09d3eae7a556c4"
    ["0.105.0/amd64"]="03e0f10bd1616a3cb86e3a3f3c72c8c98751ab6bd05bafd21cdea5cd88c9e984770cb3654737ae6318d034aad7446a7bcda06f0664fcc20992af3f357d26f376"
    ["0.105.0/arm64"]="e1b1d5c764121810e9184d87355fac30f34312a6377c13595cca8946f7c7608cb9c3c90def3d7d4068ed86768fab5898a241529681b81ecd7965c3565f706008"
    ["0.104.4/amd64"]="f102f75cc0a6f99fa55516fcdf5b1fc78682d42b17bebe8e5e55c47300d1cb2dbde55a99045b682d50b55e07773190a99862aec8c339cf7ef308f7c10a08e7f8"
    ["0.104.4/arm64"]="7b64e0396ea95392027d44bd25beb3a4d59456f7b59653854397bb954f8a7be0a735e2688a5a67022d6709f9e847a8e5bf711ebc394a7e2e185cdb949f7518f8"
    ["0.104.3/amd64"]="3a3cdd64acc0f87208e2f3d9689d45d830ccce207fb33f0bf2dbbcc312f887d7d9c702474af67d5c7b9981141dfbc9be12acac3825ef307bd483fa35ab6aeebd"
    ["0.104.3/arm64"]="1e22db0a08e61ac3d681555a43ca5108e35a20f12cfa52b0fdc71c4ee94ac50841ebb48fa513e882a5b1e70357730e296e61ef22c48a9f496eb4f57d5691cfee"
    ["0.104.2/amd64"]="7f9798a63cb94e36a5a924712d1a87fc6d75a6176fd14920a52c532d9b164d0d7032f476b595778ac46e33544b4b21ddc5d6eb32c0c49fb032c89369f35d585e"
    ["0.104.2/arm64"]="2a02674276744fba8c7d5b14483bccc42909eaa5d92bd36a0ca9cd7e83171364d3843bbb7b42e9191cb700fecc7fe6923b46f41f39cb010622c430e35f19c834"
    ["0.104.1/amd64"]="0242d1f05182bb8458861d7f6baac8ce892d502fcbbcb8e620e5bc5b6cf967aa600f2922743e4825a951b206855c3be09fa37223f1b69b2f965f0373e31ce3ce"
    ["0.104.1/arm64"]="4909dafd920108e4db3661e1bca977e29de843d13e9ee7c0513d8b433bc57421a963c2e84691ea1d6e5d9d23c0ffa81a70b106afc860fba62c8ac809c6a587ce"
    ["0.104.0/amd64"]="cf7cec157ee6f6485e4903407a685d1958b9ad9abbe97fc6fc7e789275b2e35ce1e87268356bd70d0daa6e61eac17ae26b26b40c743a8d8e4c159ad02574aa3c"
    ["0.104.0/arm64"]="e20f2589e6e8cf6023e6752696007459c26f6ae77b45573fb3f29cb4a91e172f54df0486d8ce715d48b935dc2c35b5e43db62d67b84324ac096aa26de59779cd"
    ["0.103.0/amd64"]="058b335801c1ffc436ba67cb0be4a3c3089c69ed77c245160715b5b25227cf0d1ac9673d1021f97f2a649fcc701322b1a29809760f3a06be7ac187043846c509"
    ["0.103.0/arm64"]="f09b7960c846e4a306b46a1afbef411d48f0d12efbfeda0cee41abbca0a86784b427b82489fae33b42b9a8e4afb1eae20312ee4d8e54839ec527c50377653f2c"
    ["0.102.0/amd64"]="f483a785d6b0570591f6877b6ebccfb0334c25904545d60027b641111560b9f3487b766a5998159c63d7143602640ea89dc9dc4af51069a0564cdab17b0f6d87"
    ["0.102.0/arm64"]="26bb1c0a619c2de8017fbca88869e3e5a59a0ae4bf4a788dfa740cee306618f7e70500b1d2371ac1ecc2e98cd8603668fc30b77457613269512cbf2f3297a466"
    ["0.101.1/amd64"]="fb208b648bd2e649faaba18a3a5feb52213d6ab928f368990b66461505da796c17a103e87d27f02991280ff68fba71ad1721a04ec3b33634e48ba9a8a9cb4b1a"
    ["0.101.1/arm64"]="a55d84dabc4684a72e16b8cba75a3ba4d0167a477e677d2911f164ea0826eed25763f991335af9709c19bb74bb58107c95b497932ed4c20c61857f1bf9f1ea9e"
    ["0.101.0/amd64"]="39434b9962e56ccec37fdbece2e3ae9be42dcc13409b0fdee169555ce1e7f43b3db6f85590d5fa4962f2f1b6e36a0fd179d15da868fe056bf5e8f380c252bb58"
    ["0.101.0/arm64"]="cac0e7139e607e33b52ccec0db2749a1d03e8df2caf043b8853172b2c6c33e1612fe2ed43dca23621a7c1555ac5a4c2dc81643f3f82c8f6589d95ecca9a20433"
    ["0.100.0/amd64"]="9475a85c053ffb44c756ba157c493aaa6a1b038d6ad90800c3b3296b6bca975d4aee56d19f113abbfdd74ebd297081da8b23f9490905b9be6bd3bf128b619644"
    ["0.100.0/arm64"]="14d1347d4613ba37bac17dde832534d0e25eb2efaec49ba38076a8a2d976208f942a6bab6da724b2ee43f90990a9523dfe18dae5a5a9d06660fbbe80af2fbb0d"
    ["0.99.1/amd64"]="1e0b01f8627c225e06250ad624529384d6983cdb4eaeb511b34591a5003379e59833c0c6a5d1f80261b6d3c94827303dff8c46aa872b8c05fa32ccd989298a38"
    ["0.99.1/arm64"]="09c39b33293bb48f1bb141820f31e782a051a4915cb6e282e50eb0517d929228385e8ac7e15bc3758e12d2d7b14acdadd4e4b0087ac0659aeb10a9e6e9350833"
    ["0.99.0/amd64"]="c3f194c727b1f915a749aa7eff3b37cbf747980f2dac53a691c5d4dd4c7a9df5506e6c667014bb91b1dfac8c0ef1c31be7818af64835e3b214d37dc506df0cba"
    ["0.99.0/arm64"]="d2ac05d1e2724e4e2a5e5ed055da85e9050f1edda59d960ae18ca3780d92619264f168b00adc5e9684c9afe302cf5f751609c84bbfaf369731baa0ed3892a4ba"
    ["0.98.0/amd64"]="bb6b9960c6c353756d0e8f292f5fd1d37e519c8b52ae1f5a0a03c988e0393f09aee794f44b54d35bd5c3db2ab503f2904821415969fb4da65bfeb04b048ffe9a"
    ["0.98.0/arm64"]="8def33e46a02b0641d6739b1ad2d5a7e45793f7c2a3f4400534b6ef1f421ab2723d6b18004bca97d7400e5596b73e733f71fb42d471259c01021cfd897588a53"
    ["0.97.2/amd64"]="832216c8a768519a1ac11899663e4b9cfb4b6ddde2a30f992bdddf9d0a6f4299ea397eed19a775e43dfbfc511c7faf7ca2bd3b9a43f5e5e945b2ee744519e6d0"
    ["0.97.2/arm64"]="6f05daabddce8c682693bc246340c07a5a0156e7827b56bdf07f2a1cf327eabbaa286124485d1efe966b29e2545c12905be2f453352db20756584b9a828ceec1"
    ["0.97.1/amd64"]="39e8852bc57eb188032dceaa9a10bb41c0cbae51aba0b7193c8b555e379235710913eab3d9b73b8749537999792a2bf640be0315d99658016e014349dd840c6d"
    ["0.97.1/arm64"]="1d0bc40258ecab05aabfff6464287b82cba30d794c9ad969fefc6362864df08663b33289228588cdaf7cb95767a8c16e0005b15d26f4a46614469754cda25d08"
    ["0.97.0/amd64"]="4a493fba087e2464aa0cc5eb1fb0153af50b800703493b29258de676adcd8e2d02eee6527ea9b502983f2993eb24601142f9a2061db9b4b16ac44ab037418749"
    ["0.97.0/arm64"]="bbb9eb1d65b7309823e31f18dfed72448da116d95343bf1e600b1529ebe71e410489b63bfb696711bbf65b45221c120c0371121832d242e8e7e6cd2d3b41a078"
    ["0.96.1/amd64"]="0f0ff5683e77236e3a12ddf558d8a7f0168f9b01703bb961520cd450ea08a2aff3990f74a6d7525f60e9fd93f5d62871c5ca924ff4e4ff5cda9179079a638ffa"
    ["0.96.1/arm64"]="8e787afb734f69dabc4bc261a5e04cfdbf18b00d474fa898ee6b33384ec619571a548959f9411db03f0bb46ba8c300c21ba67d8ddfe2b1354a17177b67934729"
    ["0.96.0/amd64"]="f80b9cd064241f5401be229dd82460818dadd7a73525a79db100a3eb6372ee88f9f9ed398cebdaf0490521e9d81bd37d804a644c0754275e4bdbbf04ea650155"
    ["0.96.0/arm64"]="1b4bb9147fb4f91c99b18def37daa576707aa94fed0c4cca3094fcca54f5eb26e6dc80242574935dad1460b3e614dbd097f5288b066d355024af72db31863298"
    ["0.95.0/amd64"]="3db752c844a48cec140df1285be2bdd1927e65cad4d0368e0500442d1a98d1ffb85fa81e423f984d6433b8c00346cf42193332c41e6ae3d339cfb9b2e74b76a8"
    ["0.95.0/arm64"]="a7af3789fd3c6c01ca59dbe5200c46887678f22b385766f9a9f7c11da068805ac4bfd37a1fe711893f8c9175e45cc3d6e0432692c6280e07097b186e2b1b1874"
    ["0.94.0/amd64"]="9aca9a6e80bf612e6bbbf6d243ade53c4f44523fa7bc6aa5235d21a4c21cbf56967ce4e14bb8eb6e80c5a97fcdf65eb5d9631ee9a22fe047e6017ec331ea40b6"
    ["0.94.0/arm64"]="105e7ed325d7f02cd1bd9b13bf4c12755d2596b866c43a6cc44305770ca9fe30510b16df5ebc2eead15ee9522db4a7c65c4a091d767a683b2fce577eb50b280e"
    ["0.93.0/amd64"]="dc2714a3e0a3ac60daa33fc74d01fb83679c023e545a19bc43d2e65ae68660a76fba2b3f7fb7f1c11680ba1cd2950260d6220b1c8d6c1bf156663d86a4e2c642"
    ["0.93.0/arm64"]="b392f4c4467ea7b8d7b77bb3af5c0017f9e912ffe2e921f29a1e5cd45b333072e29205ceee070f9a75a2170e21dd5dc5a515a2406bcccb26d9b86eab248bf5d8"
    ["0.92.2/amd64"]="7eca1366c1ad88fd0e817d9beb6b1575a5ddd7c30202551f094941c483c49fc2eb48d339fa7013eb315e107cd74eb6cfa49adef1e7ca4950892ad967ead05925"
    ["0.92.2/arm64"]="6a540fd600100666cdf7625b28ffd4593a4586b8717daefffe94b66ed10cf06b96f563475640d0c21c264999ec7f8380f1d2516cf51eca91b535515eefcc824c"
    ["0.92.1/amd64"]="50b03277eafb6f77456b059a0afc115e34e8ddadd21096053a5134d558963659136fecd0a874a58d96413516c5b7bc137a693dc1a01146d912dd3d8ecf3c73c2"
    ["0.92.1/arm64"]="d5b6e8fbe22989c11c723116346c55058f91d89802026c54a9fad6cb74eb83bad0cfa7bf94a6ff08c6dd7cde0e00d4144dcd5155e6fda2a12883f7918d3afd95"
    ["0.92.0/amd64"]="5bed69031d3ac986f55d4e9a6a65dcbc70c6e431fdc6305d7d540e1b54c99164fb6440d9424d4be587509c766489fceb6e6ed05abf9c167619a43928fcb25f27"
    ["0.92.0/arm64"]="4921b60077c6828588f33c5beda0ce03cb8cf6718ebcd7dc1625065483ca6957eca23932fa5a31053e1ba4bafb9016d14d77d6f04a9101054e5a2f9578948c18"
    ["0.91.2/amd64"]="e74ed440a58866f619afd577f5d8d8c7f5a3d580525dda9faca6e673675917f9b99cd18e0ca84f0c279adaea1a13a2e36edabc37eadf01d3523cd1bf4fef6982"
    ["0.91.2/arm64"]="b2847926feb095c942d2c5c26e5cd0df9bb74ae0fa2283d2fa3e295890411d6d61df1a9692eadfd92f208c3ad412a59e644c13ce02a501b1210bf8754fcfd50a"
    ["0.91.1/amd64"]="7c85882f5b91d7f19d8e455ebe68eb0955974318ab472c8a0a1797d160240b3fb29ec9c6bee6612ee1ff7178c21ccb5c7d012eea831e639238db9001286abf94"
    ["0.91.1/arm64"]="441cf5b081c82cf706c3609cc32bfe286bdf67a5d04acd7b818db91003ff32c124d42c26f8d1df01da782e1f308a4580882cb4776d040831c28d0d31be947bfb"
    ["0.91.0/amd64"]="3bfd48c586bfb6860fb134d7a720e5cef84d08f92a1ef413dd4760c44e0710952dd8332e3041e4eaab167dbd1eb4835765191cd39b062b5a82590bac2a902deb"
    ["0.91.0/arm64"]="87c25ce5d5a39e9f11ddf88a8cdf868c659314017d5d1a03a3aed1a50ed88196790ef51899dc54c042fc2969561ccc0bf2c0642c2830b2753e082595061ffd3e"
    ["0.90.0/amd64"]="89cb613b5e88bc7c444b16625b20e59b4a139106b445e5d866622be10b76427f2821f4bc9bcdc99a9d07d9e0f8b2771b9c028adf0b873081f03ebc304e2bac24"
    ["0.90.0/arm64"]="b9059d9c0c5fa98c7fd73d940f66fc9901bbf3ec4513a3813fbb828b3817eaac8fbb92b05f6e510acb5b26f87467fed0d079be67e64ee7b640fa8dd51ade4a43"
    ["0.89.1/amd64"]="280afc6098bd2b131a2eb2d5491617ebdc6efb754bfbce9fb86511b755990119c9f2fdba017a88d892b35539c3a6f6d1536bb656703369e376d9533b44107804"
    ["0.89.1/arm64"]="81bcee4e208ea6c003f2cafd7b24dcb0358cd4a417ed38fc01fc2bb7eb76e7a3ba279788368fb9cdddcadd6a97143c45740361e0ecd41834f1c77fa14fed245f"
    ["0.89.0/amd64"]="9cbef9ea6846a9a7eada6c0e20f2d6909cce84355acd933478c8274ec8846c579dec83e18a81944a6db932bd94ef8d8229649f6336c409c83fbbc2b68d58b6ec"
    ["0.89.0/arm64"]="c5943c01431162aca99ae3fd2f03fa75dbef0348b158e2bf7d941bbccd412bfad9f064dc04cadbf2c2cd6dee7a5a5de705c6d41a8c0db6d9f95e33ed0624cd09"
    ["0.88.0/amd64"]="3ac7b561422ccce5f1a8e61e20a676d2b592c4bb0e99c2502ed3bbcc2bfe3a7c3458bac9c56cbb298a9cfb0a0671892def8a039e93ea53249445e78b23b62946"
    ["0.88.0/arm64"]="bbcbeca2b4ec754ef3d97f106be7bb6fae483033688975ba5c1cf23ea36ca96032994ae9ab5831552b8c3bfc5db6fb9e1abd380651c231031c5df120b5ab0b8c"
    ["0.87.0/amd64"]="aea49b8c33cf67270d9b484fd65873b233edd7d96e2e67175906429e97ddb75b355a51f8a29758b597f11176f7dcdda91a03862767b671bf36f3274a1a72a816"
    ["0.87.0/arm64"]="a90fafd6e119d431c53902b59d65f9ad86db6914d09244876d78a212398832c4f2982714ac7f0ca6a8e99134e3a34fc756bd96a557a7120cc3c12a677ab5079a"
    ["0.86.1/amd64"]="86539bec98d0fcefb9c50fc719022dc851c1bdb0b44020adc62d20980836d8effb96e2166812c286fc4d70a92cd18e1a9b015713225ca1343aa1c962cff2313e"
    ["0.86.1/arm64"]="ea1adcc03fa127410d335c8049d694234a572f8bcbd8a890296d5f9c39ae72eec1bd8ade34204013a13c0a25068e4173ee566147286c0d44e0925831ceeb3f3a"
    ["0.86.0/amd64"]="ae7f100f3efe03729c1d4035a3e08f89791591cfe5fc783b2b9c06d3ccce4d071250de01150eaaf68c662ed3210409f25d22a4f861c7ddeff12680e3ebf8d2b9"
    ["0.86.0/arm64"]="593fd6b67d0d1cd8c2a120c56e1b0012a6a1ab07630dfc3ba1cab4b6210c010ed806c083e6e659bb36c9a4c518f94a2514bb785c0d4e772bd998fd53ed4e7e44"
    ["0.85.0/amd64"]="02f334574b3e9f84589e60d1f43e95c2e5788e9e34311f53be9085c38a54f5892c582350dbc58e4dc22c892de72f7d13ae9e4c1c0c2062f041767b030670395d"
    ["0.85.0/arm64"]="29e87b82718c059887b05b153c917741a1188356bdd0ca1e27018b2ebc467defa92c6e2c0e3799cb245b2fccf9a512373acea403fa374b0e3586a1465219967e"
    ["0.84.0/amd64"]="bca5ddc4824f8ef0216154a3ac0dc1f8807e0fe11fdd64aabc10fb62e0f8d094fa715b969ee32f7f0e7cff935df80a704793af7c0755ccfd0d5c8683fec08543"
    ["0.84.0/arm64"]="d3ccc18933ed659d0b51715d0e2ba8748d5b9df85a2b5a5f44405cb87e2cdc387a7946c165e03211defd503163579bc2c2b575f93d4c8270bf895d21e5de1b24"
    ["0.83.0/amd64"]="83607ce30157ae9ceea5e8f23cf5d07e0947cd4a24be6c6fec271e2b31fc7379ed8258ffa471873b8d4bb0d9ccef0cf13bfcc2251bc39fef22f7db92b282fe4a"
    ["0.83.0/arm64"]="7b6f30f18cb831c08b594f3f9ef84406facc4d79a79c50b7845e924d4eba97cb88f12dfa64adfab3e9902257eaa26dc442e9a97dee98be20e80b1e6f45fac482"
    ["0.82.2/amd64"]="0300c6831da93cde00196dbb70dca32c68e57179f54f9af9f83ff5e89193c61da72b7d5dacbfc7ec818eab525ebf2d478e98d416f508657c21751895a7ea74b9"
    ["0.82.2/arm64"]="9f16228ceb209428a6ee06b86f0fe8b46e2112341175a597d7a7c76e5af26f71bdf37507dc9370daaf8edc7ba0817954df755ec436f90a47b2ca53812f26a73a"
    ["0.82.1/amd64"]="cd2e37b541b35b3bc0003dfee6dbf7f9d11dc1bf94aaebbee26750ec51a4b6019621a383fe2816afa7960ccedff2e9d3940108ff590a1d06272d33d651a32fde"
    ["0.82.1/arm64"]="bfb6076e80a80116cf7cbe309054ab4e687b13effed24bea00987ac708ba4ecf957e4db0b7176e6c91673b4647d61f0a5f7be31b8a1228b532f08e86e1838dc5"
    ["0.82.0/amd64"]="de3a33ce5dae26c8630ac6ab53f95cab7051e80b2d60c8e104184c4a42f77a3de74d6a858a8ac075fe73f019fc5768649bff1474239ce558b898ab80ee679214"
    ["0.82.0/arm64"]="d4f419d0a7208658d4b5d63fdcdb75cf1b365990610e37476d7bbb65b71c72a1a9f81ea6761ca5941bf4d7221301e9d49537f5039f0fc0049dc6a55505af86ad"
    ["0.81.0/amd64"]="715ad9be64b5ad5961ae8371c15a854b6e6db91a5ea69919915d5358a00fab64e9a9d5ddab155c32db2298e2b255c96d7a8ac382c6db9054d794b5a90e23394c"
    ["0.81.0/arm64"]="c820b7a14e855afdeb4cb142128f5c8329bcb15f56e6404195a38e969ff31ea8b325974cf62126e25c152c5ff9127d37448029dc524f015ffe15108491cf4658"
    ["0.80.2/amd64"]="732190b7af02ce3d56d90151e9e0dcd23439570111c0aabba8c242ba9717f6743d6585cd9ff24f980840414ff8d82104dd443e3e4580199224dde9949ab144d2"
    ["0.80.2/arm64"]="a13c33703a43198ec9d83418cbed621b30d0f1a864ca047933b58805bbdd04ee393566f147860f91f53b4841528fff0cbc92674438e94d9ed401b5e9ecace643"
    ["0.80.1/amd64"]="a19f09fce9fa12b6aa3a91fdf572efb28b0c59a5709799eb219a1dd41ae3f0c8072c41f648255b59b0dd6d5aaaa37aab331fc58d52d6c5e2a030208cc6dfbc7a"
    ["0.80.1/arm64"]="0626a96607d05c3fabc64e224a833ee5e2a0a1a3572d12ede8339bf713a910962abb5db0f9e66fd706c13ef2c3ceb6bc37395e7e6dc87f0e9e53bd22d6450121"
    ["0.80.0/amd64"]="4a805e2f8368605142fb457a2e2aaf7ddacb44341769cb8be52d6be6f278852447b3d8d26f8ad0cf683d4904c5e85ad08fc3e3e6cda9bad9f383de7d2c630146"
    ["0.80.0/arm64"]="8b93d991ed1d157068f42075cad5d99d2e474c46da4da2df3a35dcb423f34fcf3f12df0b23cb45be450a21b7b2561f4ca8670fe7ffe6ef44d4ab14144f40b331"
    ["0.79.6/amd64"]="dc22e1cdefc1678e7006081689d05dc419ba5c9f4a4d13a8aa8e8c91e7015867a7d98046bb598231868200096bd9eca4a326a79a8c58af82c7943a2f025f17fa"
    ["0.79.6/arm64"]="8f15df75902712e20abe2851ace7bb504ff96402a25431c0bf5789f33183d46aadd548b47af5df52fc5a3308b5f778259c8b9939e5efa5ee553e1ff8208b1c99"
    ["0.79.5/amd64"]="a1dbf9266c619b345f79523543456f5b0e4146e75d67d2561a1126deaebe7489b034992d856491d0bcdb060c402ff0fd8585a136935eca917b16c2aeb2a73170"
    ["0.79.5/arm64"]="3220cc07564c3d122e516c24254e94117a48b1b05061b32b79b0901ed3a282447b365dc8c564bffc9c1e953d946109f5785a5c7f3aa62d0e83268809e6705aae"
    ["0.79.4/amd64"]="5c79b6b41d8dbacdf475c9912b7fb6da735a319d8f1d111dec983458e9731a44ab8af2d2b576941659e520ada69e4858e3a72047721bb32ecbc75c893658d3e1"
    ["0.79.4/arm64"]="e28c8537f3e31f91b5af4d11d1d69f2bc4143a2f3edb5e9f1f721971c5651698b212addee077f49566d2dfb87e8a3f723dd662b7cd8114ddf18d6e4cb660c800"
    ["0.79.3/amd64"]="6c0cd6f3494dc81bc20f4e7067baa4f6aceb53c9f74561e72fdbcaf8af8a747f6572207471f12700e4e8df7e05ea7cfac30fd3564aa14fdd06aaee24b5383f1e"
    ["0.79.3/arm64"]="861acd59add12dcada0c412a837e28a5fc734e5f8604cffa46230135347c35406f04c5235cf9e9ce7810a946f561e47a7362fcb735388666826809bc3f39d20c"
    ["0.79.2/amd64"]="2a46d292eb1e80b4888c61089aba01662c16c1222a29c7ddc6662902a1bbbb7107b199132c923aa4316a728a416fa019d9e930f795ae60b92187d3e92ee6759b"
    ["0.79.2/arm64"]="d31fb249dfe672c6c038dc13aa743859c3e62999f77028a34674c2deb3b8dd80893cc6a473943747ff9bd72003d46a86fba13c90b43faf6549900f0155cabc5f"
    ["0.79.1/amd64"]="f82cf47466e102cbcd7371438b7e35d03a84e88101b194fff2f652bfcf3eb84a274897227dad69ebe0c5abe3b3a7a800e8ba01169b31fcc30bef68e740ba7858"
    ["0.79.1/arm64"]="591dec1322c677884c09b7599e224b7078ff178ff2bb6f1a3400031e7e40bcfb12d56d406368782c5ffc17a47a43a1d0b3e32b8568e5c35b01fe9304b48b48a4"
    ["0.79.0/amd64"]="45382138787eca989f35c3099f9631d6dc30d40617927406f02f37a114a71441cceff6fce3bc44e15c52a439fef5f3f8854d7f51262d282d7e00686631477f05"
    ["0.79.0/arm64"]="7ba73f6d88bb2dbb373fb4b62281fb6b79b8a42ee8bcebbdf3babb54923897e54dbfac86031747fa29c90f8583b5b69b698ebe740d5f557287d3b624ea906e77"
    ["0.78.0/amd64"]="10bb8c70961d9e66f93f8791d460856c78a8bd46fa538f9094b03592a087e1b4f5b7b2c8738753a9dc3ba81e8cd569ee6b7d54717b7fae8f4111870826772afa"
    ["0.78.0/arm64"]="91040b465a57dfa2b6706810e2b5ed109f97aae3156417027bdd82d2f3263a8776332cb6e557204afd699cb6007482678f8b9bb230a41502e377f337ee799a7a"
    ["0.77.4/amd64"]="5744bf5452f2c79e9434bd3840ea65c6364e737623d5ccf1a420a8b9253e697fbdbda86565c96770a4fb9089a298128d4811aa7f577804df2ab8aa32bd4e42f4"
    ["0.77.4/arm64"]="a8ad43378a5e91024547fb811d226d1af1a8dba4810564949d9861f9591133bbb2158826498ec0b330d1696139e981481c5af86875b5ed44e97c5c651addc1bd"
    ["0.77.3/amd64"]="841739b70ddfd90ac397e060166288da9c92a0eb4ca71d651f3bd72aad51611fd12200aba7b427e200ab661cfbea8d4b302c4e7f65e4f6b48d09eea25a43808b"
    ["0.77.3/arm64"]="1ce0af68bc3a21087fd44f5b502c58e04dde018f923380f3851ea732e386cd65c810da52c7507f7a97b2cc0884e46b278db06b5920abd6abaaad2321d1fe4d98"
    ["0.77.2/amd64"]="cc24910c319f23072b0c79023953f40949e14cab04df279c2a4a018ded677239904f251bc910935a152e2b73a6cf77740466e7ae63eb54837f155a4517f6a594"
    ["0.77.2/arm64"]="51e1e58e4f3b2f655598b595dc7dc1d40e985aa34db333563908f2494888161639f6c510aeb54423a0a5ca9a6a677ef453b7723ab69a76dbe324942045789cf4"
    ["0.77.1/amd64"]="dd5f1a397fa5bd2d6e77dd11463dce34d5ff34fbd6fca4f30588b115b2415692684e7772bbe775d1224b71b57907f4a6d473233d4109d36518e957a241a48c2b"
    ["0.77.1/arm64"]="325bd3d92864f70905398210d6c7132d96bf05eef90937a6a6a6d07667f98ccfb4917bb8c53b423e63bafe4f3320483d733327447d358fc8149590bdc61bea9a"
    ["0.77.0/amd64"]="bbc5b1d96fa8ef3840c302d6a4a6ca6c9caae57f6e635c06ee90f33e93363498535637b89d01e2dfe1940e78239f8d660412a1c8d2554344bae6b1fda4659478"
    ["0.77.0/arm64"]="876ff583494a61a533565377f6d927825a6381c129a50f3e2aa433c419dc4ef1c9c48925ec5699f6bbcef79750a7f62f470dc5446649ee338ac2527f7837fe42"
    ["0.76.0/amd64"]="41dac3b56d3fd92ed65f8704e188bb84473c9d2fa8de131b095fc087d2eee632cce44226a28026be906f94578bfbc066d89753284d740e9bb1024a4ed316d92d"
    ["0.76.0/arm64"]="ae2949c07778363bec5565979981ad219c8fd3909ea89a9bc3692bec8a3ff8fa58b5c5cdb54f37e25fae31a0fb815954ba23e3b9f8babe553f5fd40e94c94a97"
    ["0.75.0/amd64"]="681ef00777b2e2b4479d87f39c88525f4925841d025f73f5dff10b3c464e5748b73ece5d339ecff53f3e11456fa92a972cd6c0e19440628ab5b4efca0b283d6d"
    ["0.75.0/arm64"]="bf6c19232cb45b9e7d9319c3f95cea27532aba8d4e2df77ba0fe337730255d18d35aa15a2d2c723ab48a10bf32ecf88adf381adeb3b52e36d5cbd82ce0b49a9f"
    ["0.74.7/amd64"]="26054195c30327510857857b6f9b6ed5c9a02b8dcb3b7003f6e5e7f5a9edbe1330efaaa8d7f6c860562b637f774b3bcb6c4626b163567b375c135a88df3d9000"
    ["0.74.7/arm64"]="6e945a6c88e7107616f8cc4b7be15beb27027dfb69abe08c38025a03c56a905e458301276d4033c95a79204cd83c9c43079895ef0d9dc40613ebd401e3eeb716"
    ["0.74.6/amd64"]="043aaae6851a21eadbff1470af9b05b24048a86ac12e13ef66d2bdd5899a1ee691d0c4423a385799fb9995cba10b5ab516aaf3ea9cfba8c300a2c8f2ff72d57e"
    ["0.74.6/arm64"]="4fd40f994aa907cb1f2b361eecee57c40ae6cd780df03cf4511e6a70c0ec39688a0c49c192195691c55c30c0fc63f4054f68364572dfdb1b33ace5de41990244"
    ["0.74.5/amd64"]="fbc0c3bbdec78a5a6abaac5fc1463b97e9f8f00e63c918f66e45cf03ab5dea4e42194646c4002c8202e066f4e57f0ea787716b6b050e887257002f07f9b69ad6"
    ["0.74.5/arm64"]="af6176505ecece22e75e5b40a2db9a800d229f9cb696e9078fd175ce9920b9abf58052f5cb2dd3e20b34cdcdf8160e66749e6f5aecf60e3bb9b2a9738ed8205b"
    ["0.74.4/amd64"]="feb7bd54648b2431a2ec5ce0401705151c5e31b486c98550cdd7279369f4022c4be085d92daa0fe92f06ae5995bd84411df2e0617b95bf8666fa1444cce04b03"
    ["0.74.4/arm64"]="c63c8a0929e0b2c924e21902ab68490bd018a099d1fbf01959add803498255ad1caebc654cb9e5c7c324dcf641f9041e05aafa3a08335f422f34d57f70ee877c"
    ["0.74.3/amd64"]="2626b58d25c912ab11457793abf9ea4dbd8ea38c902defbb5905d45bf5fd8643622fc0d221f92d2aece7956a2f800628d1d8c47c115313add81deb31fb03be32"
    ["0.74.3/arm64"]="f6f034803457e5fa36d741c09c011481f7302f6c4003d0183f0af2b7f3a575c92052be31788aca7f1ad5e4c3638674079b3af81814f71f32b8f447742d3611e6"
    ["0.74.2/amd64"]="2ea984f7088341d385c72dbee95af8f540e3daceddecd10d3cd92cb551a080d132ee9c34032b9a4c8f7ed675f82cb90d0c0cbfa6c7ca4c5fc22aacdac3b145f6"
    ["0.74.2/arm64"]="f1bcac2f2b60fa44a09096aa064301ad218a801f929d2e0690e952b93d9922bcd9d5ee71d400f768857a66e460c57751f336b8c7ebb9268614f680a65798fd82"
    ["0.74.1/amd64"]="1922e23880418fcb3b3552f0e46b44fd59020f697649c7684376832ad910195de5e0633c219bf9f32418e9840597b176d0e16b67b4ba2734a1f68e2eaeab4f48"
    ["0.74.1/arm64"]="44e482873d7eb0aa2e7169ac9347c51edefb85f7053aa2aced79e6a680397be77fc42ab06d6d6dba7f4b2016c9df1612e3a49184d447bd152b633ca6694875f6"
    ["0.74.0/amd64"]="2307166c8ed90be1a9ee3120f15b9c3a262fda7cf9954b26565979bfe3b1f392a10bd3bb3b51e294078519f1ffcea26a672655450ca0f288d35db4389e05ad10"
    ["0.74.0/arm64"]="549126a89a1b524c8f65fcd7e52a0d1075b781ea8e5d1bc90e4a0a71143c915ae1d0f335cc5fc69d931fdec67c6df98894b9e98653b0db538cd0c55ce17c09bf"
    ["0.73.5/amd64"]="277c8c2c99339ff8ec1bd6352aee2e1e2ef1cf4ba59edacd0ffc84c0d15ca82394e57ad78434a3effa897b95f5229bc30d314904ab74c1d2e679ba643b43ffa1"
    ["0.73.5/arm64"]="6451b4f15ddc84428d19ef3843d37c8f14f13b646c81ea4ee9042c63284f5d155bdc20a517bb968ab8072ba8bf64a091c56377947e09ee557663b7899809609c"
    ["0.73.4/amd64"]="0ed7ef1a36714cb92c88bb0c296bc705c4704ee63aadb6fc3221bae5e3fa38cdf530e7f2af5c1936f483e1ecdb2482dbca808627e9ea6410652297d50e9719e8"
    ["0.73.4/arm64"]="8662187e3cded22985442c87c2669d8a607f767dc3fd09b2a903af32b22178fb0ab1a79c6650a4c6c2859251650f96bbde38626c4ccac065e34894d83bfdb88a"
    ["0.73.3/amd64"]="cc33c47c21c0fd78253bd5944c9e8a35592d0d910b749c4486c8b236d41a7e0a9297ea68218a27b41b7d0865b069d81b8fdacba12eb0f53959f89d3e15f8116d"
    ["0.73.3/arm64"]="b3b699f3607fcc306485b14da736d2c70b66b5a64136f25d42a8ac1ef470e6c1e6dc590649f2820b7ffedb04d1ee4edf9c9665a79e198e61535c68aea4ffc276"
    ["0.73.2/amd64"]="b53daaadf7de40e0bc12767692781d6c15fb660e0eb716864bff1e8fed4560d475c998e5bb39ff8b1989f433a2fa6985e93a132d4fe41520318bc2ad2721a3c1"
    ["0.73.2/arm64"]="7a642057b1680bf4a10ae8c02640ad4cdda381dfd23e2afd43b2962a6b03379aff08a2a9a3b057bbbe3253e1ae042149b3c9ed2bffc1cc34d571f222af4a9b19"
    ["0.73.1/amd64"]="0b57940f49a6f2bdeddefa2e10bd862b3a27416d978786b5dbd233b804ecd5f6255624597200a4aac4c99640016824e33a622bcee04213c5dbf81b89756e7505"
    ["0.73.1/arm64"]="2aa29becbe6efd0b974f72a3347698d2ed37024be12f5d6df24a696f591e2768e9cae2e0c91fbe2b7ce4568060182039c93dca6bcd7a07bddd7dffe363737be5"
    ["0.73.0/amd64"]="ba1b3e3893a62428ed9791ff998421df6c4ede9aab9e85329c09324d652dbd110b3361c795cf6722562e81ecf09bf97f0beb5b5bdb3d46805b06e473e1a6240c"
    ["0.73.0/arm64"]="cab94233b3702e98b66649875b6a7f8fdead4b9065aacac1c0b8dc2e86b3253eacf28714a717ce468113274b98d0015c620f8fa508f53d5b90496d2d8c94d5eb"
    ["0.72.0/amd64"]="73064c40d6d39bc43d62d9703183f56d534ce4ee8dba3e34dcfc97135f9bb2b0a7f5e6908d4ed5d2bf68917d1ccf13a0155833917482207d21d3160400ad7701"
    ["0.72.0/arm64"]="75de48bb9eea8ce893dec66dec61186b9ff39778797cb84e63e55bb29a2efa1b59fcfce7d3b69130f15bac9be449ab7afb07b74de9e208533857eddd629db1c1"
    ["0.71.0/amd64"]="b11a2dba558d7feaf98af0759b9e1455c2c542408669c7796f591ae0ddf8d3f3c9da3b13bd3107a858faeffeedd710cb04caf5f3ebb232bfdbb9c03fe5da69e7"
    ["0.71.0/arm64"]="f9da32697f625276bc24abf22fb12cbba11ae8bfa84ac159717f1f77d84572bb8bb84081aad4c82904624e761cba00cc11ee4ae7ec4825f66c2ceca1a69eb6ee"
    ["0.70.0/amd64"]="6e97cdfad522079e410bc0db7e4105755a301b30fcd25e99a2338b9a2b9096d11f8328ea41e30e2b80c61ef3b9a793a80ce073e8f487ee3be29d0f69d3a847ff"
    ["0.70.0/arm64"]="6f637dc95684cc79ba534dca5a9563c8e55111da076659bd3a062111a09e8b1d425d24429274c7fc11924845296d4fe755b94c39f649508c298693dd82fc329d"
    ["0.69.1/amd64"]="a84b41a5dd95d1dedb361d1233503499e72c0870d4634447dc3064220d378d5981595410e05ed94fad2b9e5ce98041b93618ae22a5315287e3e63e6477957c9f"
    ["0.69.1/arm64"]="5e929b71b6d18797f7a9afc0530d62f2accaa34a38b48c7d3e5a29df5c4a53a4fbb037470a68b1c7df71b7b1d11666f6eb0b4ca717ee25d4fc49fad776a4c93d"
    ["0.69.0/amd64"]="788ecc84f3073c820bb5bb348cb6d8e18cb517bd8c45580d62b3128d34a37ed5f9fe0ec7ce4a964410bea7bc53efa90f012ce42e2ea5d636d1f46b6c09d37356"
    ["0.69.0/arm64"]="291333c2f627107edfa45fdfb26a20d98c96926ac8d78959827b8a713648b270e363c8b884000f29d063a53abf8d1376cb2af3309c9eddcaceba29ddfe331a95"
    ["0.68.1/amd64"]="3d7b246e9d6282be986be1efd1bc61d30a53400b2b45b8684bceb8fefea1d884821aa07c798b55a180a5b03c6f4be7a52c14743510d336d576071bfcf56ea16b"
    ["0.68.1/arm64"]="34e0200d243ec41b0348ac653e88d30421d6990411bb696be1ef10086968c569298b170513622d7435a3113f69ae852f3fb2b0d22f4761d5f0b7a7a10e47245a"
    ["0.68.0/amd64"]="5ff0fa1039fd9bbbae5613fcade3f99ddc83db97a46e9253dd1fb91897ab711b3a8343b3f32efdf13e0cdc9093ad4bba6fabfb517a318d3a10b7e231a4c446b6"
    ["0.68.0/arm64"]="bc2347926cc1f037fa367a041519cc386372d3133faf8010a915572cec5eb83bab2f838476f8560262accbb920204fc5e691998a36a39e05f3629d6571a0bdb3"
    ["0.67.0/amd64"]="ecd0de24fd3121361b5dd1a404160868d9a2cf8c14f34e2317796749c5356837bbd6b6d08bc3e7cbaf5f2db7d52a4d53f406b9c8a0592a1f6de750cc2f1c8b20"
    ["0.67.0/arm64"]="4719469cb31bdb1c11cd6b6735480dbdf212d9b8f9a1db9fe949943b7941e249480a1406e48122f15a7411db73017e1b851785834075a79cb9f8752c76d6ef89"
    ["0.66.0/amd64"]="70084006c48b4fa53faa53698ff15bb30b68ca89a8e9710ba4a5c4809f50d92c09905cead813a402487d2efa1528296a105e241488bc44923aa4608e4742f516"
    ["0.66.0/arm64"]="4e11795f3d71ec6805416d59486e7685591f4dcd15525e461bf4b7ba9ca1693ad7dc0dfe395892fa9148f4b462274bf547591fb9b1ce527b854c0b26a4d93c7f"
    ["0.65.2/amd64"]="6812f1cadec1f687b40593b46647edcc569e0be11f71f57b5e5d9fdd868437930e451cc021b705355ef769c54600c29340d326704d3d36286f8385974c1ec84e"
    ["0.65.2/arm64"]="63fe9584a255827c4d9b475e8b3d8c3258d6dee70d975fe1952e6c07afa15ca38353c8421d3ca9710c779d5a7899bb92fe3a8e451046c131a6e9f3d1ecfb716e"
    ["0.65.1/amd64"]="37f3a44cdc536bd2613cb312bf0304ad75cd438b87e95dee9df2d301a7feca96725bd4f2c3e9a6b22ba1aa5bcc2b90b4bcb8ecfc0a92be0568f854c42fc52555"
    ["0.65.1/arm64"]="261799c38b2587f36a0079c3ebd32119ce7038673716f13ef5ebb2e064a34dd370084d318a6a203339369562d6b7caf92d5f65626324be12f0c2d7c30812ebcd"
    ["0.65.0/amd64"]="d31c9dbb1c9a754ebfd885d2ade35b8eb1ded383ca49bac559919369a174f0dfd49c6aac659316fe78fda6ecfb069b3f0e3ee77d848f55cd45d3ec1a449b6cd8"
    ["0.65.0/arm64"]="433debc4f87b345c0c2ebeebba12d46bdcd6b6940ea6a2f809a402f227037ebafe065add03368468e30f275d72cb6dc09f639fdcf3255f19523010ade5e4f133"
    ["0.64.2/amd64"]="ddb66959e456e9708d988eddc4cae0742304a9042330671a10817fead539829aba2659eb2b2753666629689c530571c7a2b6c3b4d7de4a64b4584330a623c637"
    ["0.64.2/arm64"]="4a1aee4746689e47e9b0597c78cc053099ed81a12309c91e9f06c276c928753486b78e4ef1e8fa0eac49fe84286e275961e0c85fc0963a9b2028cc7c84df2123"
    ["0.64.1/amd64"]="ff16ae5aefcdfd58222026d77c8742586e8256b35b921f2f82ff4dfb42b3fc07ead80dbbc5a5370249beaa74ec75de98a8b4a1c87d9fb0915137741688bd5b43"
    ["0.64.1/arm64"]="1946132fb0e495e87d6f267e50fe84962cf436c2078e4ff8e25fb0c179852e24bf2636055128e70c09f056d53816ad4322acc217c9414186c9552a97322f9eb2"
    ["0.64.0/amd64"]="6798353c9639d98156d2eebee494c53438d91dca1c6d99cf32c3ca9703b6eec3fef2864796d7f6abd6e6281f4b4402dd8910cdf96ddecc209cd3125cefc9218b"
    ["0.64.0/arm64"]="904059cc51c4f5731cdfe9c62405dca23a270a4e705dbf150347e8f66bb169f013f09597d0e54378e3ede7f1472c781dd2329da8c88ed1c4d4efb5715f9e247c"
    ["0.63.1/amd64"]="166d7db710ae03a709ed265ee64f16badccd4f9b3a909569d7931718f67d1eec95404b3f750dfd89786b3608afcd1f19b6ae8a3a508cc0d4478ecf46790c9941"
    ["0.63.1/arm64"]="f8d61666c8f0772de9fe7ec85cd5aa33813e514e759e050e95cd145456aab93553a9136c4e4d311f0d222360d8d0c6e8337b2d392bb0af8c485037d07c1bf79e"
    ["0.63.0/amd64"]="bfdb06449a7542a55fa531f6cfff7e609c838569d024a811053d9c357b18c9d7a34b1413051be02946b89ce2aeeb2a68c83ee4b1f13660ea8f275d8357da15d1"
    ["0.63.0/arm64"]="9f513b1fa26bf92ff04272ef924a4bcd556ab3e2ad336da4a48e40e533b9ee7f839d280b64199f035daaa308fa7ab59f56a74b38b5d7d417af2026d382c60157"
    ["0.62.3/amd64"]="55b05ba8d019df7cd33e2fa02e0e2d1656e9f740046a596a091d49e7b93d2741f683409fb7a5368a7a8762dda67586457608ad1c7a5af0f723f458691518fb5b"
    ["0.62.3/arm64"]="bd59726014cc97028350d6a5cc9a58607ad486ca33e02c43ac0d7ccf81a70805731b7c5fe3b731ba7d92f8919185196ee9dd3ee0d6f0b73c7b22f3649a81f8c3"
    ["0.62.2/amd64"]="204d31dfe3e8201a4e01080ca66a9db4f96aa1a82df800fef09181f00979028664b2ab6ebfabb8ae0371e521134310a3aea16e7f909f0c437454bb98d8f5831e"
    ["0.62.2/arm64"]="d3463aab6feacfc917601199edf8805d6cf03f04bbc3b1d0645404de874766ef0e68a274e86e214290a4ad8cdc2dc49ac6389f95d0ea0cb5640caccdc5ad0df1"
    ["0.62.1/amd64"]="2e0af413ce2ab74c654aca7d19c8ae6cdf4e1dae1fc589610ce004815ded8109a77823129213e016d91e9b2a1fa2dab36b698900d57e8faa06ffe4d5ac842b66"
    ["0.62.1/arm64"]="c08257c29956b706af388171e328a66cba568cb3ad865a7616104d440494bad562a31c88c06b07d717b6c2e3e65bb3ed267c8e3b3f34ea475d9e5eaf4ec40e92"
    ["0.62.0/amd64"]="0509306ac1cb9bf10ee0a771434834249ca94f4d1e009aee742c3bb543bf8774d0241e70c656b20ff868e812d984abf963ae75332c93c10b5e2ba779c9754a9b"
    ["0.62.0/arm64"]="9fbbda82d1f32e3b4e27e9f3ef6b747e6e61b9f37f778cf9ceee65529a863a7b10d8e3d1441f05d7ee716c83f0adcaf3bce7a24aac54ed1dd90b93da6a4403a1"
    ["0.61.1/amd64"]="edbba8ce10c630578d7a0ada1fecb4bae8f1542698ea6ba273b737af28697f365ed16c951716d9bad9885e6910a217b7546ff461660dd3a308708887fd050e2e"
    ["0.61.1/arm64"]="9152562287f10a21d478c1ca46d8db71099f1c516aa41a3a5492e2ef9e1f6f2ade2c4905deb52317d44a725be42a705ac6f89c5af0e0e2378592877f65df1c32"
    ["0.61.0/amd64"]="b212f770e74f81b5467cc820400fe972be51b84407237b9f93383ca96c294563ed2bee2ed8392797dabc6494d87eed7483bd099746efa0c798ce118591427138"
    ["0.61.0/arm64"]="d77da96347a6eda3c534ff775ec53c907e8262a7ef43dc0fc404946198e4043a9aed831cf4e715bd8730f66809f918451c5f23863bddaed65fe5e91a57bfb345"
    ["0.60.0/amd64"]="14e33dfd875b83e6dfa8c98c2e0733b3d7207a4cf1611545efb5a8271bc289048aecf7b552a349549d44c97bb63369f6f7ed741443dd33e5e3cb7e0441a31a22"
    ["0.60.0/arm64"]="0be6e4373d444483a3185703cb9c1067db291cb363fc395822ee3d8dc9a5ce31002fb5918c83c79d56fbe68d936fc34e4a48a68d97408462760d08b76bca980b"
    ["0.59.1/amd64"]="bf2c8ad2b7d947d743d8d8c22c01763f2a6ebbfda8a7ac437699fba41bfa603fe8623e6bfb6b8f6d42bf05506429d8a6c2b48bff0416c639db9a2f9d39f149f3"
    ["0.59.1/arm64"]="fe32e0beb7e950a0b206e0ef61c36e394f4472b3d30c15b07e4e93c9643499151b9da54db0700ee00576b649229f418b86c3c4638b620e81f42fcd4ef032433e"
    ["0.59.0/amd64"]="4f359f9058476d168917c8cee39002e96764c8328722ecbbd7e808003ad953aaa3a94197df5ada05334283a4f01e24de71784043ce7e7aea4f7ef580bec54167"
    ["0.59.0/arm64"]="c87ae6e67df34bb19933b2d619ba40180cfb8342fc1d8721c6731ef8bb889b3bac975661633f766865fb77f44122caf3e937d12a71d4c7f2e6ce207cd4b95bb3"
    ["0.58.0/amd64"]="ab280d1f7e28f415a9e3b2d3685fccec97a73b3c93803b83407197db4fbfc06525a4844fbb0d667a705d0a9d741acb351924085a58b675f9c203e63f1a401d06"
    ["0.58.0/arm64"]="39fd1ca743c2e5eb99c5bf847eedc6876d4dd99705f31ddd00437e66238a17a2d6745c6aacdefc9abf4452f144110c419aa43162396c0c1a0d836d821503dacd"
    ["0.57.1/amd64"]="7530fc2e2739078543ac182d68dd4182596cb939dc1a65ea74097bbbd590e450664150ec8f148611c69700b5d9cce386a90453ff484b25b1b5a7ccdbe1a126b1"
    ["0.57.1/arm64"]="e749b4b8f902b9f333e612a93a463eba6b3fa4294998ef2f26263f5e9c550e1d765e14f5a9c16c55de917d7e1ec1b2cb50fb4a7cae59f847a47a173197df6776"
    ["0.57.0/amd64"]="84627884e06b9f46e414e7d9e720349e915d3d4d8bbe7ec0e988a8c3c7b598455c611b2380decd563ef8b0a2b355b9e6d40d1c617f81494cdf30ff9e85956f01"
    ["0.57.0/arm64"]="a7d4ff693b2f53219710897ef9f5d504a4291effbf229adfc5daca49d68d1a4f9ad4a6992f8ea2b3595145b6a1bd3e0af351d9b16979f6765e369593b481b7b3"
    ["0.56.0/amd64"]="13e740a0ac7df1a5bc20c39c2420a381b088e7368419eba78b135703436c42dd9628df246b3e0a8ae36a544d82d1cd0a6fb58eb6a885ccfb7ad5821670815fd3"
    ["0.56.0/arm64"]="1205a15cc3ce899f3e9bc317ddfcc4f112fbc911f73d993a7a4deaba0db17583a044fbc50899f1c12ab9f89338bd83e2c1d653e8c082a5b59d5aa517de75f88e"
    ["0.55.0/amd64"]="b2f4cfe0397df9f3cc0f50f9ad063f31306d20fbec62e6613bd1f5b81a2f5fe15012027729d035a5f573b53921373b9227ff442b7b51eeefbc8c4d68d55505b1"
    ["0.55.0/arm64"]="d606b6fdcb1ab1e4e9875c906116bedd32546bd648f406c29ef32dcc4504a4f44d2e22f751aa383a34f1d2c415303b42b10171bd563d7a2291396ef1924bac49"
    ["0.54.0/amd64"]="7537893cefe0f0d6514ac56f788ab8518e5e2721bb557f4bdca67ee2e9cee82b2b853ef594b70cb2d7731b771b6703d3a2862af3813082c91931c6d892a37d5e"
    ["0.54.0/arm64"]="34efc50d9339a5ac3f7820c3a6e88e0df3010a7124a8041d70aed631a3a7eb5c8fc435c85fb8a1a0df20f13c5784fb6fa76e66712b397a9787b8d14790cd5e6e"
    ["0.53.1/amd64"]="d258dbc9174f75dde28b8828aa104d123689220c51597a2d560b9d90cfa86eaa293a159fe5a71a11aa284e38cc751e1ae458945e03e35509562680903567935c"
    ["0.53.1/arm64"]="a9f212f97f354fda81e3ee7fa0909bb4e3562b159aee1400e0a6b1e64f17250e357ff6b65a2ac8bdd30bb001e0f6046c730449a7ce07536d4982de9b6756c54f"
    ["0.53.0/amd64"]="88a4a333cb951463689a0267fcb44a42d85a78a6af3446f917b4456bce38dac39cad5705e5689f4bf39a552e02114066b59e2e0bb39e333eb9fc9ae5146da828"
    ["0.53.0/arm64"]="803cadce4ae4b7afc3292bb5c2b6d80b742ff49f0337b6823a1a4d7d13249714ea7f97cdfa0769280192a9459f789d49a3cd127ea02dbb08f43c716889619fda"
    ["0.52.0/amd64"]="dd320a4607a6ed8af6b03cf866871cd221457e674996c2db3b5445674a0deb7ad3bba574352247bfdf8461d37e0dd384dff9ade9750569338b69cec85b11bd9c"
    ["0.52.0/arm64"]="2eeb3933b565a4362866a1ba198b89f175f1ba2c5e1f24946d9fd363e9434024077db125196050d10e749d5fd3f8e98315d874891d6920c618d176059260b818"
    ["0.51.0/amd64"]="693813c3945bb6081977583ec120d02a5e432d9e17fc44d09bf64d1b362f28df8e37ced29ca4b7a5bace106fc240ecd0a98e5f389d18e919c113924d4ee0b317"
    ["0.51.0/arm64"]="e830518a74d3833a242becca77e9254b5fe1033d0f1459b8a408eccc1d1202f51a37f50a3c31c8e3c115871f1ad6f37245d8e173a98516549110639dcfb50f91"
    ["0.50.2/amd64"]="11fb74183c5f2c74c4f163c1b438c42622d22bab01cfba3f189e1b3602adb77cf968631792a69b702cb7341319dd13cab55f4ad3c455424486da87272930b9af"
    ["0.50.2/arm64"]="1019de25d4e20e36ed0f36dfae27aac6048870148ba4528b03a9946a1edd4a5f2c17633bb9e90c8865b3f0f1316cd22ded6748f5d4116c605356637421ef021e"
    ["0.50.1/amd64"]="0c0420ac61b64b981610b961511466fd016450880b272c32333fd67c6789a8e007bb831ca2d9def9c0fc1e764d5a6a1b1487e6015822acab732107e1ca86432f"
    ["0.50.1/arm64"]="d29ea4503c64e459ce58663d85e2e2dda021396cf67fc50cf77f858d24eba751758164e7011895479013305904a55f4098fdf8f2b0231ff91f8fa78c0bf513e9"
    ["0.50.0/amd64"]="76cb7762066c6cb9f774d2b2c36c7977f44c2ff0a9739aa37981173bcca4a8094634eb11faf6e44987a4883eabb7898f57f0399a64e2b195215e6876afdf7f4f"
    ["0.50.0/arm64"]="f0d6408c6a0bcec5fd2d0802a1975b0e9433753d77867f0fbb21bae578cc13e17d22f031c97cfd98b39f4fdd2b3551a245e68bd086664de8500cacb72f01083a"
    ["0.49.0/amd64"]="47ea574eac39f68663c932a6067794feaf7afa9197a8f16ed592d916b91e07cdb643b338d5ff661fa272b433e8d6f0beeb4b811f4a53aba0120f873446050a20"
    ["0.49.0/arm64"]="51d9f0827138ccb7c4c830450365103693b05efe4379661897005b5e901ec9ce5244cfa7675764cd6ae1e60a889dd2ef7608024b5beff7a6c6006248a9790196"
    ["0.48.0/amd64"]="e5b956784ad9867d1315ade087ac132a0b61d0ae5fc001a661b163d00196adeeff4a274bd8dedc2804b8c4e01d4121a24592bf170a6ee49b30e14d6771c63b82"
    ["0.48.0/arm64"]="45285a0a8d26a25efc5c7c0dc27065c4e914719c3681a79b79ebf25f4d14841b163aea75082f5412d13b09bb668e568bdcd0dcf0dff210359b29ec587e310116"
    ["0.47.0/amd64"]="ba8f47e0127d4e8b04a4723756be61b91f9e60e057ec3d7311956125159264f165c6ec69c84d32291094604290ab176f40fb4c904570e7f91e81baf1a661d4ee"
    ["0.47.0/arm64"]="c3816ed8fe2ad1ba3be84a49017fa8c08feb3995c36802276fe44f5d3e60f5bb528176db08a9d33e2d78241d341776bc9fa2bdb0fb367b5dac62d501ed4b8cf7"
    ["0.46.0/amd64"]="bd3cff7ad10fd29db4f4380122cd2a4889052607f5f68b1022f07f4857213f569a007489408fe723888b74806eedf25110a1fed191f214ecc3fae16a98a47baf"
    ["0.46.0/arm64"]="616c88f8e701a1dd190bd5c4246762be9e73a848331b09603893ec9ebd33a03bbbf41513cb2a365ba9b1051f3d1eee651d0e25ccecfc8ecd8c7813fc401380f4"
    ["0.45.0/amd64"]="f7e34047382b4dc492c812267e4fbeab0e1d39aeb1ac3ffebb3f125668f2f8dadbcd9f8a53ef6ffe86ea1d565bfa3982af31d32cde1ef2c06ab62e3c2e4fe37f"
    ["0.45.0/arm64"]="4f722c76e771fe884ff42204c82a5a9b6ea3ca2789386e228b3168ad2ff8c1118379412fefc6565872233ad66aeb419fb685e77cd671614157d4ccd9dfaf6981"
    ["0.44.0/amd64"]="cbe65611e1e856bb06aca9aa702e3cf2d88d78663a1aa4ad2cc520805d235e50bc4445c78759a2fbc58af4e32ad8b3f3d81f958e15cd5925c0cf6aca53e466ab"
    ["0.44.0/arm64"]="1b31d1efcdda7672ac7d376edaac975f73638e1495be44da9dd74eb25ffcf2e43401c365eb8ecfe81e0bbde2ea49fa7130472250b6c950d7493465e7760323de"
    ["0.43.0/amd64"]="d6b6aee0994f0e51429e3e7555178f31ab897aad83980fbb978f27593815bfef9c0b2771df704f8547bcf6dd868f2cb8f4d3d86c85369ad4a9384fb42139d14e"
    ["0.43.0/arm64"]="49b2bec693159f821ddef6dea045d6f732ee6d7cb0f5663449b99a366d8c3211c80826d8f2bdbb06654b77b926787b13f319935e52ce2786540b5ca954af8783"
    ["0.42.0/amd64"]="f2efca5e2daf7dbea8c203456880cd275052e993ee830124e8e0a52ac5c6aa882067fcd8fb4790388da17dccb533b1f54536d66c7e3ac903d5482b1e4a7abf38"
    ["0.42.0/arm64"]="7a43e4cc7ed5864ff078071bb831b40c01b019f0c92f14357da3bf7cc9c449e9be38bcaabf7c340779031ad35ea89cb9ef18798744d83687fd54ffbc8dedbe23"
    ["0.41.0/amd64"]="c9e713ad70afefaf834f1d7e6522857cd91ec1042ff70b263d02a0fe4d49872db0be40ef8dc6690a7329aa20e2b7893ce41b9ef1a0ba97803dfa81edd7779e52"
    ["0.41.0/arm64"]="e89f35a244a47bc8baef348a04bc2dfea7501903203d9bf28b342f9f90ca0209da9a8a94c22965c380e8bc0e3b55df746d174040927f778f039f765920c4e9a6"
    ["0.40.1/amd64"]="c1b60608b5b895356c46d56497fa39a64f9c40f5db97914e705a1751cedc8e97ed3ca58acd59c269bdd7d7602213dce0fe9be03551701f8ba02026e99602ffec"
    ["0.40.1/arm64"]="3f0be8690006361eef2289cab241ce9fdf8f1f69fd065767780064dd7e7e1210ddcdf3e75fcb7f5fa4ef3fc16551caafad7197056f07e66425a86ba277430299"
    ["0.40.0/amd64"]="f51bb3b3202b71f0a95d30fe56b37acb328e1c18ae8a61ec8d319a611295060135d85b19170e1ffc7adbe040f90d1b61033ef94c9b245484124dc95ec681a31e"
    ["0.40.0/arm64"]="921d5294b84f07aa279935fce5f4e42d69364fcf044ec4a19d8e63bcfc86d1e2a6ff36d9fdd5bb56477792ce215e339ef29c8f214e7dc8c87016c2ecea67ee0b"
    ["0.39.0/amd64"]="1b28bd6df9c4dfabfe32fb0e835b1751755352ffb927bda8466e7b6a0469cd61917b3b082bdf82ccc7c535a8b5cc266514ae3798f00921c84dea28e89c401080"
    ["0.39.0/arm64"]="ae531f428cab26816c997ef95d7879a3c6aee2d7eaf1d61bfa0cd70a1e7ff79d2aa79b5659999888d5711355e3823fcec5eb0bc926a72bb95a0e8c92372a5ab8"
    ["0.38.0/amd64"]="244f1fb49123aacef3265708b35a9c3d45b7ad0a274be5b59cef80419446dd751b5318b039e667fb1ae2be874a2615da5b9d951ce799af10c5c64f00c852c3b8"
    ["0.38.0/arm64"]="f96aef4d707833a77ff2b65c23b39eae728dbaf14858fd7320d4eecd2890b36b19ec9fcb007577ebad27f821722b87348a931b38f813298a063dd5c16900d0b3"
    ["0.37.0/amd64"]="cfa5ab6f869b4dc9ee340b80a94a8c10fea9c91cb509542c5ec3896aca7d2cb6bcb7f9a9257bf5d653f6711cd8f991e24b8927a387447925e53cecf4bb1d72d7"
    ["0.37.0/arm64"]="591fe2b09a1cddcd37dd9dc5d245943a93021672114da087da9b971f1e38a63d6d424b61bf19049cb6c589216f1daea9be7b21f596cc176fee5b0c5045c53d4b"
    ["0.36.1/amd64"]="82f3962a199982fafdc164c32b1eec479ffe85e16edb17f6554a0d15e8c3f17efd0525d6387e5e80634d0f697b51fb7c32fd8564a9746f5ef6bd3f231d6458b2"
    ["0.36.1/arm64"]="f0bddf6ba3fcaaecf1afc961c744e13fa79803f33d2ec9c3566b6b15da5f75a9410d3eeccf48401746a14dc990c4504dc115c5cd171eb59dadb2e20faa8f872c"
    ["0.36.0/amd64"]="458fe407687657a9c9a1ab40c3c879b3d92f5d9750e7b1cc2dceda4839ae87b6b8b8b366fad75e664d7c43c7530af16b411db08cde76c94c0d0b3264c8868a06"
    ["0.36.0/arm64"]="a27fad563d4ed4c5325a0feddcd7b19f80ae1e813dc81ae309815630cc37bb9adec772dd33c9b8a089d10bc7cf4071e388863aec68c169d52dd7600f0917bd19"
    ["0.35.0/amd64"]="59632909b4aad777b3a5e5b4ca8d5875c5dfb780adfcd77824bd0c4ede15d97879528af59a75561522e24ea19ba15c66abf9f94ac6aa2a785f50731f45ec38a1"
    ["0.35.0/arm64"]="4b48298f6edd7dada91cc81e9929174a641f30d928bbd90f3cbde9d93e553d6a19c4e97824486f835e372bba6ff35549f586f1902420258d1fced73574b9df8f"
    ["0.34.7/amd64"]="bb6499efc340af31059c369c6ea8f5f7890a038c4b1c27d8de2385dd3f29d9cfff350e59b3dc0fcb68d8b14b9cdaeab674fd9b6895eb5ba8e3a61b0f0b98505b"
    ["0.34.7/arm64"]="fd968d13e198b3bea0db337407c841f94d046cab3ca5f5f9869c2b803920d59023353c0d273899be292efe345940386610eeff4b6173a7e6db16cbb9181ee4cc"
    ["0.34.6/amd64"]="438f4501f6848348bcc8cc7d7b893caa9f6da359c627d1ae71f13ac0f90a21f0141862dc5e68d8bc110aa018832ef8779973f7b88f03bbeb0e58a338b824905a"
    ["0.34.6/arm64"]="a637db400221250ac25dc4f266acd0560564e3b0dd7be1dd96076807429ef9e663456d7ed04394f46bb3bccf7297dbbc94ff930ff0d558201563bbc5e1905b27"
    # Version 0.34.5 was not released correctly.
    ["0.34.4/amd64"]="f0a075a904abf97a5bb0486b7c28dd1bc86fd924564a3e43f7332bdf75389f23e681bf68973a6b5304cb93bac18fafced1add3f014f80d381eb2fd95734bbf6a"
    ["0.34.4/arm64"]="e66d5aa6958aa8e9d76b0d460604eab9361dc708b61a6ba27949982adf6bfd8d82aec128112ffee359901f3d5c99a7880cd93d4aef6a41d3630e5f9b2cbce55d"
    ["0.34.3/amd64"]="a2d68f4055e9b92dc2ccbb6b354cce5998f9ac77fcf9dba38c23dba7cbb47344b0cb035a99bf4ee12b2b49e3094849b8a9786b52b72750891176f31593bff2f4"
    ["0.34.3/arm64"]="1d3421c8d5f0b116412ca926b0af0fb2a4b281aad5e1a3ee9152481174c5033bd0e3c869170f5535a743e2d9e95dba678184a3c03031c44742dc08bf4b76ee6a"
    # Version 0.34.2 was not released correctly.
    ["0.34.1/amd64"]="367b7b373c24113f916e420f527abd43bb79dcff311b55bd22dc2fea0efe58f7847d25138e0a8759e2f6c6ab7403532fa848f428cc55bf4ad0fbbe597920a3a4"
    ["0.34.1/arm64"]="45ae23dd643998ec9fc4b5a17e823cd11738f03ffa38a2583e4e73af6d0b1913131ee44c8bc3faf164bc316a9f5d4ca739acbb0b22facca6a77b9fb493b95510"
    # Version 0.34.0 was not released correctly.
    ["0.33.1/amd64"]="3a90f6c87311f24dcbaac8873639fc91c04957d3ff7bf2b17274516dd48254701522f22ef8f2d5791f0327ee94cbc6a89c496a7b78c9af2e7e0fe700c4e683e7"
    ["0.33.1/arm64"]="d88cc4d050c149766e98af55bb5dd3116d18e9730d6cf6dc7785c93c16bf94e2f2498dd530e633cfb3d22ff875f26d19bb6b3cd7f0400fef8b3101d587928d9c"
    ["0.33.0/amd64"]="260862c54b1b9eb63833cf5b9a88579f73f101128938349174b13850640f05e34f7fce90eeada29b44a546744f8c51213a937059c4ba6912769bbe5e255fd442"
    ["0.33.0/arm64"]="5a40334490f898858ec26b77c3342a92887a62355491d2e527a2ae8f14676194de59f64e123c7f843bff2e59b4412c832128ea06309010a15d24eb09f682fd01"
    ["0.32.0/amd64"]="be6dd817e0ea3f32a56c1d571d8bf035771e033d0ac00c2cbf8dacf2c78444f51abbdc0da36c7c2263892d79aa75822f4c72440c150793c732aeb51c193a5cf0"
    ["0.32.0/arm64"]="d565cb7498c446064b13367fbdf9f2095dffcb811fad579c60e741802db1ebab75a6ca81d58020559277255f761e193a241fe60c18a7d986a99b0498e4dfba1e"
    ["0.31.1/amd64"]="719610947b2a1fb131b718a9c7b3b14a3571bcccec1613f6392ed254550452086db1d4ba5e20f7487697b09b14d921f29ae96d69018f7cc69039afe72180f405"
    ["0.31.1/arm64"]="1dc70ee64467b289151e308463d85f60de3cd05220c9dee457874c73812e411801e34f77b2c2668099817b14a0f48574cc6a3cc9c39bb04dcf34b04aabf7bc4a"
    # Version 0.31.0 was not released correctly.
    ["0.30.0/amd64"]="ef4de47ce2cad6f5b045f29e5b55c81fa8f6324f07df7c4290a23786fb94bd4c61522e8a24706773ece04ad65e8abc89903ec05a67643c486b934d8983799b68"
    ["0.30.0/arm64"]="2b934a134c0f84e6081cfb4a3a68a95ec65ec61abadc765f782c4b96ad4c9bbeed742f650d71a6a09e02e0a6c4eb79b8f3dc4ab6a555441103c9b0d1ecf0d119"
    ["0.29.0/amd64"]="f678af5b4dc9f27f378974743fb443a39a7f29e621a8bfe0dee4ac2eeb506618c8b87b841d96fcb61074f7d56f634e0ed2e5afc73c5126497132f9004b392e9c"
    ["0.29.0/arm64"]="13d6c410b3815576d74d33b66c96bdec2021f91e0fcdaa6865768f1fc748dd54bce104c85ffd9c360c33bc69d6bd58e7a87724bdf502b32bea223bfc86b3ef6c"
    ["0.28.0/amd64"]="ac2d760da15782b32e8548cb2ba9360503b71989cc9adedd9ababfc817a84fc4e64932fd4c2c6ef33f5916eafd1eb9bb02ef3d19fedf45630381172e0f790e40"
    ["0.28.0/arm64"]="1c728aefb29380b2b8ddc1590828c3bd3dad998aa2f1c9686fa5e16d49c053d7edd4964c6564276bd08c70c6ad5721c38350953f67b2c028e704f0083e3fd7ee"
    ["0.27.3/amd64"]="7c6e1609d65fe951bee21412d4102474e2c4016269feb6677653319589c7418560241bdac0fa6d773f66f8d5eabba8d5ead372fae7dccceb8c5636e6f0fd47bc"
    ["0.27.3/arm64"]="bb15d6d7ed1e2ad06f44fb93f6544bf15e0885268ae5a5d4e8516f5b702c1a55462270e8d2180fc1c6c5ac868f96c8353df55e8df2448aa20e6ecf384c108e97"
    ["0.27.2/amd64"]="d7d59f2c9e11488613bdb713b2c0f77bfcac275f0e4f856530dc83e71a58f78a40fdebe8418e60b06e1656b188643cf705f051317353e3ef4cd7fb58fa3256b0"
    ["0.27.2/arm64"]="8de0f57eebda5e9f9a5ad5834cb032dc0c96c06bcd1f572fe06c4b98cbe1ee47673c683270c8e995dca9168c240d1d447bee4762ac6b6462bde7e39ee3f6e3d6"
    ["0.27.1/amd64"]="81640434816719aa32511750603a01af7584b7f525adfd05b35b9ff01d5633a5fa767b2fc29527c9edda13c9509a80773c2bffd0954e71b0f769fdc3a6b67d9b"
    ["0.27.1/arm64"]="a88c0ead2b25d705a580b66cdbccb243897f42aa455120d85fd7a73d0fe112deb5381cb99cb2bd02abf4497f9a752b0f773657beb1120b2f39f8e59ba6f5b654"
    ["0.27.0/amd64"]="26f43129b5f89167e48c7da5881f2f8eb862ba981303a76162e90316c0e79100d203f0c1268ea7c9cdf892722580d70d3261a6b833a277b3e5f17456398ecca4"
    ["0.27.0/arm64"]="daabc5c70df17c31101c01198ae242b6554b288eb520301a8c0153e09d0beb42025c388896fcc05bfc62e8306398a6ea151c5caa751fa2605534565682d404ba"
    ["0.26.1/amd64"]="9e60f53d4292c60988c863bcd5b8936d1c727951b5ce1c79468c9a0942fa3ca5e791f1efae4f7a2bc6f4b0985d16c9121922200b3225d28801a4fea0e2919be9"
    ["0.26.1/arm64"]="a578c8b47e1e63f5401d3ca9a3c06ed787ddb2841e40713781b7c503755002aa6bb8672220fd24fd8317893d3714b41a8f7032a7a1cfe99643ca30b38ff03b7c"
    # Version 0.26.0 was not released correctly.
    ["0.25.1/amd64"]="64be10232a7f635d8af213afd3052d2c2129f427d6ed133aea059f594b80d12963b9bf58798e6f8e3ee80497f15df2e079863825833af4c6d4337cf2d25441c2"
    ["0.25.1/arm64"]="2ece1ea4955c9d798bb096b34cdc5b0ce4bf13be13b784dbae2fbaf1fdc9d2ee13a3cfb345d8f19a2a6a388dba707f377618f4287860175a6cf7c976c229bd06"
    ["0.25.0/amd64"]="6ce236c14440be9852f31c9c116993d1bfca71315837938c3189f72c414c5b085ebc8ea2669a7b1f8b0eb82fa6d3e1d304720e43894db3318b5999d435a8fa0d"
    ["0.25.0/arm64"]="32cf739442e68acf75203240339e049a86826d4ac5604b45177894b9ac8bb756f9c05490cd9052103453851a04398acdccd9186a72b3d49702f9b0c6d5e0ad95"
    ["0.24.1/amd64"]="c4584595fab7b20f96ff712c28cd63f22623505fe4eff402f7506e20aa0f52d9906d0adb0158b75784880b27d229eec60315d14ee2604de9a3f5d4d10b7e779c"
    ["0.24.1/arm64"]="69d0c06a52955962b3d22ea33792edbcdf84380925388b3bda6e196d849f7a0d333514f55f223aec2df659ad8f2912a276656da8090cee1348b6127ef1a54f4a"
    ["0.24.0/amd64"]="484deac97e69eeb9c3a6236f50f99642b3e8e09fdbb1169564afca06b929e01df430cdccde9f43b36db24b2bb47b3d8cf4d43b688267328eb5f5b80c2a9f5ac9"
    ["0.24.0/arm64"]="6bc50f78741a626bf9a8d758a1675b5a160a7ee68e8e98dfe05073891d9a49a4f603ced62c8e14465406d0436efa765c0f25a92b0598a1ff981b12c507079599"
    ["0.23.0/amd64"]="285a59d5a1f3b13e2f290ba05b2c6880ff434a8beb229194f0dd342ac184ee7f1025cf96ea2cbbfce9a6d3d03f32e8f01a4339986369a2c79101e948d63e1f57"
    ["0.22.0/amd64"]="495ee6353800a7fa272f701f7081124721b2bd6e72090e209d2f98c66763641703c814e740c75f86d1416bfabe2923656bb2c3c7b4c207d28527bea68af90893"
    ["0.21.0/amd64"]="1d0b326b7fe42dddd9631fabed15cb9fbaea51e1a4fd53b4b1d60848aa53acb804610d44e35b80d175dcc3d02fe8f3313149780f3eb1a9d657a4f6839eaf1907"
    ["0.20.0/amd64"]="0328eabce59f7e1b2986e37e23a0538802be931c091bab3e125f6862e90cf766a2cafeb7940ab34b3e07c1324e113cde865acab1a5cee89f0aaa843868c5104c"
    ["0.19.0/amd64"]="797d905732526b91ca99be3408ab8b9bd37e764a355b43762e19425b26c50b2e99c70c687df579527a3bd06c2a7b48ab45b739d851e95706acf56116a85fc2c6"
    ["0.18.0/amd64"]="9fe609e63511fd7e87fa1cb1719039002efdff3cf770c13fb97625695ce8553d3359e9150ec42753668d00678a2a93416bee5e9f9d7456f2ab5766ca4f5c2e88"
    ["0.17.0/amd64"]="d14f17d5f23521e37f2c3fb2a728ea0e9c9228c4f0f69ce429c8743bf721bdc15ff495058bab8d27f15a47a4fd2de6a1d52f286ec6223788e1f27a8d327dad83"
    ["0.16.0/amd64"]="4df179f1dc69b71f9fa71f2631990c25aa5461cef9854d794d08c7e00b7cb0140e14af0e498dea9957e454bd9eb221b44790e7e683297cd41a62dfc8f9e047c7"
    ["0.15.0/amd64"]="fc1354b575579df8ebf855b3e8a9ab59ffd6f8a6011abc95c0e1c330105834accd3329ecad4964aa6977008cc907d3328f454ed99c7d3c846d7a3244e460840b"
    # Version 0.14.0 was not released correctly.
    ["0.13.0/amd64"]="a36df1bf7ff332a65d9e2c3cfbeb9960e6171722e97d0d0e81efd430e84ae98b1a3d67371af50f5ddf6224a363d7300639fa20dc567a064a7ab845a410f8a170"
    ["0.12.1/amd64"]="b492153c9bbdac6c4285940e8e558d779b2fa1352edf961b4b6cebdbb43b1e4d174bd42d210a92d988158ce4f0b50a9446f1ef653b1e5412e018cc26ac696304"
    # Version 0.12.0 was not released correctly.
    ["0.11.0/amd64"]="e559e5b2a44f554286857374ccb9c1c8ad508d1b9a8c00e9beabf2120ae0c76716a1fa07d5836e4dc1fb21e70d30aa12316368c7566e510a7d818e1cd07f3a07"
    ["0.10.2/amd64"]="bbf8a251ed9cd2977f97ab47273fd7795d8c9d24f55adcad6259ad5c2fbe1c69bca918b24614cabebe1e3cc24eb2b8e76970c85d46edd670d82d7933351f11e5"
    # Versions 0.10.0 and 0.10.1 were not released correctly
    ["0.9.0/amd64"]="ed588133c25aa1e4e146102ceea0e1a9cd12fc03afd4955a9951005afce4ddfa31f0cb5007a365a70188a05b619b5b046a05b3f63e030167c4030da395e6b539"
    ["0.8.0/amd64"]="e62601c2816dea8e1d7bc3495564d7847f8cfc1b4fd08b43e24731766861847bf5a745d493418e56a908b0e1c8b2a5068b15f80be38b96bc6d7095335c6980cc"
    ["0.7.0/amd64"]="17f7d45afa2c5d9cf716acc86cd941b58d6c5e36d57866b2ccfc90842b9beb7d0f0b0faf1a59677bd69867fa1110422b647fc2dfc3f4e37029ce2e1b44ace56c"
    ["0.6.1/amd64"]="8b276166b29d336768ed1443d9b147c5c76dc302494fac7157c595f170a8f8f998539af5a9b38a0157749225f26abb0c9de32f6b385a146919b06f6fcc45a2ef"
    ["0.6.0/amd64"]="0535d59aaf2e34b29fb5d04668a76eb6b592d0617fd83bbde6a0d65ea643e9621275b7467839af672c6e7e2993da31727685813ef0fda957cfcff036bab6b027"
    ["0.5.0/amd64"]="d1ad0b309f912fdfe30ad958c9996d97556a7129968b75ca5c9d472298ce49474c0504f5dad6fa897a72f668b5fb83ed8a9ee5c2fa3d8337de6e19d3dfea1a92"
    ["0.4.0/amd64"]="879a92207efc6f68bd0277fe530905dcb8540e7a67e4964a5c36bb10722c373ad1ac501988690d25191fb4344479dba843a1b6fe73ceb69947e58b19edd296e7"
    ["0.3.0/amd64"]="6b70dbc30cea4adb17883daca635a5f92b723f4f81a050b9d76132a31b569a5e2d4188dde639b02a5ee2ce471a2aa1525ccbc86ade4ec5625f869be783946f85"
    ["0.2.0/amd64"]="88f9cc8c56679ceaa8afeb38e90c4c82d0a800e1bbd2196ed3196c5797a774381ab10167c663c1ce1f0f7d028018f6f78b0634b12931be4407fb556f56c28062"
    ["0.1.0/amd64"]="d74fdddcb778d78dd045560955ad6a82867affc497254fea3a226eecda07c2edc9755a571cbb9a074e268a0cb9211d48de290598e35eaf0d21b0852adbfccdde"
)
# <<< checksum table <<<

orb_install_main
