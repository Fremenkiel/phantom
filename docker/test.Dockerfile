FROM ubuntu:24.04

ARG ZIG_VERSION=0.17.1

# Install only the binaries: database servers are started by the tests.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
        make xz-utils btrfs-progs util-linux \
    && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        -o /usr/share/keyrings/postgresql.asc \
    && echo 'deb [signed-by=/usr/share/keyrings/postgresql.asc] https://apt.postgresql.org/pub/repos/apt noble-pgdg main' \
        > /etc/apt/sources.list.d/pgdg.list \
    && curl -fsSL https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key \
        | gpg --dearmor -o /usr/share/keyrings/clickhouse.gpg \
    && echo 'deb [signed-by=/usr/share/keyrings/clickhouse.gpg] https://packages.clickhouse.com/deb stable main' \
        > /etc/apt/sources.list.d/clickhouse.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends postgresql-18 clickhouse-common-static \
    && rm -rf /var/lib/apt/lists/*

RUN case "$(dpkg --print-architecture)" in \
        amd64) arch=x86_64 ;; \
        arm64) arch=aarch64 ;; \
        *) echo 'Unsupported architecture' >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${arch}-linux-${ZIG_VERSION}.tar.xz" -o /var/tmp/zig.tar.xz \
    && mkdir /opt/zig \
    && tar -xJf /var/tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
    && rm /var/tmp/zig.tar.xz \
    && useradd --create-home tester

ENV PATH="/opt/zig:/usr/lib/postgresql/18/bin:${PATH}"
COPY test-linux.sh /usr/local/bin/test-linux
ENTRYPOINT ["bash", "/usr/local/bin/test-linux"]
