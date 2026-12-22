INITDB ?= initdb
ZIG ?= zig
DOCKER ?= docker
ZIG_VERSION ?= 0.17.1
TEST_LINUX_IMAGE ?= phantom-test-linux

.PHONY: setup-db test test-stress test-reflink test-linux

setup-db:
	@mkdir -p test/postgres test/clickhouse/.clickhouse/servers/template
	@if [ ! -f test/postgres/template.db/PG_VERSION ]; then \
		"$(INITDB)" -D test/postgres/template.db -U postgres --auth=trust --no-sync -E UTF8 --locale=C; \
	fi
	cp config/config.xml config/users.xml test/clickhouse/.clickhouse/servers/template/

test-reflink:
	$(ZIG) test src/filesystem/reflink.zig

test:
	$(ZIG) build test --summary all

test-stress:
	$(ZIG) build test-stress --summary all

test-linux:
	$(DOCKER) build --build-arg ZIG_VERSION=$(ZIG_VERSION) -t $(TEST_LINUX_IMAGE) -f docker/test.Dockerfile docker
	$(DOCKER) run --rm --privileged --mount "type=bind,source=$(CURDIR),target=/source,readonly" $(TEST_LINUX_IMAGE)
