> [!IMPORTANT]  
> Windows is not officially supported by this lib.

Zig lib allowing for a quick inialization of a postgres database, primarily for testing purposes. 

The lib allows you to test dropouts, by killing the database process and starting a new on the same socket.

# Usage

## Postgres

```zig
// stores source and dest paths, dest dir must exist
var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/postgres/template.db", "/tmp");
// frees template paths, instances are cleaned up separately
defer template.deinit();

// creates a temp folder inside the dest dir, and creates a reflink copy of the source
// starts postgres process using socket
// blocks until postgres ready message has been received
const instance = try template.spawn(.{ .log_level = .err });
// kills process if running and removes temp folder
defer instance.deinit();

// socket to be used as host
// i.e. psql -h {host} -U postgres
const host = instance.endpoint.unix_path;

// blocking until terminated
try instance.kill(.TERM);

// starts new process using same data source and socket.
try instance.spawn();
```

## Clickhouse

```zig
// stores source and dest paths, dest dir must exist
var template = try phantom.ClickhouseTemplate.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template", "/tmp");
// frees template paths, instances are cleaned up separately
defer template.deinit();

// creates a temp folder inside the dest dir, and creates a reflink copy of the source
// starts clickhouse process using the copied config
// blocks until clickhouse ready message has been received
const instance = try template.spawn(.{ .log_level = .err });
// kills process if running and removes temp folder
defer instance.deinit();

// native tcp port to be used with localhost
// i.e. clickhouse client --host localhost --port {port}
const port = instance.endpoint.port;

// blocking until terminated
try instance.kill(.TERM);

// starts new process using same data source, Memory engine rows do not survive a restart
try instance.spawn();
// read instance.endpoint.port again after restart, as the port may change
```

# Setup and testing

## Local

Install Zig 0.17.1, PostgreSQL 18, and ClickHouse. Put PostgreSQL's binaries
(`initdb`, `postgres`, and `psql`) and `clickhouse` on `PATH`. For Homebrew:

```sh
export PATH="$(brew --prefix postgresql@18)/bin:$PATH"
make setup-db
make test
```

`make setup-db` initializes the PostgreSQL template only if it does not already
exist and copies the ClickHouse configs into its template directory. ClickHouse
initializes its data on first startup; `clickhousectl` is not required. Override
`INITDB=/path/to/initdb` if needed. Run setup and tests as a non-root user.

Do not use `config/config.xml` and `config/users.xml` for production instances:
they are optimized for testing, not integrity and throughput.

`make test` runs the regular library and example tests, including reflink tests.
The 99-cycle PostgreSQL and ClickHouse spawn/kill and restart checks live in
`stress.zig` and are excluded from the default tests and CI. Run them explicitly
with `make test-stress` (or `zig build test-stress`) after `make setup-db`.
Stress tests require the same database binaries and reflink-capable filesystem
as the regular suite.
`make test-reflink` runs just the filesystem cloning tests. Local tests require
a reflink-capable filesystem (APFS on macOS, Btrfs on Linux), with the repository
and `/tmp` on the same filesystem for the example tests.

## Linux in Docker

```sh
make test-linux
```

This builds an Ubuntu image with Zig, PostgreSQL 18, and ClickHouse, then runs
`make setup-db` and the full `make test` suite as a non-root user. Both ARM64 and
AMD64 hosts are supported. Only Docker is required on the host.

The container needs `--privileged` and a Docker Linux kernel with Btrfs and loop
device support. It creates a disposable 4 GiB sparse Btrfs filesystem so the
repository, database templates, build cache, and `/tmp` all support reflinks.
The current working tree (including uncommitted changes) is copied from a
read-only mount; host database files and build caches are excluded. Test data
is discarded when the container exits, and failures propagate to Make.

Override `ZIG_VERSION`, `TEST_LINUX_IMAGE`, or `DOCKER` on the Make command line
if needed. The Docker image is cached between runs.

# Nice to know
The postgres logged message parser assumes a standard log prefix '%m \[%p\] '

https://www.postgresql.org/docs/current/runtime-config-logging.html
