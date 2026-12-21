.PHONY: setup-db test test-reflink

setup-db:
	/opt/homebrew/opt/postgresql@18/bin/initdb -D test/postgres/template.db -U postgres --auth=trust --no-sync -E UTF8 --locale=C
	cd ./test/clickhouse
	clickhousectl local clickhouse start template --version 26.12
	clickhousectl local clickhouse stop template
	cd ../../
	cp ./config/* ./test/clickhouse/.clickhouse/servers/template/


test-reflink:
	zig test src/reflink.zig
	zig test src/reflink.zig -target aarch64-linux-musl -femit-bin=test-linux --test-no-exec
	@docker run --rm -it --privileged -v "$$PWD:/work" alpine:latest sh -c ' \
		apk add --no-cache btrfs-progs e2fsprogs-extra && \
		dd if=/dev/zero of=/tmp/btrfs.img bs=1M count=200 && \
		mkfs.btrfs -q /tmp/btrfs.img && \
		mkdir -p /mnt/cow_test && \
		mount -o loop /tmp/btrfs.img /mnt/cow_test && \
		cd /mnt/cow_test && \
		/work/test-linux \
		'
	@rm test-linux

test:
	zig build test --summary all
	make test-reflink
