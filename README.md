> [!IMPORTANT]  
> Windows is not officially supported by this lib.

Zig lib allowing for a quick inialization of a postgres database, primarily for testing purposes. 

The lib allows you to test dropouts, by killing the database process and starting a new on the same socket.

# Usage
```zig
// creates a temp folder inside the dest dir, and creates a reflink copy of the source file
var database = try Phantom.init(allocator, io, "./test/template.db", "/tmp", .{});
// kills process if running and removes temp folder
defer database.deinit();

// starts postgres process using socket
// bolcks until postgress ready message has been received
try database.spawn();

// socket to be used as host
// i.e. psql -h {host} -U postgres
const host = database.socket_path;

// blocking until terminated
try database.kill(.TERM);

// starts new process using same data source and socket.
try database.spawn();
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

# Optional migration and seed of data.
clickhousectl local client template \
    --queries-file /path/to/schema.sql

clickhousectl local client template \
    --queries-file /path/to/seed.sql

# Stop server.
clickhousectl local clickhouse stop template

# Copy config
cp ./config/* ./test/clickhouse/.clickhouse/servers/template/

```

# Nice to know
The postgres logged message parser assumes a standard log prefix '%m \[%p\] '

https://www.postgresql.org/docs/current/runtime-config-logging.html

# Deps
https://github.com/postgres/postgres.git
