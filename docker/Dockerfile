# PostgreSQL 18.7 client and server tools are compiled in a throwaway stage because the
# Fedora base image (and its repositories) currently only provide 18.6. 18.6 and earlier
# dump pg_attver column options that cannot be restored, so backups of 18.7 databases fail
# verification. Remove this stage once the base image ships PostgreSQL >= 18.7.
FROM --platform=linux/amd64 quay.io/fedora/postgresql-18:18 AS pgbuild
USER root
ARG POSTGRESQL_VERSION=18.7
ARG POSTGRESQL_SHA256=441dfae4280cae3e0425e5f876f80559fb0731c140f1aae22b3e5a54d0411bfd
RUN dnf install -y gcc make bzip2 findutils perl perl-FindBin perl-IPC-Cmd perl-File-Compare perl-File-Copy perl-Time-HiRes readline-devel openssl-devel \
      libicu-devel lz4-devel libzstd-devel libxml2-devel libuuid-devel zlib-devel bison flex \
 && dnf clean all
RUN curl -fsSL "https://ftp.postgresql.org/pub/source/v${POSTGRESQL_VERSION}/postgresql-${POSTGRESQL_VERSION}.tar.bz2" -o /tmp/pg.tar.bz2 \
 && echo "${POSTGRESQL_SHA256}  /tmp/pg.tar.bz2" | sha256sum -c - \
 && tar -xjf /tmp/pg.tar.bz2 -C /tmp
# rpath keeps the new libpq/libs private to /usr/local so the base image libraries are untouched.
RUN cd /tmp/postgresql-${POSTGRESQL_VERSION} \
 && ./configure --prefix=/usr/local --with-openssl --with-icu --with-lz4 --with-zstd --with-libxml --with-uuid=e2fs \
      LDFLAGS='-Wl,-rpath,/usr/local/lib' \
 && make -j"$(nproc)" world-bin \
 && make install-world-bin DESTDIR=/pgroot

# This image provides a postgres installation from which to run backups
FROM --platform=linux/amd64 quay.io/fedora/postgresql-18:18

# Change timezone to PST for convenience
ENV TZ=PST8PDT

# Set the workdir to be root
WORKDIR /

# Load the backup scripts into the container (must be executable).
COPY backup.* /

# ========================================================================================================
# Install go-crond (from https://github.com/webdevops/go-crond)
#
# CRON Jobs in OpenShift:
#  - https://blog.danman.eu/cron-jobs-in-openshift/
# --------------------------------------------------------------------------------------------------------
ARG SOURCE_REPO=webdevops
ARG GOCROND_VERSION=23.2.0
ADD https://github.com/$SOURCE_REPO/go-crond/releases/download/$GOCROND_VERSION/go-crond.linux.amd64 /usr/bin/go-crond

USER root

ARG MINIO_CLIENT_VERSION=RELEASE.2025-08-13T08-35-41Z
RUN curl -fsSL "https://github.com/minio/mc/releases/download/${MINIO_CLIENT_VERSION}/mc.linux-amd64.${MINIO_CLIENT_VERSION}" -o /usr/bin/mc
RUN chmod +x /usr/bin/mc
RUN chmod +x /usr/bin/go-crond
# ========================================================================================================

# ========================================================================================================
# Perform operations that require root privilages here ...
# --------------------------------------------------------------------------------------------------------
RUN echo $TZ > /etc/timezone
# ========================================================================================================

# The column command is missing from quay.io/fedora/postgresql-14:14
RUN dnf install -y util-linux

# Install the 18.7 tools into /usr/local, which precedes /usr/bin on PATH, so pg_dump, psql,
# pg_ctl, postgres and the run-postgresql start script all resolve to 18.7.
COPY --from=pgbuild /pgroot/usr/local/ /usr/local/
ARG POSTGRESQL_VERSION=18.7
RUN ldconfig && pg_dump --version | grep -F "${POSTGRESQL_VERSION}" && postgres --version | grep -F "${POSTGRESQL_VERSION}"

# Important - Reset to the base image's user account.
USER 26

# Set the default CMD.
CMD sh /backup.sh
