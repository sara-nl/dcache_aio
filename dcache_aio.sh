#!/bin/bash

# dCache AIO (dCache all-in-one)
#
# A script that sets up a nice simple dCache all-in-one server.
# It creates a self-signed host certificate, but does not use that
# (it's only needed to start the service). If /etc/grid-security already
# contains hostcert.pem and hostkey.pem, those are reused instead.
#
# If there already is a dCache installation, the script shows what it found
# and asks for confirmation. It then sets aside the configuration, pools,
# databases, Zookeeper data and fake tape files, by adding the same suffix
# to all of them (_old_<date>_<time>), and makes a clean installation.
#
# The script also installs Ada, a command line client for the dCache API,
# and configures it with the account of the test user, for root and for the user
# who started the script with sudo. It does the same for Rclone, with a remote called 'dcache:'.
#
# The script installs its own PostgreSQL version. It exits if another
# PostgreSQL service is running or enabled.

# You'll need to specify two values or you will be prompted to give them.

# - the data directory (e.g. /home/datadir)
# - the password for the test user

# Optionally, you can specify a directory for a fake tape backend
# (not the same as the data directory). Without it, no tape backend is set up.
# Both must be absolute paths. dCache runs in its own working directory, so a relative
# path would point somewhere else.
# Neither directory may be a system directory or inside one (like /usr, /var, /tmp),
# except inside /usr/local and /var/tmp. Nor /, /home, /mnt, /opt, /srv etc. themselves.

# The script asks which dCache version to install, unless you specify it
# with --dcache-version (latest, a release series like 12.1, or a version like 12.1.1).
# It can also build dCache from source: --dcache-version=source builds the master branch,
# and --dcache-branch builds another branch. This takes a few minutes.
# With --yes, it doesn't ask whether to create missing directories or to set aside an
# existing installation. If a question can't be answered (no input), the script exits.

# Supported: AlmaLinux 9 and 10 (and other EL9 and EL10), Debian 13, Ubuntu 24.04 and 26.04,
# Linux Mint 22 and 27 (based on Ubuntu 24.04 and 26.04), and Raspberry Pi OS 64-bit
# (based on Debian 13), on x86_64 and on 64-bit ARM (aarch64).
# Tested on AlmaLinux 9.6 and 10, on x86_64. See README.md for what has been tested.
# minimal 2 cpu and 2GB memory

# Must be run as root.
# Use on a test system only, at your own risk!
# DON'T RUN THIS ON A PRODUCTION SERVER!


# Help function to explain usage
function show_help {
    echo "This script will install a basic dCache instance on a test server."
    echo "Do not run this on a production system!"
    echo "It must be run as root."
    echo
    echo "Usage: $0 --datadir=<directory> --passwd=<password> [--hsmbase=<directory>]"
    echo "          [--dcache-version=<version> | --dcache-branch=<branch>] [--yes]"
    echo "  --datadir=DIR   Specify the data directory (an absolute path)."
    echo "  --passwd=PASS   Specify the password."
    echo "  --hsmbase=DIR   Optional: set up a fake tape backend in DIR (an absolute path,"
    echo "                  not the same as datadir)."
    echo "                  Without it, no tape backend is set up."
    echo "                  DIR may not be a system directory like /usr, /var or /tmp,"
    echo "                  or inside one (except /usr/local and /var/tmp); this applies to"
    echo "                  --datadir too."
    echo "  --dcache-version=VERSION"
    echo "                  Optional: the dCache version to install, without asking:"
    echo "                  'latest', a release series like '12.1' (its latest version),"
    echo "                  or an exact version like '12.1.1'."
    echo "                  'source' builds the master branch of dCache from source."
    echo "                  Without it, you choose the version from a menu."
    echo "  --dcache-branch=BRANCH"
    echo "                  Optional: build this branch of dCache from source, without asking."
    echo "                  Building takes a few minutes."
    echo "  --yes           Optional: answer yes to the questions whether to create missing"
    echo "                  directories and to set aside an existing installation."
    echo
    echo "Both --datadir and --passwd are required."
    echo "If not provided, you will be prompted to enter them,"
    echo "and asked whether you want a fake tape backend."
    echo "If a question can't be answered (no input, e.g. in an automated run), the script exits."
    echo
    echo "It also installs Ada, a command line client for the dCache API,"
    echo "and Rclone, with a remote called 'dcache:'."
    echo "An existing dCache installation is set aside as a backup, after confirmation."
    echo "The script exits if another PostgreSQL version is running or enabled."
    echo
    echo "Information about dCache itself can be found at: https://www.dcache.org"
}

# Wrapper logging function
log() {
    local symbol="❱"
    echo "$symbol $*"
}

# All backups of one run get the same suffix, because they belong together:
# a database can only be used with the pools of the same installation.
backup_suffix="_old_$(date +%Y%m%d_%H%M%S)"
backups=()

# Move an existing file or directory out of the way to <path>_old_<date>_<time>.
# --no-target-directory makes sure a directory is renamed instead of moved into an existing directory.
function backup_file {
    local path="${1%/}"
    if [ -e "$path" ]; then
        log "  Existing $path found; moving it out of the way."
        if ! mv --verbose --no-target-directory "$path" "${path}${backup_suffix}"; then
            log "Could not move $path out of the way. Exit"
            exit 1
        fi
        backups+=("${path}${backup_suffix}")
    fi
}

# Rename the existing dCache databases to <name>_old_<date>_<time>.
# This is done in a single transaction: either all databases are renamed, or none.
function backup_databases {
    local database
    local found=()
    local sql=""
    for database in $PG_DB; do
        if db_exists "$database"; then
            found+=("$database")
            sql+="ALTER DATABASE ${database} RENAME TO ${database}${backup_suffix};"
        fi
    done
    if [ "${#found[@]}" -eq 0 ]; then
        return
    fi
    log "  Existing databases found; renaming them: ${found[*]}"
    if ! su - postgres -c "psql --quiet -v ON_ERROR_STOP=1" <<< "BEGIN; $sql COMMIT;"; then
        log "Could not rename the databases. Maybe they are still in use? Exit"
        exit 1
    fi
    for database in "${found[@]}"; do
        backups+=("PostgreSQL database ${database}${backup_suffix}")
    done
}

# Check if a directory contains files (a new file system may contain lost+found)
function has_files {
    [ -n "$(find "$1" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit 2>/dev/null)" ]
}

# True if the directory is a system directory, or inside one. The script creates, moves
# and changes the owner of directories in DATADIR and HSMBASE, so these are not allowed.
# Symlinks are resolved first, so that e.g. /lib counts as /usr/lib.
function is_system_dir {
    local dir
    local top
    dir=$(realpath -m -- "$1")
    case "$dir" in
        /usr/local/?*|/var/tmp/?*) return 1 ;;
    esac
    # These themselves, but a directory inside them is fine
    for top in / /home /media /mnt /opt /root /srv; do
        [ "$dir" = "$top" ] && return 0
    done
    # These and everything inside them
    for top in /bin /boot /dev /etc /lib /lib32 /lib64 /libx32 /proc /run /sbin /sys /tmp /usr /var; do
        case "$dir/" in
            "$top"/*) return 0 ;;
        esac
    done
    return 1
}

# Function to check if a PostgreSQL user exists
function user_exists {
    su - postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='$1'\"" | grep -q 1
}

# Function to check if a PostgreSQL database exists
function db_exists {
    su - postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='$1'\"" | grep -q 1
}

# List PostgreSQL services that are running or enabled, other than the version we need.
function other_postgres_services {
    {
        systemctl list-units --type=service --state=active,activating --plain --no-legend 'postgresql*'
        systemctl list-unit-files --type=service --state=enabled --no-legend 'postgresql*'
    } | awk '{print $1}' | grep -v -x -F "${pg_own_units[@]/#/-e}" | sort -u | paste -s -d " "
}

# Ask a question and read the answer into the variable with the given name.
# Further arguments are passed to read (e.g. -s for a password).
# Without input (e.g. in an automated run), exit instead of asking again and again.
function ask {
    local prompt="$1"
    local variable="$2"
    shift 2
    # read fails at the end of the input, also if the last line has no newline
    # shellcheck disable=SC2229 # read the variable whose name is in $variable
    if ! read -r "$@" -p "$prompt" "$variable" && [ -z "${!variable}" ]; then
        echo
        log "No input for the question: $prompt"
        log "Use the command line options to run this script without questions; see --help. Exit"
        exit 1
    fi
}

# Ask a yes/no question. With --yes, answer yes without asking.
function confirm {
    local prompt="$1"
    local answer
    if [ "$ASSUME_YES" = true ]; then
        echo "$prompt yes (--yes)"
        return 0
    fi
    ask "$prompt" answer
    [[ "$answer" =~ ^[Yy] ]]
}

# Print the index of the highest of the given version numbers
function index_of_highest_version {
    local i=0
    local version
    for version in "$@"; do
        echo "$version $i"
        i=$((i + 1))
    done | sort -V -k1,1 | tail -n 1 | cut -d ' ' -f 2
}

# Print the index of the first argument in the other arguments, or nothing if it isn't there
function index_of {
    local wanted="$1"
    shift
    local i=0
    local value
    for value in "$@"; do
        if [ "$value" = "$wanted" ]; then
            echo "$i"
            return
        fi
        i=$((i + 1))
    done
}

# Read a download page of dcache.org and print its links, one per line: text, a tab, and the link.
# 'series':   the release series, in the list after the heading 'Binary packages'
#             (like 'v12.1.x' and 'release-12-1/')
# 'packages': the packages of a release series, in the table 'releases'
#             (like 'dCache 12.1.1 (rpm)' and '/old/downloads/1.9/repo/12.1/dcache-12.1.1-1.noarch.rpm')
# This uses the HTML parser of Python. On EL9 and EL10 Python is always installed, because dnf needs it;
# on Debian and Ubuntu the script installs it first (base_packages).
function html_links {
    python3 -I -c '
import sys
from html.parser import HTMLParser

class Links(HTMLParser):
    def __init__(self, kind):
        super().__init__()
        self.kind = kind
        self.series_state = "before"    # before, heading, list, done
        self.tables = 0                 # depth in <table class="releases">
        self.cells = 0                  # depth in <td class="link"> in such a table
        self.href = None
        self.text = ""

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        classes = (attrs.get("class") or "").split()
        if self.kind == "series":
            if tag == "h2" and attrs.get("id") == "binary-packages" and self.series_state == "before":
                self.series_state = "heading"
            elif tag == "ul" and self.series_state == "heading":
                self.series_state = "list"
            elif tag == "a" and self.series_state == "list":
                self.start_link(attrs)
        else:
            if tag == "table" and "releases" in classes:
                self.tables += 1
            elif tag == "td" and self.tables and "link" in classes:
                self.cells += 1
            elif tag == "a" and self.cells:
                self.start_link(attrs)

    def start_link(self, attrs):
        self.href = attrs.get("href")
        self.text = ""

    def handle_endtag(self, tag):
        if tag == "a" and self.href is not None:
            text = " ".join(self.text.split())
            if text and self.href:
                print(text + "\t" + self.href)
            self.href = None
        elif tag == "ul" and self.series_state == "list":
            self.series_state = "done"
        elif tag == "td" and self.cells:
            self.cells -= 1
        elif tag == "table" and self.tables:
            self.tables -= 1

    def handle_data(self, data):
        if self.href is not None:
            self.text += data

parser = Links(sys.argv[1])
parser.feed(sys.stdin.read())
parser.close()
' "$1"
}

# Print the index of the dCache version to install, from the given version numbers.
# Without --dcache-version, print nothing.
function index_of_dcache_version {
    local wanted="$1"
    shift
    case "$wanted" in
        "") ;;
        latest) index_of_highest_version "$@" ;;
        *) index_of "$wanted" "$@" ;;
    esac
}

# Check a git branch name, so that it can't be mistaken for an option or a pattern
function valid_branch_name {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$1" != *..* ]]
}

# Install packages with the package manager of the platform.
# On Debian, wait for the lock if another apt is running (e.g. unattended upgrades on a new VM),
# and update the package lists once per run, or after adding a repository (apt_updated=false).
apt_updated=false
function install_packages {
    case "$os_family" in
        el)
            dnf install -y "$@"
            ;;
        deb)
            if [ "$apt_updated" != true ]; then
                apt-get -o DPkg::Lock::Timeout=600 update && apt_updated=true
            fi
            DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends "$@"
            ;;
    esac
}

# Install PostgreSQL from postgresql.org (PGDG) on EL, and initialize its data directory.
# Check for the setup program of the version we need, not for a package name:
# other versions can be installed, and AlmaLinux 10 has its own postgresqlNN-server
# packages, that install in a different location.
function install_postgresql_el {
    local pg_setup="/usr/pgsql-${pg_version}/bin/postgresql-${pg_version}-setup"
    if [ -x "$pg_setup" ]; then
        log "PostgreSQL ${pg_version} is already installed."
    else
        dnf install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${el_version}-${arch}/pgdg-redhat-repo-latest.noarch.rpm"
        # EL10 no longer has dnf modules
        if [ "$el_version" = "9" ]; then
            dnf -qy module disable postgresql
        fi
        dnf install -y "postgresql${pg_version}-server"
        if [ ! -x "$pg_setup" ]; then
            log "Installing PostgreSQL ${pg_version} from postgresql.org failed."
            log "Other PostgreSQL packages may be in the way; see 'rpm -qa | grep postgresql'. Exit"
            exit 1
        fi
    fi
    if [ -f "$pg_data/PG_VERSION" ]; then
        log "PostgreSQL data directory $pg_data is already initialized."
    else
        "$pg_setup" initdb
    fi
}

# Install the given dCache rpm on EL.
# dnf install doesn't replace a newer version, so then downgrade. A build from source
# has the commit in its version, so a newer build can look older than the previous one.
function install_dcache_package_el {
    local file="$1"
    local nevra
    nevra=$(rpm -qp --queryformat '%{NAME}-%{VERSION}-%{RELEASE}' "$file")
    dnf install "$file" -y
    if ! rpm -q "$nevra" > /dev/null; then
        log "A newer dCache version is installed; downgrading to $nevra"
        dnf downgrade "$file" -y
    fi
    if ! rpm -q "$nevra" > /dev/null; then
        log "Could not install $nevra; see the messages above. Exit"
        exit 1
    fi
    # If this dCache version was already installed, dnf didn't touch it,
    # so /etc/dcache is still missing. Reinstall to get the default files back.
    if [ ! -d /etc/dcache ]; then
        log "Reinstalling dCache to restore the default /etc/dcache"
        dnf reinstall "$file" -y
    fi
}

# Install PostgreSQL from postgresql.org (PGDG) on Debian and Ubuntu.
# Installing the package also creates the cluster <version>/main, with the locale of this script.
function install_postgresql_deb {
    local pg_bin="/usr/lib/postgresql/${pg_version}/bin"
    if [ -x "$pg_bin/postgres" ]; then
        log "PostgreSQL ${pg_version} is already installed."
    else
        # postgresql-common has a script that adds the PGDG repository, with its signing key.
        # Give it the release name: on Linux Mint, it would use the name of the Mint release.
        install_packages postgresql-common
        if ! /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y "$deb_codename"; then
            log "Could not add the repository of postgresql.org. Exit"
            exit 1
        fi
        apt_updated=false
        install_packages "postgresql-${pg_version}"
        if [ ! -x "$pg_bin/postgres" ]; then
            log "Installing PostgreSQL ${pg_version} from postgresql.org failed. Exit"
            exit 1
        fi
    fi
    if [ -f "$pg_data/PG_VERSION" ]; then
        log "PostgreSQL data directory $pg_data is already initialized."
    else
        pg_createcluster "$pg_version" main
    fi
    # A new cluster gets the next free port if there are other clusters, but dCache expects 5432
    if [ "$(pg_conftool -s "$pg_version" main show port)" != 5432 ]; then
        log "Setting the port of PostgreSQL ${pg_version} to 5432"
        pg_conftool "$pg_version" main set port 5432
    fi
}

# Install the given dCache deb on Debian and Ubuntu.
# /etc/dcache has been set aside. dpkg thinks that its files were removed on purpose,
# and doesn't bring them back, unless we tell it to (--force-confmiss).
function install_dcache_package_deb {
    local file="$1"
    local version
    local apt_options=(-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confmiss)
    version=$(dpkg-deb --field "$file" Version)
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" install -y --allow-downgrades "$file"
    # shellcheck disable=SC2016 # ${Version} is for dpkg-query, not for the shell
    if [ "$(dpkg-query --show --showformat '${Version}' dcache 2> /dev/null)" != "$version" ]; then
        log "Could not install dCache $version; see the messages above. Exit"
        exit 1
    fi
    # If this dCache version was already installed, apt didn't touch it,
    # so /etc/dcache is still missing. Reinstall to get the default files back.
    if [ ! -d /etc/dcache ]; then
        log "Reinstalling dCache to restore the default /etc/dcache"
        DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" install -y --reinstall "$file"
    fi
}

# dCache needs Java 21; it doesn't work with newer versions yet. If another Java version
# is the default (for example because another package installed it), make Java 21 the default.
function use_java_21 {
    local java21 current
    java21=$(find -L /usr/lib/jvm -maxdepth 3 -type f -path '*/bin/java' 2>/dev/null | while read -r candidate; do if "$candidate" -version 2>&1 | grep -qE 'version "21([."]|$)'; then readlink -f "$candidate"; break; fi; done)
    if [ -z "$java21" ] || [ ! -x "$java21" ]; then
        log "Java 21 not found in /usr/lib/jvm. Exit"
        exit 1
    fi
    current=$(readlink -f "$(command -v java)" 2> /dev/null)
    if [ "$current" != "$java21" ]; then
        log "Making Java 21 the default: $java21"
        case "$os_family" in
            el) alternatives --set java "$java21" ;;
            deb) update-alternatives --set java "$java21" ;;
        esac
    fi
    log "Java: $(java -version 2>&1 | head -n 1)"
}

# Print the system-wide configuration for Ada.
# Ada expands ~, so each user reads their own netrc file.
# The config file that comes with Ada has a placeholder for tokenfile, that takes
# precedence over netrcfile. So we have to make tokenfile empty.
function ada_config {
    echo "api=https://localhost:3880/api/v1"
    echo "tokenfile="
    echo "netrcfile=~/.netrc"
}

# Check if there is a configuration for Ada that differs from ours
function has_other_ada_config {
    [ -e "$ada_conf" ] && ! ada_config | cmp --silent - "$ada_conf"
}

# Store the account of the test user in the netrc file of the given user, and keep all other entries.
# Our entry goes first, because clients may ignore entries after a 'default' entry.
function update_netrc {
    local user="$1"
    local entry="machine localhost login tester password"
    local others=""
    local home
    local netrc_file
    home=$(getent passwd "$user" | cut -d: -f6)
    if [ ! -d "$home" ]; then
        log "Home directory of $user not found. Not storing the account of the test user for $user."
        return
    fi
    netrc_file="${home%/}/.netrc"
    log "  $netrc_file"
    if [[ "$PASSWD" =~ [[:space:]] ]]; then
        log "The password contains white space, which is not possible in $netrc_file. Skipping it."
        return
    fi
    if [ -f "$netrc_file" ]; then
        others=$(grep -v "^$entry " "$netrc_file")
        if grep -q -E '(^|[[:space:]])machine[[:space:]]+localhost([[:space:]]|$)' <<< "$others"; then
            log "$netrc_file already has another entry for localhost. Not changing it."
            return
        fi
    fi
    # Ada refuses a netrc file that others can read
    if [ ! -e "$netrc_file" ]; then
        install -m 600 -o "$user" -g "$(id -gn "$user")" /dev/null "$netrc_file"
    fi
    chmod 600 "$netrc_file"
    {
        echo "$entry $PASSWD"
        if [ -n "$others" ]; then
            echo "$others"
        fi
    } > "$netrc_file"
}

# Run Rclone as the given user (with home directory and config file), followed by its arguments.
# Then the user owns the files and directories that Rclone creates.
function rclone_as_user {
    local user="$1" home="$2" config="$3"
    shift 3
    runuser -u "$user" -- env HOME="$home" rclone --config "$config" --ask-password=false "$@"
}

# Add a remote 'dcache:' to the Rclone configuration of the given user, or update it,
# and keep all other remotes.
function update_rclone_config {
    local user="$1"
    local url="https://localhost:2880"
    local home
    local rclone_conf
    home=$(getent passwd "$user" | cut -d: -f6)
    if [ ! -d "$home" ]; then
        log "Home directory of $user not found. Not configuring Rclone for $user."
        return 1
    fi
    rclone_conf="${home%/}/.config/rclone/rclone.conf"
    log "  $rclone_conf"
    local remote
    if grep -q '^\[dcache\]' "$rclone_conf" 2>/dev/null; then
        if ! remote=$(rclone_as_user "$user" "$home" "$rclone_conf" config show dcache); then
            log "Could not read $rclone_conf; see the messages above."
            return 1
        fi
        if ! grep -q -x -F "url = $url" <<< "$remote"; then
            log "$rclone_conf already has another remote called 'dcache'. Not changing it."
            return 1
        fi
    fi
    # The certificate is self-signed, or not valid for localhost, so don't check it for this remote.
    # Only errors are of interest; they go to stderr.
    rclone_as_user "$user" "$home" "$rclone_conf" config create dcache webdav \
        "url=$url" vendor=other user=tester "pass=$PASSWD" \
        override.no_check_certificate=true \
        --obscure --non-interactive > /dev/null
    # Check the result: some Rclone versions exit with 0, even if they couldn't save the configuration.
    if ! rclone_as_user "$user" "$home" "$rclone_conf" config show dcache 2> /dev/null | grep -q -x -F "url = $url"; then
        log "Could not save the Rclone configuration for $user; see the messages above."
        return 1
    fi
}

# Ada, the command line client for the dCache API
ada_dir="/opt/dcache-pyclient"
ada_conf="/etc/ada.conf"

# PostgreSQL version to install
pg_version=19
PG_USER="dcache"
PG_DB="chimera pinmanager bulk"

# Where to get the source of dCache, and where to build it
dcache_git_url="https://github.com/dCache/dcache.git"
dcache_src_dir="/usr/local/src/dcache"

# dCache keeps the PoolManager configuration in Zookeeper
zookeeper_dir="/var/lib/dcache/zookeeper"

# Initializing default values for variables
DATADIR=""
HSMBASE=""
PASSWD=""
DCACHE_VERSION=""
DCACHE_BRANCH=""
ASSUME_YES=false
interactive=false

# Parse command line arguments
for arg in "$@"
do
    case $arg in
        --datadir=*)
        DATADIR="${arg#*=}"
        ;;
        --hsmbase=*)
        HSMBASE="${arg#*=}"
        ;;
        --passwd=*)
        PASSWD="${arg#*=}"
        ;;
        --dcache-version=*)
        DCACHE_VERSION="${arg#*=}"
        ;;
        --dcache-branch=*)
        DCACHE_BRANCH="${arg#*=}"
        ;;
        --yes)
        ASSUME_YES=true
        ;;
        --help|-h)
        show_help
        exit 0
        ;;
        *)
        echo "Invalid option: $arg"
        show_help
        exit 1
        ;;
    esac
done

if [ -n "$DCACHE_VERSION" ] && ! [[ "$DCACHE_VERSION" =~ ^(latest|source|[0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
    echo "Invalid dCache version: '$DCACHE_VERSION'. Use 'latest', a release series like '12.1', a version like '12.1.1', or 'source'."
    exit 1
fi
# A branch means building from source; without a branch, source means master
if [ -n "$DCACHE_BRANCH" ]; then
    if [ -n "$DCACHE_VERSION" ] && [ "$DCACHE_VERSION" != source ]; then
        echo "--dcache-branch builds dCache from source, so it can't be combined with --dcache-version=$DCACHE_VERSION."
        exit 1
    fi
    if ! valid_branch_name "$DCACHE_BRANCH"; then
        echo "Invalid branch name: '$DCACHE_BRANCH'"
        exit 1
    fi
    DCACHE_VERSION=source
elif [ "$DCACHE_VERSION" = source ]; then
    DCACHE_BRANCH=master
fi

# Most steps need root, so fail early without it
if [ "$EUID" -ne 0 ]; then
    log "This script must be run as root. Exit"
    exit 1
fi

# Find out on which platform we're running: EL9 or EL10 (e.g. AlmaLinux), Debian 13
# (also Raspberry Pi OS, which says it is Debian), Ubuntu 24.04 or 26.04, or Linux Mint 22 or 27.
# deb_codename is the name of the Debian or Ubuntu release (on Linux Mint, of the Ubuntu
# release it is based on); the repository of postgresql.org uses it.
# shellcheck source=/dev/null
{ read -r os_id; read -r os_id_like; read -r os_version; read -r os_name; read -r deb_codename; } < <(
    . /etc/os-release && printf '%s\n' "${ID:-}" "${ID_LIKE:-}" "${VERSION_ID:-}" "${PRETTY_NAME:-}" \
        "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")
os_family=""
case " $os_id $os_id_like " in
    *" rhel "*|*" fedora "*)
        if [ "${os_version%%.*}" = 9 ] || [ "${os_version%%.*}" = 10 ]; then
            os_family=el
            el_version="${os_version%%.*}"
        fi
        ;;
    *)
        case "$os_id $os_version" in
            "debian 12"|"debian 13"|"ubuntu 24.04"|"ubuntu 26.04"|"linuxmint 22"|"linuxmint 22."*|"linuxmint 27")
                os_family=deb
                ;;
        esac
        ;;
esac
if [ -z "$os_family" ]; then
    log "Unsupported OS '${os_name:-$os_id $os_version}'."
    log "Supported are EL9 and EL10 (e.g. AlmaLinux 9 or 10), Debian 13, Ubuntu 24.04 and 26.04,"
    log "Linux Mint 22 and 27, and Raspberry Pi OS 64-bit based on Debian 13. Exit"
    exit 1
fi
log "Detected ${os_name}"
# On a Raspberry Pi (and some other ARM computers), show the model
if [ -r /proc/device-tree/model ]; then
    log "Hardware: $(tr -d '\0' < /proc/device-tree/model)"
fi

# dCache runs anywhere, because it is Java, but PGDG only has PostgreSQL packages for these two
arch=$(uname -m)
case "$arch" in
    x86_64|aarch64)
        log "Detected architecture ${arch}"
        ;;
    *)
        log "Unsupported architecture '${arch}'. Only x86_64 and aarch64 (64-bit ARM) are supported. Exit"
        exit 1
        ;;
esac
# A 32-bit Raspberry Pi OS can run a 64-bit kernel, so check the architecture of the packages too
if [ "$os_family" = deb ]; then
    deb_arch=$(dpkg --print-architecture)
    if [ "$deb_arch" != amd64 ] && [ "$deb_arch" != arm64 ]; then
        log "Unsupported package architecture '${deb_arch}'. Only amd64 and arm64 are supported."
        log "On a Raspberry Pi, use the 64-bit Raspberry Pi OS. Exit"
        exit 1
    fi
fi

# dCache, PostgreSQL and Zookeeper together need at least 2 GB of memory.
# A system with 2 GB shows a bit less, because the kernel keeps some for itself.
mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
if [ "${mem_kb:-0}" -lt 1500000 ]; then
    log "This system has $((${mem_kb:-0} / 1024)) MB of memory, but needs at least 2 GB. Exit"
    exit 1
fi

# What differs per platform: the dCache package type, package names, and where PostgreSQL lives
case "$os_family" in
    el)
        dcache_package_type=rpm
        # A minimal system may not have openssl, which we need for the host certificate.
        base_packages=(openssl)
        java_packages=(java-21-openjdk-devel)
        locale_packages=(glibc-locale-source glibc-langpack-en)
        locale_file=/etc/locale.conf
        python_packages=(python3)
        # httpd-tools provides htpasswd, nmap-ncat provides nc
        htpasswd_packages=(httpd-tools)
        netcat_packages=(nmap-ncat)
        # maven-openjdk21 makes Maven use Java 21; without it, Maven installs another Java version.
        # rpmbuild (from rpm-build) makes the rpm.
        build_packages=(git maven maven-openjdk21 java-21-openjdk-devel rpm-build)
        built_package_subdir="packages/fhs/target/rpmbuild/RPMS/noarch"
        pg_service="postgresql-${pg_version}"
        pg_own_units=("${pg_service}.service")
        pg_data="/var/lib/pgsql/${pg_version}/data"
        pg_data_example="/var/lib/pgsql/<version>/data"
        pg_hba="$pg_data/pg_hba.conf"
        ;;
    deb)
        dcache_package_type=deb
        # A minimal system may not have these yet: curl, certificates and Python to read
        # dcache.org, openssl for the host certificate.
        base_packages=(curl ca-certificates openssl python3)
        if [ "$deb_codename" = "bookworm" ]; then
            java_packages=(temurin-21-jdk)
        else
            java_packages=(openjdk-21-jdk-headless)
        fi
        locale_packages=(locales)
        locale_file=/etc/default/locale
        python_packages=(python3 python3-venv)
        # apache2-utils provides htpasswd, netcat-openbsd provides nc
        htpasswd_packages=(apache2-utils)
        netcat_packages=(netcat-openbsd)
        # dpkg-buildpackage (from dpkg-dev) makes the deb. It always needs build-essential, even though
        # dCache has nothing to compile; the others are what it needs for dCache.
        # Java 21 is installed before these, so that Maven doesn't install another Java version.
        build_packages=(git maven dpkg-dev build-essential debhelper quilt fakeroot bash-completion)
        built_package_subdir="packages/fhs/target"
        pg_service="postgresql@${pg_version}-main"
        # postgresql.service only starts the clusters, like ours
        pg_own_units=("${pg_service}.service" postgresql.service)
        pg_data="/var/lib/postgresql/${pg_version}/main"
        pg_data_example="/var/lib/postgresql/<version>/main"
        pg_hba="/etc/postgresql/${pg_version}/main/pg_hba.conf"
        ;;
esac

# Another PostgreSQL would occupy the port we need, now or after a reboot.
# Don't stop it ourselves: it may contain data that is still in use.
other_postgres=$(other_postgres_services)
if [ -n "$other_postgres" ]; then
    log "This script needs PostgreSQL ${pg_version}, but found other PostgreSQL services: ${other_postgres}"
    log "If you don't need them, disable them with 'systemctl disable --now <service>' and try again."
    log "Their databases are kept, for example in ${pg_data_example}, but this script won't use them. Exit"
    exit 1
fi

# If no arguments were provided or if DATADIR or PASSWD are still empty, display help and prompt
if [ -z "$DATADIR" ] || [ -z "$PASSWD" ]; then
    show_help
    echo
    if confirm "No or incomplete arguments provided. Do you want to continue and provide the values interactively? (y/n) "; then
        echo "Continuing with interactive input..."
        interactive=true
    else
        echo "Exiting."
        exit 0
    fi
fi

# Prompt for DATADIR until it's not empty and exists (offer to create it)
while true; do
  if [ -z "$DATADIR" ]; then
    ask "Enter DATADIR (a directory): " DATADIR
    [ -z "$DATADIR" ] && echo "DATADIR cannot be empty." && continue
  fi
  if [[ "$DATADIR" != /* ]]; then
    echo "'$DATADIR' is not an absolute path. Please give a path that starts with /, e.g. /srv/dcache."
  elif is_system_dir "$DATADIR"; then
    echo "'$DATADIR' is a system directory, or inside one. Please use another directory, e.g. /srv/dcache."
  elif [ -d "$DATADIR" ]; then
    break
  elif [ -e "$DATADIR" ]; then
    echo "'$DATADIR' exists but is not a directory."
  else
    if confirm "Directory '$DATADIR' does not exist. Create it? (y/n) "; then
      mkdir -p "$DATADIR" && break
    fi
  fi
  DATADIR=""
done

# The fake tape backend is optional. It's set up when --hsmbase is given,
# or when the user asks for it in interactive mode.
fake_tape=false
if [ -n "$HSMBASE" ]; then
  fake_tape=true
elif [ "$interactive" = true ]; then
  ask "Do you want a fake tape backend? (y/n) " answer
  case $answer in
    [Yy]* ) fake_tape=true ;;
  esac
fi

# Prompt for HSMBASE until it's not empty and exists
if [ "$fake_tape" = true ]; then
  while true; do
    if [ -z "$HSMBASE" ]; then
      ask "Enter HSMBASE (a directory, not the same as DATADIR): " HSMBASE
      [ -z "$HSMBASE" ] && echo "HSMBASE cannot be empty." && continue
    fi
    if [[ "$HSMBASE" != /* ]]; then
      echo "'$HSMBASE' is not an absolute path. Please give a path that starts with /, e.g. /srv/fake-tape."
    elif [ "$HSMBASE" == "$DATADIR" ]; then
      echo "Directory HSMBASE should not be the same as DATADIR."
    elif is_system_dir "$HSMBASE"; then
      echo "'$HSMBASE' is a system directory, or inside one. Please use another directory, e.g. /srv/fake-tape."
    elif [ -d "$HSMBASE" ]; then
      break
    elif [ -e "$HSMBASE" ]; then
      echo "'$HSMBASE' exists but is not a directory."
    else
      if confirm "Directory '$HSMBASE' does not exist. Create it? (y/n) "; then
        mkdir -p "$HSMBASE" && break
      fi
    fi
    HSMBASE=""
  done
fi

# Prompt for PASSWD until it's not empty
while [ -z "$PASSWD" ]; do
  ask "Enter PASSWD (cannot be empty): " PASSWD -s
  echo  # for newline
  if [ -z "$PASSWD" ]; then
    echo "PASSWD cannot be empty."
  fi
done

# Display the values
log "DATADIR is set to: $DATADIR"
if [ "$fake_tape" = true ]; then
  log "HSMBASE is set to: $HSMBASE"
else
  log "No HSMBASE given; skipping fake tape backend."
fi
log "PASSWD is set to: $PASSWD"

# Find out what already exists, and ask for confirmation before we set it aside
existing=()
for path in /etc/dcache /etc/grid-security/storage-authzdb; do
    [ -e "$path" ] && existing+=("Configuration:   $path")
done
has_other_ada_config && existing+=("Configuration:   $ada_conf")
for path in "${DATADIR%/}/pool-1" "${DATADIR%/}/tapepool-1"; do
    [ -e "$path" ] && existing+=("Pool directory:  $path")
done
if [ "$fake_tape" = true ] && has_files "$HSMBASE"; then
    if mountpoint --quiet "$HSMBASE"; then
        log "$HSMBASE contains files, but can't be set aside because it is a mount point."
        log "Please use a directory inside it for --hsmbase. Exit"
        exit 1
    fi
    # An earlier run made HSMBASE owned by dcache. Never set aside another directory with files.
    if [ "$(stat -L -c %U -- "$HSMBASE")" != dcache ]; then
        log "$HSMBASE contains files, but is not owned by user dcache, so it's not the fake tape"
        log "directory of an earlier installation. Please use another directory for --hsmbase. Exit"
        exit 1
    fi
    existing+=("Fake tape files: $HSMBASE")
fi
[ -e "$zookeeper_dir" ] && existing+=("Zookeeper data:  $zookeeper_dir")
if [ -f "$pg_data/PG_VERSION" ]; then
    # PostgreSQL has to run to see which databases there are
    if ! systemctl start "$pg_service"; then
        log "Could not start PostgreSQL to look for existing databases. Exit"
        exit 1
    fi
    for database in $PG_DB; do
        db_exists "$database" && existing+=("Database:        $database")
    done
fi

if [ "${#existing[@]}" -gt 0 ]; then
    echo
    log "WARNING: found (parts of) an existing dCache installation:"
    printf '    %s\n' "${existing[@]}"
    echo
    echo "If you continue, dCache will be stopped and a clean installation will be made."
    echo "Everything listed above will be set aside, not deleted: the names get the suffix"
    echo "'${backup_suffix}'. The new dCache will not contain your existing files."
    echo "The backups keep using disk space until you remove them."
    echo
    if ! confirm "Do you want to continue? (y/n) "; then
        echo "Exiting. The existing installation has not been changed."
        exit 0
    fi
fi


# Set locales for postgres dbinit
install_packages "${base_packages[@]}" "${locale_packages[@]}"
LANG_LOCALE="C.UTF-8"
LC_ALL_LOCALE="C.UTF-8"
log "Set correct locales for postgres dbinit"

touch "$locale_file"
for setting in "LANG=$LANG_LOCALE" "LC_ALL=$LC_ALL_LOCALE"; do
    var="${setting%%=*}"
    value="${setting#*=}"
    if grep -q -E "^${var}=\"?${value}\"?$" "$locale_file"; then
        log "$var is already set to $value"
    else
        log "Setting $var to $value in $locale_file"
        sed -i "/^${var}=/d" "$locale_file"
        echo "${var}=${value}" >> "$locale_file"
    fi
done

# Apply the changes
# shellcheck source=/dev/null
source "$locale_file"

# Choose the dCache version: an rpm from dcache.org, or a git branch to build from source
if [ "$DCACHE_VERSION" != source ]; then
    PAGE_URL="https://www.dcache.org/downloads/"
    HTML=$(curl -s "$PAGE_URL")

    # Extract versions and URLs
    VERSIONS=()
    LINKS=()
    while IFS=$'\t' read -r text link; do
        VERSIONS+=("$text")
        LINKS+=("$link")
    done < <(html_links series <<< "$HTML")

    if [ "${#VERSIONS[@]}" -eq 0 ]; then
        log "Could not find any dCache versions on $PAGE_URL. Exit"
        exit 1
    fi

    if [ -n "$DCACHE_VERSION" ]; then
        # The menu has release series like 'v12.1.x'
        series=()
        for VER in "${VERSIONS[@]}"; do
            series+=("$(grep -o -E '[0-9]+\.[0-9]+' <<< "$VER" | head -n 1)")
        done
        if [ "$DCACHE_VERSION" = latest ]; then
            INDEX=$(index_of_dcache_version latest "${series[@]}")
        else
            INDEX=$(index_of_dcache_version "$(cut -d . -f 1,2 <<< "$DCACHE_VERSION")" "${series[@]}")
        fi
        if [ -z "$INDEX" ]; then
            log "dCache $DCACHE_VERSION not found on $PAGE_URL. Available release series: ${series[*]}. Exit"
            exit 1
        fi
        SELECTED_URL="${PAGE_URL}${LINKS[$INDEX]}"
        log "Selected: ${VERSIONS[$INDEX]}"
    else
        log "Select major and minor version:"
        source_choice="Build from source (a git branch, default: master)"
        select VER in "${VERSIONS[@]}" "$source_choice"; do
            if [ "$VER" = "$source_choice" ]; then
                DCACHE_VERSION=source
                log "You selected: $VER"
                break
            elif [[ -n "$VER" ]]; then
                INDEX=$((REPLY - 1))
                SELECTED_URL="${PAGE_URL}${LINKS[$INDEX]}"
                log "You selected: $VER"
                break
            else
                log "Invalid selection."
            fi
        done
        # select stops at the end of the input
        if [ "$DCACHE_VERSION" != source ] && [ -z "${SELECTED_URL:-}" ]; then
            log "No dCache version selected. Exit"
            exit 1
        fi
        if [ "$DCACHE_VERSION" = source ]; then
            while true; do
                ask "Git branch of dCache to build (default: master): " DCACHE_BRANCH
                DCACHE_BRANCH="${DCACHE_BRANCH:-master}"
                valid_branch_name "$DCACHE_BRANCH" && break
                echo "Invalid branch name: '$DCACHE_BRANCH'"
                DCACHE_BRANCH=""
            done
        fi
    fi
fi

if [ "$DCACHE_VERSION" = source ]; then
    log "Building dCache from the branch '$DCACHE_BRANCH' of $dcache_git_url"
    install_packages "${java_packages[@]}"
    install_packages "${build_packages[@]}"

    git ls-remote --exit-code "$dcache_git_url" "refs/heads/$DCACHE_BRANCH" > /dev/null
    case $? in
        0) ;;
        2)
            log "Branch '$DCACHE_BRANCH' not found in $dcache_git_url. Exit"
            exit 1
            ;;
        *)
            log "Could not read the branches of $dcache_git_url. Exit"
            exit 1
            ;;
    esac

    # The source directory belongs to this script: every run resets it to the latest
    # commit of the branch. Only that commit is downloaded, not the history.
    if [ -d "$dcache_src_dir/.git" ]; then
        if [ -n "$(git -C "$dcache_src_dir" status --porcelain --untracked-files=no)" ]; then
            log "$dcache_src_dir contains changes that are not committed."
            log "Remove them, or move the directory out of the way. Exit"
            exit 1
        fi
        log "Updating the source in $dcache_src_dir"
        if ! git -C "$dcache_src_dir" remote set-url origin "$dcache_git_url" ||
           ! git -C "$dcache_src_dir" fetch --depth 1 origin "+refs/heads/$DCACHE_BRANCH:refs/remotes/origin/$DCACHE_BRANCH" ||
           ! git -C "$dcache_src_dir" checkout --force -B "$DCACHE_BRANCH" "origin/$DCACHE_BRANCH"; then
            log "Could not update the source in $dcache_src_dir. Exit"
            exit 1
        fi
    elif [ -e "$dcache_src_dir" ]; then
        log "$dcache_src_dir exists, but is not a git repository. Move it out of the way. Exit"
        exit 1
    else
        log "Downloading the source to $dcache_src_dir"
        mkdir -p "$(dirname "$dcache_src_dir")"
        if ! git clone --depth 1 --branch "$DCACHE_BRANCH" "$dcache_git_url" "$dcache_src_dir"; then
            log "Could not download the source. Exit"
            exit 1
        fi
    fi
    log "Commit: $(git -C "$dcache_src_dir" log -1 --format='%h %cd %s' --date=short)"

    # Skip the tests of dCache itself, to save time
    log "Building dCache. This takes a few minutes."
    if ! (cd "$dcache_src_dir" && mvn --batch-mode --no-transfer-progress clean package -am -pl packages/fhs -P "$dcache_package_type" -DskipTests); then
        log "Building dCache failed; see the messages above. Exit"
        exit 1
    fi
    built_package_dir="$dcache_src_dir/$built_package_subdir"
    mapfile -t built_packages < <(find "$built_package_dir" -maxdepth 1 -name "dcache[-_]*.$dcache_package_type" 2> /dev/null)
    if [ "${#built_packages[@]}" -ne 1 ]; then
        log "Expected one dCache $dcache_package_type in $built_package_dir, but found ${#built_packages[@]}. Exit"
        exit 1
    fi
    dcache_package_file="${built_packages[0]}"
    log "Built $dcache_package_file"
else
    export COLUMNS=1

    PAGE2_URL=$SELECTED_URL
    DCACHE_BASE_URL="https://www.dcache.org"

    HTML2=$(curl -s "$PAGE2_URL")

    # Only the packages for this platform
    PACKAGES=()
    PACKAGELINKS=()
    while IFS=$'\t' read -r text link; do
        if [[ "$link" == *."$dcache_package_type" ]]; then
            PACKAGES+=("$text")
            PACKAGELINKS+=("$link")
        fi
    done < <(html_links packages <<< "$HTML2")

    if [ "${#PACKAGES[@]}" -eq 0 ]; then
        log "Could not find any dCache $dcache_package_type on $PAGE2_URL. Exit"
        exit 1
    fi

    if [ -n "$DCACHE_VERSION" ]; then
        # The packages look like 'dCache 12.1.1 (rpm)' or 'dCache 12.1.1 (Debian package)'
        package_versions=()
        for PACK in "${PACKAGES[@]}"; do
            package_versions+=("$(grep -o -E '[0-9]+\.[0-9]+\.[0-9]+[^[:space:]()]*' <<< "$PACK" | head -n 1)")
        done
        if [[ "$DCACHE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            INDEX=$(index_of_dcache_version "$DCACHE_VERSION" "${package_versions[@]}")
        else
            INDEX=$(index_of_dcache_version latest "${package_versions[@]}")
        fi
        if [ -z "$INDEX" ]; then
            log "dCache $DCACHE_VERSION not found on $PAGE2_URL. Available versions: ${package_versions[*]}. Exit"
            exit 1
        fi
        SELECTED_PACKAGE_URL="${DCACHE_BASE_URL}${PACKAGELINKS[$INDEX]}"
        log "Selected: ${PACKAGES[$INDEX]}"
    else
        log "Select patch version:"
        select PACK in "${PACKAGES[@]}"; do
            if [[ -n "$PACK" ]]; then
                INDEX=$((REPLY - 1))
                SELECTED_PACKAGE_URL="${DCACHE_BASE_URL}${PACKAGELINKS[$INDEX]}"
                log "You selected: $PACK"
                break
            else
                log "Invalid selection."
            fi
        done
        if [ -z "${SELECTED_PACKAGE_URL:-}" ]; then
            log "No dCache version selected. Exit"
            exit 1
        fi
    fi
    dcache_package_url=$SELECTED_PACKAGE_URL
    dcache_basename=$(basename "$dcache_package_url")

    # Download RPM if the file does not yet exist
    if [ -f "$dcache_basename" ]; then
        log "The file $dcache_basename already exists. Skipping download."
    else
        log "Downloading $dcache_basename..."
        if curl --fail -s -w "%{http_code}\n" -L "$dcache_package_url" -O  ; then
            log "Download completed successfully."
        else
            log "Failed to download the file."
            exit 1
        fi
    fi
    dcache_package_file="./${dcache_basename}"
fi


# Check if firewalld or ufw is running
if systemctl is-active --quiet firewalld; then
    log "Firewalld is running, applying firewall rules..."

    # Open port for Zookeeper
    firewall-cmd --permanent --zone=public --add-port=2181/tcp

    # Open port for Admin service
    firewall-cmd --permanent --zone=public --add-port=22224/tcp

    # Open port for WebDAV doors
    firewall-cmd --permanent --zone=public --add-port=2880-2881/tcp

    # Open door for dCacheView and REST API
    firewall-cmd --permanent --zone=public --add-port=3880/tcp

    # Open ports for Pool1 service
    firewall-cmd --permanent --zone=public --add-port=20000-25000/tcp
    firewall-cmd --permanent --zone=public --add-port=33115-33145/tcp

    # Reload firewalld to apply the changes
    firewall-cmd --reload
    log "Firewall rules applied successfully."

elif command -v ufw > /dev/null && ufw status | grep -q '^Status: active'; then
    log "ufw is active, applying firewall rules..."
    # Zookeeper, admin service, WebDAV doors, dCacheView and REST API, and the pool
    for ports in 2181 22224 2880:2881 3880 20000:25000 33115:33145; do
        ufw allow "${ports}/tcp"
    done
    log "Firewall rules applied successfully."
else
    log "Neither firewalld nor ufw is active, skipping firewall configuration."
fi


# If dCache is already installed, stop it.
# Name the services too, so that systemctl waits until they have really stopped.
if systemctl cat dcache.target > /dev/null 2>&1 ; then
    log "Stopping dCache, in case it is running..."
    systemctl stop dcache.target 'dcache@*.service'
fi


# install java and ruby
log "install java21 and ruby"
install_packages "${java_packages[@]}" ruby
use_java_21


# Install htpasswd and nc
install_packages "${htpasswd_packages[@]}" "${netcat_packages[@]}"


# Install PostgreSQL and initialize its data directory
"install_postgresql_${os_family}"
systemctl enable "$pg_service"
systemctl start "$pg_service"

# Modify pg_hba.conf
# Only the 'all all' lines; leave the replication lines alone
sed -i -E '/all\s+all/s/scram-sha-256/trust/' "$pg_hba"

systemctl restart "$pg_service"

# Set aside an existing dCache installation.
# Databases go first, because that is most likely to fail (if they are still in use).
log "Setting aside an existing dCache installation, if there is one."
backup_databases
backup_file "$zookeeper_dir"
backup_file "${DATADIR%/}/pool-1"
backup_file "${DATADIR%/}/tapepool-1"
if [ "$fake_tape" = true ] && has_files "$HSMBASE"; then
    backup_file "$HSMBASE"
    mkdir -p "$HSMBASE"
fi
# Move the configuration as a whole.
# An existing dcache.conf could be dangerous. It might point to a production database elsewhere, causing damage!
backup_file /etc/dcache

# Install the dCache package
"install_dcache_package_${os_family}" "$dcache_package_file"

# Reuse the SSH host key of the admin interface, so that ssh clients still recognize this server.
old_admin_dir="/etc/dcache${backup_suffix}/admin"
if [ -f "$old_admin_dir/ssh_host_rsa_key" ]; then
    log "Reusing the existing SSH host key of the admin interface."
    mkdir -p /etc/dcache/admin
    cp --preserve=mode,ownership "$old_admin_dir"/ssh_host_rsa_key* /etc/dcache/admin/
fi

# Postgres configuration
#su - postgres -c "createuser --no-superuser --no-createrole --createdb --no-password dcache"
#su - postgres -c "createdb chimera"
#su - postgres -c "psql -c \"ALTER USER dcache WITH SUPERUSER;\""


# Check and create PostgreSQL user
if user_exists "$PG_USER"; then
    log "User '$PG_USER' already exists. Skipping user creation."
else
    log "Creating PostgreSQL user '$PG_USER'..."
    su - postgres -c "createuser --no-superuser --no-createrole --createdb --no-password $PG_USER"
    log "User '$PG_USER' created successfully."
fi

# Check and create PostgreSQL database
for database in $PG_DB ; do
  if db_exists "$database"; then
    log "Database '$database' already exists. Skipping database creation."
  else
    log "Creating PostgreSQL database '$database'..."
    su - postgres -c "createdb $database"
    log "Database '$database' created successfully."
  fi
done

# Alter user to have superuser privileges
log "Altering user '$PG_USER' to have SUPERUSER privileges..."
su - postgres -c "psql -c \"ALTER USER $PG_USER WITH SUPERUSER;\""
log "User '$PG_USER' altered successfully."

log "PostgreSQL configuration completed."

# Create sshkey for admin interface
sshkey="/root/.ssh/id_ed25519"
if [ -f "$sshkey" ]; then
    log "ssh private key $sshkey already created"
else
    log "generate sshkey for root"
    ssh-keygen -t ed25519 -N "" -f $sshkey -q
fi
# /etc/dcache is new, so always add the key, also when it already existed.
log "add root ssh publickey: $sshkey to admin interface authorized_keys"
mkdir -p /etc/dcache/admin
sed 's/root@/admin@/' "${sshkey}.pub" >> /etc/dcache/admin/authorized_keys2

log "Writing dCache configuration files."
log "  /etc/dcache/dcache.conf"
echo "dcache.layout=mylayout" > /etc/dcache/dcache.conf

layoutfile="/etc/dcache/layouts/mylayout.conf"
log "  $layoutfile"
if [ -f "$layoutfile" ]; then
  log "Layoutfile: $layoutfile already exists. Not overwriting"
else
cat <<EOF >$layoutfile
dcache.enable.space-reservation = false
dcache.log.destination=file

# Zookeeper gets its own domain, listed first, so that it is
# started before all other services.
[zookeeperDomain]
[zookeeperDomain/zookeeper]

[dCacheDomain]
dcache.broker.scheme = core
[dCacheDomain/admin]
[dCacheDomain/pnfsmanager]
 pnfsmanager.default-retention-policy = REPLICA
 pnfsmanager.default-access-latency = ONLINE

[dCacheDomain/poolmanager]
[dCacheDomain/pinmanager]
[dCacheDomain/billing]
[dCacheDomain/cleaner-disk]
[dCacheDomain/gplazma]
[dCacheDomain/webdav]
 webdav.authn.protocol = https
 webdav.authn.basic = true
# Relay downloads through the door. Otherwise browsers are redirected to a pool,
# on an address and port where they don't trust the self-signed certificate.
# Don't do this in production: there you want the door to redirect clients to the
# pools (the default), because that performs and scales much better.
 webdav.redirect.on-read = false
# Leave out the default tag 'dcache-view', so that dCacheView doesn't look up this door.
# It then uses port 2880 on the host name in the browser's address bar. That works
# both with localhost (e.g. a VM behind NAT) and with an external host name.
 webdav.loginbroker.tags = cdmi,\${dcache.loginbroker.tags}
# Ada does look up this door, to upload and download files. Without this setting, it can't
# find the door if the server has no DNS name (e.g. a VM).
# Warning: don't combine this with the tag 'dcache-view' above. dCacheView would then always
# use localhost, and fail in browsers on other machines.
 webdav.loginbroker.address = localhost

[dCacheDomain/frontend]
[dCacheDomain/bulk]
EOF

fi


log "  /etc/dcache/gplazma.conf"
cat <<'EOF' >/etc/dcache/gplazma.conf
auth     sufficient  htpasswd
map      sufficient  multimap
account  requisite   banfile
session  requisite   authzdb
EOF

log "  /etc/dcache/htpasswd"
touch /etc/dcache/htpasswd
htpasswd -bm /etc/dcache/htpasswd tester "${PASSWD}"
htpasswd -bm /etc/dcache/htpasswd admin  "${PASSWD}"

log "  /etc/dcache/multi-mapfile"
cat <<'EOF' > /etc/dcache/multi-mapfile
username:tester uid:1000 gid:1000,true
username:admin  uid:0    gid:0,true
EOF

touch /etc/dcache/ban.conf


mkdir -p /etc/grid-security/certificates
if [ -s /etc/grid-security/hostcert.pem ] && [ -s /etc/grid-security/hostkey.pem ]; then
    log "Existing host certificate and key found; reusing them."
else
    log "Generating self-signed host certificate..."
    # If only one of the two exists, keep a backup of it.
    backup_file /etc/grid-security/hostcert.pem
    backup_file /etc/grid-security/hostkey.pem
    (umask 077; openssl genrsa -out /etc/grid-security/hostkey.pem 2048)
    openssl req -x509 -days 1000 -new \
                -subj "/C=NL/ST=Amsterdam/O=SURF/OU=ODS/CN=localhost" \
                -key /etc/grid-security/hostkey.pem \
                -out /etc/grid-security/hostcert.pem
fi
# dCache runs as user dcache (created by the RPM), so give group dcache read access.
chown root:dcache /etc/grid-security/hostkey.pem
chmod 640 /etc/grid-security/hostkey.pem

log "  /etc/grid-security/storage-authzdb"
backup_file /etc/grid-security/storage-authzdb
cat <<'EOF' > /etc/grid-security/storage-authzdb
version 2.1

authorize tester read-write 1000 1000 /home/tester /
authorize admin read-write 0 0 / /
EOF

log "Creating pools"
mkdir -p "${DATADIR}"
dcache pool create "${DATADIR}/pool-1" pool1 dCacheDomain
if [ "$fake_tape" = true ]; then
  dcache pool create "${DATADIR}/tapepool-1" tapepool1 dCacheDomain
fi


log "Running 'dcache database update' to lay out the database structures."
dcache database update

log "Creating directories in the dCache namespace"
# Create user home directories
chimera mkdir /home
chimera mkdir /home/tester
chimera chown 1000:1000 /home/tester
# Create tape test directory
if [ "$fake_tape" = true ]; then
  chimera mkdir /home/tester
  chimera mkdir /home/tester/tape
  chimera chown 1000:1000 /home/tester/tape
  chimera writetag /home/tester/tape hsmType osm
  chimera writetag /home/tester/tape OSMTemplate 'StoreName generic'
  chimera writetag /home/tester/tape sGroup tape
  chimera writetag /home/tester/tape AccessLatency NEARLINE
  chimera writetag /home/tester/tape RetentionPolicy CUSTODIAL
fi


log "Starting dCache..."
systemctl daemon-reload
systemctl stop dcache.target
systemctl start dcache.target

# Loop until the dcache service is active
while ! systemctl is-active --quiet dcache.target; do
    for ((length=1; length<=10; length++)); do
        echo -ne "\rChecking if dcache service is started $(printf '%*s' "$length" '' | tr ' ' '*')"
        sleep 0.1
    done
done
log "dCache is running"

log "Waiting for admin interface to start"
max_count=60
for ((count=0; count<max_count; count++)); do
    if nc -z localhost 22224 -w 1; then
        log "Admin interface ready."
        break
    fi
    sleep 1
done

if [ $count -eq $max_count ]; then
    log "Admin interface did not become ready. Exit"
    exit 1
fi

# Create a function to easily access the admin interface
dcache-admin () {
  local service="$1"
  shift
  local command="$*"
  ssh -i $sshkey admin@localhost  -o "StrictHostKeyChecking no" -p 22224 "\s $service $command"
}

log "Trying to request PoolManager status from admin interface so check if it started correctly"
count=0
while [ $count -lt $max_count ]; do
    if dcache-admin PoolManager info 2>&1 | grep -q PoolUp; then
        log "Admin interface ready."
        break
    else
        sleep 1
       ((count++))
    fi
done

if [ $count -eq $max_count ]; then
    log "Unable to query PoolManager status via admin command. Exit"
    exit 1
fi

# Set up the fake tape backend (optional)
if [ "$fake_tape" = true ]; then
    log "Preparing HSM script, for fake tape backend."
    sed -e 's@puts URI.escape("hsm://#{instance}/?store=#{store}&group=#{group}&bfid=#{pnfsid}")@puts "hsm://#{instance}/?store=#{store}&group=#{group}&bfid=#{pnfsid}"@' \
        -i /usr/share/dcache/lib/hsmcp.rb
    chmod 755 /usr/share/dcache/lib/hsmcp.rb

    log "Check if tapepool1 is ready"
    count=0
    while [ $count -lt $max_count ]; do
        if dcache-admin tapepool1 info 2>&1 | grep -q "State : OPEN"; then
            log "tapepool1 ready."
            break
        else
            sleep 1
           ((count++))
        fi
    done
    if [ $count -eq $max_count ]; then
        log "Tapepool1 seems to having issues. Exit"
        exit 1
    fi
    log "Configuring tape pool"
    dcache-admin "tapepool1" "hsm create -command=/usr/share/dcache/lib/hsmcp.rb -pnfs=/pnfs -hsmBase=${HSMBASE} -hsmInstance=osm -c:puts=1 -c:gets=1 -c:removes=1 osm"
    # Pool configuration should be saved! Otherwise it vanishes after a restart.
    dcache-admin "tapepool1" "save"

    log "Preparing 'tape' directory"
    chown dcache "$HSMBASE"
    chmod 770 "$HSMBASE"

    # Configure the tape pool in the PoolManager.
    dcache-admin PoolManager "psu create unit -store generic:tape@osm"
    dcache-admin PoolManager "psu create ugroup tape-ugroup"
    dcache-admin PoolManager "psu addto ugroup tape-ugroup generic:tape@osm"
    dcache-admin PoolManager "psu create pgroup tape-pools"
    dcache-admin PoolManager "psu removefrom pgroup default tapepool1"
    dcache-admin PoolManager "psu addto pgroup tape-pools tapepool1"
    dcache-admin PoolManager "psu create link tape-link any-protocol tape-ugroup world-net"
    dcache-admin PoolManager "psu set link tape-link -readpref=10 -writepref=10 -cachepref=10 -p2ppref=-1"
    dcache-admin PoolManager "psu addto link tape-link tape-pools"
    # dCache versions 9 and older need this setting
    dcache-admin PoolManager "pm set -stage-allowed=yes"
    # In the PoolManager, we don't need to save changes: they are saved into Zookeeper.
fi

# Install Ada in its own virtual environment, so it doesn't interfere with system packages.
# If this fails, we continue, because dCache itself works without it.
log "Installing Ada, a command line client for the dCache API"
ada_installed=false
# Ada and Rclone are configured for root, and for the user who started the script with sudo
client_users=(root)
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && id "$SUDO_USER" > /dev/null 2>&1; then
    client_users+=("$SUDO_USER")
fi
install_packages "${python_packages[@]}"
if python3 -m venv "$ada_dir" && "$ada_dir/bin/pip" install --quiet --upgrade dcache-pyclient; then
    ada_installed=true
    ada_command="/usr/bin/ada-cli"
    if [ ! -e "$ada_command" ]; then
        ln -s "$ada_dir/bin/ada-cli" "$ada_command"
    elif [ "$(readlink "$ada_command")" != "$ada_dir/bin/ada-cli" ]; then
        log "$ada_command already exists. Not changing it."
        ada_command="$ada_dir/bin/ada-cli"
    fi

    log "  $ada_conf"
    if has_other_ada_config; then
        backup_file "$ada_conf"
    fi
    ada_config > "$ada_conf"
    chmod 644 "$ada_conf"

    # Each user needs the account of the test user in their own netrc file
    for user in "${client_users[@]}"; do
        update_netrc "$user"
    done
else
    log "Installing Ada failed. Continuing without it."
fi

# Install Rclone (on EL from EPEL, on Ubuntu from universe). Like Ada, it's not essential, so we continue if this fails.
log "Installing Rclone"
rclone_users=()
if ! command -v rclone > /dev/null; then
    if [ "$os_family" = el ]; then
        # epel-release recommends SELinux policy modules for EPEL packages. Rclone doesn't need them,
        # and rebuilding the SELinux policy may fail. It also suggests to enable the CRB repository;
        # Rclone doesn't need that either.
        dnf install -y --setopt=install_weak_deps=False epel-release
    fi
    # On Ubuntu, Rclone is in the universe component, which may not be enabled
    if [ "$os_id" = ubuntu ] && ! apt-cache show rclone > /dev/null 2>&1; then
        log "Enabling the universe component of Ubuntu, for Rclone"
        install_packages software-properties-common
        add-apt-repository -y universe
        apt_updated=false
    fi
    install_packages rclone
fi
if command -v rclone > /dev/null; then
    for user in "${client_users[@]}"; do
        if update_rclone_config "$user"; then
            rclone_users+=("$user")
        else
            log "Rclone is not configured for this dCache for $user. Continuing without it."
        fi
    done
else
    log "Installing Rclone failed. Continuing without it."
fi

#echo "Next step: write some PoolManager configuration."
#echo "Here is the default configuration:"
#echo '---------------------------------------------------'
#dcache-admin "PoolManager" "psu dump setup"
#echo '---------------------------------------------------'

echo
echo '---------------------------------------------------'
echo "This script has created a user for you:"
echo "Username: tester"
echo "Password: $PASSWD"
echo "The same password is used for the admin user of dCache"
echo
echo "Your admin console is available with the following command. You won't need a password. A ssh cert is used."
echo "ssh -p 22224 admin@localhost"
echo
echo "You can test uploading the README.md file with webdav now:"
echo "curl -k -v -u tester:$PASSWD -L -T README.md https://localhost:2880/home/tester/README.md"
echo
echo "Getting a macaroon authentication token:"
echo "curl -k -u tester:$PASSWD -X POST -H 'Content-Type: application/macaroon-request' -d '{ \"caveats\"  : [ \"path:/home/tester/\", \"activity:DOWNLOAD,LIST,UPLOAD,DELETE,MANAGE,READ_METADATA,UPDATE_METADATA,STAGE\" ], \"validity\" : \"PT12H\" }' --fail https://localhost:2880/"
echo
echo "The api is available at: https://localhost:3880/api/v1/"
if [ "$ada_installed" = true ]; then
    echo
    echo "Ada, a command line client for the API, is configured with the tester account for: ${client_users[*]}"
    echo "Other users can add this line to their ~/.netrc (chmod 600):"
    echo "machine localhost login tester password $PASSWD"
    echo "With a self-signed certificate, it needs the option --no-verify. Some examples:"
    echo "$ada_command --no-verify whoami"
    echo "$ada_command --no-verify list /home/tester"
    echo "$ada_command --no-verify upload README.md /home/tester/README-ada.md"
fi
if [ "${#rclone_users[@]}" -gt 0 ]; then
    echo
    echo "Rclone has a remote called 'dcache:' with the tester account, for: ${rclone_users[*]}"
    echo "Some examples:"
    echo "rclone copy README.md dcache:/home/tester/rclone-test"
    echo "rclone ls dcache:/home/tester"
fi
echo
echo "dCacheView, the web interface, is available at: https://localhost:3880/"
echo "or, if this server can be reached from outside, at: https://<hostname>:3880/"
echo "If you use a self-signed certificate, first open port 2880 on the same host name in your browser"
echo "(e.g. https://localhost:2880/) and accept the certificate there too."
echo "Otherwise uploads and downloads in dCacheView may fail."
if [ "$fake_tape" = true ]; then
    echo
    echo "Files written to /home/tester/tape are flushed to the fake tape backend in: $HSMBASE"
fi

if [ "${#backups[@]}" -gt 0 ]; then
    echo
    echo "WARNING: your previous dCache installation was set aside. These backups belong together:"
    printf '    %s\n' "${backups[@]}"
    echo "They keep using disk space until you remove them."
fi
