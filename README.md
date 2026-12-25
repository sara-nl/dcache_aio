# dCache AIO (dCache all-in-one)

A script that sets up a nice simple dCache all-in-one server.
It can be used to test functionality and try out specific versions of dCache.

Setting up a dCache instance using the [dcache book](https://www.dcache.org/manuals/Book-10.2/) 
can be time consuming. This script will make it easy to get started and can be used as guide to see which steps are needed to get to a running instance and how to configure a [hsm](https://www.dcache.org/manuals/Book-10.2/cookbook-writing-hsm-plugins.shtml) tape-backend.<br>
❢ Running the script again makes a new, empty installation. The existing one is set aside as a backup (see below).


Features:
- Optionally adds a fake tape backend (with `--hsmbase`)
  - using the nearline storage provider `copy` of dCache, which copies files to and from a secondary directory
  - add a tape pool which is configured to use this provider
- Installs PostgreSQL and dCache.
- Configures PostgreSQL for dCache.
- Sets up firewall rules.
- Generates a host certificate, unless `/etc/grid-security/hostcert.pem` and `hostkey.pem` already exist; an existing pair is reused (see [Host certificate](#host-certificate)).
- Sets up a webdav door with https
- Sets up a frontend/api door with https
- Installs [Ada](https://github.com/sara-nl/dcache-pyclient), a command line client for the dCache API
- Installs [Rclone](https://rclone.org/), with a remote called `dcache:`
- Tests the installation with the integration tests of Ada (see [Testing](#testing))
- Supports interactive mode for input if parameters aren't provided.

You'll need to specify two values or you will be prompted to give them.

- the data directory: dCache will store its data here. If it doesn't exist yet, the script offers to create it.
- the password for the test user. Username is already set to "tester".

Optionally, you can specify a location for the fake tape backend (`--hsmbase`): files which are set to be transferred to tape will be stored here. If the directory doesn't exist yet, the script offers to create it. Without it, no tape backend is set up. In interactive mode, the script asks whether you want one.

Both must be absolute paths, starting with `/`: dCache runs in its own working directory, so
a relative path would point to another place than where the script created the directory.

Because the script creates, moves and changes the owner of these directories, it refuses system
directories: `/`, `/bin`, `/boot`, `/dev`, `/etc`, `/lib` and the like, `/proc`, `/run`, `/sbin`,
`/sys`, `/tmp`, `/usr` and `/var`, and everything inside them, except inside `/usr/local` and
`/var/tmp`. `/home`, `/media`, `/mnt`, `/opt`, `/root` and `/srv` themselves are refused too, but
directories inside them are fine, for example `/srv/dcache`.

The script must be run as root.

Example:

    ./dcache_aio.sh --datadir=/srv/dcache --passwd=secret --hsmbase=/srv/fake-tape

The script asks which dCache version to install. With `--dcache-version`, it doesn't ask,
which is useful for automated tests:

- `--dcache-version=latest`: the latest version on dcache.org
- `--dcache-version=12.1`: the latest version of the 12.1 release series
- `--dcache-version=12.1.1`: exactly this version
- `--dcache-version=source`: build the master branch of dCache from source
- `--dcache-branch=<branch>`: build another branch of dCache from source

In the menu, you can also choose to build from source, and then enter a branch (default:
master). The script downloads the latest commit of the branch from
https://github.com/dCache/dcache to `/usr/local/src/dcache`, builds an rpm with Maven, without
the tests of dCache itself, and installs it. Building takes a few minutes, and Maven
downloads its dependencies to `/root/.m2`. Every run resets `/usr/local/src/dcache` to the
latest commit of the branch; if it contains changes that are not committed, the script exits.

With `--yes`, the script doesn't ask whether to create missing directories, or whether to set
aside an existing installation. If the script needs to ask a question but gets no input (for
example in an automated run), it exits with an error, instead of waiting or asking again.

## Supported platforms

The script runs on these platforms, on x86_64 (amd64) and on 64-bit ARM (aarch64, arm64):

| Platform | Package | Status |
|---|---|---|
| AlmaLinux 9.6 and 10, x86_64 | rpm | tested |
| AlmaLinux 10, aarch64 | rpm | tested, with the rpm from dcache.org and built from source |
| AlmaLinux 9, aarch64; other EL9 and EL10 (e.g. Rocky Linux) | rpm | should work, not tested yet |
| Debian 12 (bookworm), x86_64 | deb | tested, with the deb from dcache.org and built from source |
| Debian 13 (trixie), x86_64 | deb | tested, with the deb from dcache.org and built from source |
| Ubuntu 24.04 and 26.04, x86_64 | deb | tested, with the deb from dcache.org and built from source |
| Linux Mint 22 and 27 (based on Ubuntu 24.04 and 26.04), x86_64 | deb | tested, with the deb from dcache.org and built from source |
| Raspberry Pi OS 64-bit (based on Debian 13), Raspberry Pi 5 | deb | tested, with the deb from dcache.org and built from source (on a Pi 5 with 1 GB, with the memory check disabled, and 4 GB extra swap for the build) |
| Raspberry Pi OS 64-bit (based on Debian 13), Raspberry Pi 4 and 400 with 4 GB or more | deb | should work, not tested |
| Raspberry Pi OS 64-bit (based on Debian 12) | deb | should work, not tested yet |

You need at least 2 CPUs and 2 GB of memory. The script exits on other platforms, on 32-bit
systems (also the 32-bit Raspberry Pi OS), and with less than 2 GB of memory (e.g. Raspberry
Pi 3 and Zero 2 W). On a Raspberry Pi, a USB SSD or NVMe disk is much faster than an SD card,
also for `--datadir`.

On Debian, Ubuntu, Linux Mint and Raspberry Pi OS, the script adds the repository of postgresql.org with
its signing key (with the script that comes with `postgresql-common`). Debian 12 has no Java 21,
so there the script adds the repository of Adoptium (Eclipse Foundation) and installs Eclipse
Temurin 21; it first checks the signing key of Adoptium against its known fingerprint.
If that repository is already configured, the script uses it as it is. On Ubuntu, it enables
the `universe` component if needed, for Rclone. If `ufw` is active, the script opens the ports
of dCache in it, like it does in `firewalld`.

dCache needs Java 21. If another Java version is the default, the script makes Java 21 the
default (with `alternatives` or `update-alternatives`).

The script installs PostgreSQL 19 from postgresql.org. If another PostgreSQL service is
running or enabled, the script exits, because both would use the same port.

This also happens on a server where an earlier version of this script installed PostgreSQL 18.
If you disable PostgreSQL 18 (`systemctl disable --now postgresql-18`, or on Debian and Ubuntu
`systemctl disable --now postgresql@18-main`), its databases stay in `/var/lib/pgsql/18/data`
(on Debian and Ubuntu `/var/lib/postgresql/18/main`), and the script makes a new installation
with empty databases in PostgreSQL 19. The script doesn't upgrade the old databases.

If there already is a dCache installation, the script lists what it found and asks for
confirmation. It then sets everything aside and makes a clean, empty installation. Nothing
is deleted: all parts are renamed with the same suffix, for example `_old_20261214_153000`.
This applies to:

- the configuration: `/etc/dcache`, `/etc/grid-security/storage-authzdb` and, if it was
  changed, `/etc/ada.conf`
- the host certificate and key, if an earlier version of this script made them (see
  [Host certificate](#host-certificate))
- the pool directories in the data directory
- the files in the fake tape directory, if you use `--hsmbase`. The script only does this if the
  directory is owned by user `dcache`, as an earlier run leaves it; otherwise it exits, so that
  it never moves a directory with other files.
- the Zookeeper data in `/var/lib/dcache/zookeeper`
- the PostgreSQL databases `chimera`, `pinmanager` and `bulk`

Backups with the same suffix belong together: an old database can only be used with the old
pools. They keep using disk space until you remove them. If you use a different data directory
or fake tape directory than before, the old directory stays where it is.

The new installation reuses the SSH host key of the admin interface, so ssh clients still
recognize the server.

## Host certificate

The script makes a host certificate for `localhost`, `127.0.0.1` and the host names of the
server (`hostname -f` and `hostname -s`). It is signed by a CA that the script makes only for
this: the private key of that CA is deleted right away, so it can't sign anything else. The
script adds this CA to the certificates that the system trusts
(`/etc/pki/ca-trust/source/anchors/dcache-aio-ca.pem` on EL,
`/usr/local/share/ca-certificates/dcache-aio-ca.crt` on Debian and Ubuntu). So clients on the
server itself that use these certificates, like Rclone and curl, accept the certificate. Ada
uses its own list of certificates, so it still needs `--no-verify`. Other computers and
browsers don't know this CA.

If `/etc/grid-security/hostcert.pem` and `hostkey.pem` already exist, they are reused. A
self-signed certificate without a Subject Alternative Name (SAN), made by an earlier version
of this script, is set aside and replaced: most clients refuse such a certificate.

## Ada

The script installs [Ada](https://github.com/sara-nl/dcache-pyclient) in `/opt/dcache-pyclient`,
with a link in `/usr/bin`. The API address is in `/etc/ada.conf`, for all users. Ada reads the
account of the test user from `~/.netrc`. The script stores it there for root, and for the user
who started the script with `sudo`. Other entries in `~/.netrc` are kept.

Other users can add this line to their own `~/.netrc`, and make it readable only for
themselves (`chmod 600 ~/.netrc`); Ada refuses it otherwise:

    machine localhost login tester password <password>

With a self-signed certificate, Ada needs the option `--no-verify`:

    ada-cli --no-verify whoami
    ada-cli --no-verify list /home/tester

## Rclone

The script installs [Rclone](https://rclone.org/) from EPEL (on Debian and Ubuntu from the
distribution), unless it is already installed. In
`~/.config/rclone/rclone.conf`, it adds a remote called `dcache:`, that uses the WebDAV door
with the account of the test user. It does this for root, and for the user who started the
script with `sudo`. Other remotes are kept.

    rclone copy README.md dcache:/home/tester/rclone-test
    rclone ls dcache:/home/tester

Rclone checks the host certificate, because the system trusts the CA that signed it (see
[Host certificate](#host-certificate)). If you use your own self-signed certificate, add it to
the certificates that the system trusts, or Rclone refuses it.

## dCacheView

The web interface, dCacheView, is available at https://localhost:3880/, or at
`https://<hostname>:3880/` if the server can be reached from outside. For uploads and
downloads, it uses the WebDAV door on port 2880 of the same host name.

With a self-signed certificate, open both ports in your browser, using the same host name
(e.g. https://localhost:3880/ and https://localhost:2880/), and accept the certificate.
Otherwise uploads and downloads may fail.

If the server can't be reached directly, for example a VM behind NAT, you can forward both
ports with ssh and use the localhost addresses. Keep the port numbers the same:

    ssh -L 3880:localhost:3880 -L 2880:localhost:2880 <user>@<server>

To make downloads work in a browser with a self-signed certificate, the script sets
`webdav.redirect.on-read = false`: the WebDAV door relays the data, instead of redirecting
the client to a pool. In a production environment, you do want these redirects (the dCache
default), because they perform and scale much better. The pools then need host certificates
that the clients trust.

## Testing

At the end of the installation, the script runs the
[integration tests of Ada](https://github.com/sara-nl/dcache-pyclient/tree/main/tests/integration)
against the new dCache, as user `tester`. They test dozens of functions, such as creating,
moving and deleting files and directories, labels, extended attributes, checksums, staging, and
uploads and downloads. This takes a few minutes. The result is shown at the end of the output.
If tests fail, the script shows a warning, but its exit code is still 0.

The script downloads the tests from GitHub, for the version of Ada that it installed, and installs
`pytest` in `/opt/dcache-pyclient`. The tests use the directory `/home/tester/ada-integration-test`
in dCache, which is removed afterwards. The tests that obtain macaroons are skipped, because they
restrict these to the public IP address of the server, which doesn't work through `localhost`.
There are no quotas in a new installation, so the tests for quotas that are set are skipped too.

The tests don't run if Ada or Rclone could not be installed, if the password contains white space,
or if the server doesn't trust its own host certificate (for example your own self-signed
certificate).

You can also test an installation later with `.github/ci/test-installation.sh`. Run it on the
server, as the user who ran `dcache_aio.sh` with `sudo`:

    .github/ci/test-installation.sh <password> [<fake tape directory>]

It uploads and downloads files with WebDAV, Ada and Rclone, checks that dCacheView answers,
and, with a fake tape directory, checks that a file in `/home/tester/tape` is flushed to it,
and staged from it when the copy on disk is gone.

For every pull request that changes the script, GitHub Actions installs dCache this way in
fresh AlmaLinux 9 and 10, Debian 12 and 13, and Ubuntu 24.04 and 26.04 VMs, with `--dcache-version=latest --yes`,
and runs this test. It also runs every Monday, and you can start it by hand with another
dCache version. dcache.org doesn't accept connections from some GitHub runners; on such a
runner the test is skipped with a warning, so check the warnings of a run that passed.

## Warning

❢ DON'T RUN THIS ON A PRODUCTION SERVER!<br>
❢ Use on a test system only, at your own risk!
