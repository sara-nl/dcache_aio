# dCache AIO (dCache all-in-one)

A script that sets up a nice simple dCache all-in-one server.
It can be used to test functionality and try out specific versions of dCache.

Setting up a dCache instance using the [dcache book](https://www.dcache.org/manuals/Book-10.2/) 
can be time consuming. This script will make it easy to get started and can be used as guide to see which steps are needed to get to a running instance and how to configure a [hsm](https://www.dcache.org/manuals/Book-10.2/cookbook-writing-hsm-plugins.shtml) tape-backend.<br>
❢ Running the script again makes a new, empty installation. The existing one is set aside as a backup (see below).


Features:
- Optionally adds a fake tape backend (with `--hsmbase`)
  - using a simple (hsm) ruby script to copy files to a secondary directory
  - add a tape pool which is configured to use this script hsm script
- Installs PostgreSQL and dCache.
- Configures PostgreSQL for dCache.
- Sets up firewall rules.
- Generates a self-signed host certificate, unless `/etc/grid-security/hostcert.pem` and `hostkey.pem` already exist; an existing pair is reused.
- Sets up a webdav door with https
- Sets up a frontend/api door with https
- Installs [Ada](https://github.com/sara-nl/dcache-pyclient), a command line client for the dCache API
- Installs [Rclone](https://rclone.org/), with a remote called `dcache:`
- Supports interactive mode for input if parameters aren't provided.

You'll need to specify two values or you will be prompted to give them.

- the data directory: dCache will store its data here. If it doesn't exist yet, the script offers to create it.
- the password for the test user. Username is already set to "tester".

Optionally, you can specify a location for the fake tape backend (`--hsmbase`): files which are set to be transfered to tape by the hsm script will be stored here. If the directory doesn't exist yet, the script offers to create it. Without it, no tape backend is set up. In interactive mode, the script asks whether you want one.

The script must be run as root.

Example:

    ./dcache_aio.sh --datadir=/srv/dcache --passwd=secret --hsmbase=/srv/fake-tape

The script asks which dCache version to install. With `--dcache-version`, it doesn't ask,
which is useful for automated tests:

- `--dcache-version=latest`: the latest version on dcache.org
- `--dcache-version=12.1`: the latest version of the 12.1 release series
- `--dcache-version=12.1.1`: exactly this version

With `--yes`, the script doesn't ask whether to create missing directories, or whether to set
aside an existing installation. If the script needs to ask a question but gets no input (for
example in an automated run), it exits with an error, instead of waiting or asking again.

Tested on AlmaLinux 9.6 and 10<br>
minimal 2 cpu and 2GB memory

The script installs PostgreSQL 19 from postgresql.org. If another PostgreSQL service is
running or enabled, the script exits, because both would use the same port.

This also happens on a server where an earlier version of this script installed PostgreSQL 18.
If you disable PostgreSQL 18 (`systemctl disable --now postgresql-18`), its databases stay in
`/var/lib/pgsql/18/data`, and the script makes a new installation with empty databases in
PostgreSQL 19. The script doesn't upgrade the old databases.

If there already is a dCache installation, the script lists what it found and asks for
confirmation. It then sets everything aside and makes a clean, empty installation. Nothing
is deleted: all parts are renamed with the same suffix, for example `_old_20261214_153000`.
This applies to:

- the configuration: `/etc/dcache`, `/etc/grid-security/storage-authzdb` and, if it was
  changed, `/etc/ada.conf`
- the pool directories in the data directory
- the files in the fake tape directory, if you use `--hsmbase`
- the Zookeeper data in `/var/lib/dcache/zookeeper`
- the PostgreSQL databases `chimera`, `pinmanager` and `bulk`

Backups with the same suffix belong together: an old database can only be used with the old
pools. They keep using disk space until you remove them. If you use a different data directory
or fake tape directory than before, the old directory stays where it is.

The new installation reuses the SSH host key of the admin interface, so ssh clients still
recognize the server.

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

The script installs [Rclone](https://rclone.org/) from EPEL, unless it is already installed. In
`~/.config/rclone/rclone.conf`, it adds a remote called `dcache:`, that uses the WebDAV door
with the account of the test user. It does this for root, and for the user who started the
script with `sudo`. Other remotes are kept.

    rclone copy README.md dcache:/home/tester/rclone-test
    rclone ls dcache:/home/tester

For this remote, Rclone doesn't check the host certificate
(`override.no_check_certificate = true`). Don't do this in production.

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

After an installation, you can test it with `.github/ci/test-installation.sh`. Run it on the
server, as the user who ran `dcache_aio.sh` with `sudo`:

    .github/ci/test-installation.sh <password> [<fake tape directory>]

It uploads and downloads files with WebDAV, Ada and Rclone, checks that dCacheView answers,
and, with a fake tape directory, checks that a file in `/home/tester/tape` is flushed to it.

For every pull request that changes the script, GitHub Actions installs dCache this way in
fresh AlmaLinux 9 and 10 VMs, with `--dcache-version=latest --yes`, and runs this test. It
also runs every Monday, and you can start it by hand with another dCache version.

## Warning

❢ DON'T RUN THIS ON A PRODUCTION SERVER!<br>
❢ Use on a test system only, at your own risk!
