> [!IMPORTANT]  
> Windows is not officially supported by this lib.

Zig lib allowing for a quick inialization of a postgres database, primarily for testing purposes. 

The lib allows you to test dropouts, by killing the database process and starting a new on the same socket.

# Usage

## Postgres

```zig
// stores source and dest paths, dest dir must exist
var template = try phantom.PostgresTemplate.init(allocator, io, "./test/postgres/template.db", "/tmp");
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
const host = instance.socket_path;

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
const port = instance.port;

// blocking until terminated
try instance.kill(.TERM);

// starts new process using same data source, Memory engine rows do not survive a restart
try instance.spawn();
// read instance.port again after restart, as the port may change
```

# Create db

## Postgres

```zsh
/opt/homebrew/opt/postgresql@18/bin/initdb -D test/postgres/template.db -U postgres --auth=trust --no-sync -E UTF8 --locale=C
```

## Clickhouse

Do not use the config.xml and users.xml for production instances, as it is optimized for consistency and performance, not integrity and throughput.

```zsh
# Start by pinning the clickhouse version to ensure no later external resolve
clickhousectl local install 26.12
clickhousectl local use 26.12

# Create template clickhouse instance.
cd ./test/clickhouse

clickhousectl local clickhouse start template --version 26.12

# Stop server.
clickhousectl local clickhouse stop template

# Copy config
cp ./config/* ./test/clickhouse/.clickhouse/servers/template/

```

# Nice to know
The postgres logged message parser assumes a standard log prefix '%m \[%p\] '

https://www.postgresql.org/docs/current/runtime-config-logging.html
