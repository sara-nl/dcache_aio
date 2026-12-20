# dCache AIO on Debian 12 (Bookworm)

## Tested environment

- **Hardware:** Raspberry Pi 5 Model B Rev 1.0
- **OS:** Debian GNU/Linux 12 (Bookworm), Raspberry Pi OS 64-bit
- **Architecture:** arm64 (aarch64)
- **Java:** Eclipse Temurin 21.0.13.1 LTS
- **PostgreSQL:** 19.0
- **dCache:** 12.1.2

Debian 12 does not provide OpenJDK 21 in its standard repositories.
The modified installer uses Eclipse Temurin 21 on Bookworm instead.
The Adoptium repository must currently be configured manually.

## 1. Install Java 21

Run the following commands as root. The repository configuration below
uses the native Debian package architecture (arm64 on the tested system).

```bash
apt install curl ca-certificates gnupg
curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public | gpg --dearmor -o /usr/share/keyrings/adoptium.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb bookworm main" > /etc/apt/sources.list.d/adoptium.list
apt update
apt install temurin-21-jdk
java -version
ls -l /usr/lib/jvm/
```

The Java installation directory on the tested Raspberry Pi was:

```text
/usr/lib/jvm/temurin-21-jdk-arm64
```

## 2. PostgreSQL 19

PostgreSQL 19 is available for Bookworm ARM64 from the official PGDG
repository. No changes to the PostgreSQL installation function or the
`pg_version=19` setting were needed.

The installer already handles these steps. During testing, they were
performed manually before running the installer:

```bash
apt install postgresql-common
/usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y bookworm
apt install postgresql-19
pg_lsclusters
```

The resulting cluster was 19/main, online on port 5432, with locale
C.UTF-8 and UTF8 encoding. The PGDG warning about unsupported armhf
packages did not prevent installation of the native arm64 packages.

## 3. Installer changes

The modified `dcache_aio.sh` accepts Debian 12, selects `temurin-21-jdk`
when `deb_codename` is bookworm, and detects Java 21 under `/usr/lib/jvm`
without requiring an OpenJDK-specific directory name.

Both dCache 10.0.31 and 12.1.2 Debian packages were inspected and neither
explicitly depends on an OpenJDK package. Only 12.1.2 was successfully
installed and tested in this environment.

## 4. Install dCache

Run the modified installer from its checkout directory:

```bash
./dcache_aio.sh --datadir=/srv/dcache --passwd=secret --hsmbase=/srv/fake-tape --dcache-version=12.1.2
```

The password above is an example for an isolated test system only.
The installer may ask for confirmation before creating directories or
setting aside an existing installation.

## 5. Verify the installation

Upload a test file using WebDAV from the checkout directory:

```bash
curl -k -v -u tester:secret -L -T README.md https://localhost:2880/home/tester/README.md
```

The actual test returned:

```text
HTTP/1.1 201 Created
Server: dCache/12.1.2
Location: https://localhost:2880/home/tester/README.md
10211 bytes uploaded
```

The installation and WebDAV upload were successful.

## 6. Limitations

- The Adoptium repository setup is not yet automated by the installer.
- AMD64 and other supported operating systems were not regression tested
  as part of this Debian 12 test.
- Fake tape staging and retrieval were not independently verified.
- PostgreSQL was installed manually during this test; a fresh unattended
  installation of all dependencies has not been independently verified.
- This installer is intended for test systems only. It configures local
  PostgreSQL trust authentication, grants the dcache database user
  superuser privileges, and uses a self-signed certificate. The `curl -k`
  option disables TLS certificate verification.

