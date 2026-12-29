DB ?=
FROM ?=
TO ?=
REPO ?=

.DEFAULT_GOAL := help

.PHONY: help setup start stop build rebuild restart shell mysql logs sync test list issues stats purge db-rename restore

help:
	@printf '%s\n' \
		'Server:' \
		'  make setup                          Write .env, asking for each setting' \
		'  make start                          Start the server' \
		'  make stop                           Stop and remove the container' \
		'  make restart                        Stop then start' \
		'  make test                           Check that the server accepts connections' \
		'Image:' \
		'  make build                          Build the Docker image' \
		'  make rebuild                        Build without cache, then start' \
		'Inspect:' \
		'  make logs                           Tail the sync log' \
		'  make sync                           Run one sync cycle now' \
		'  make shell                          Bash shell in the container' \
		'  make mysql                          MySQL client on the server' \
		'Databases:' \
		'  make list                           List databases, prefixes, repositories' \
		'  make issues [DB=<database>]         List issues' \
		'  make stats                          Issue counts per database' \
		'  make restore [DB=<database>]        Load databases from backups/' \
		'  make purge DB=<database>            Drop a database and its backup' \
		'  make db-rename FROM=<db> TO=<name> [REPO=<url>]' \
		'                                      Rename a database (TO gets the beads_ prefix) after confirmation'

setup:
	@./bin/setup.sh

start:
	docker compose up -d

stop:
	docker compose down

build:
	docker compose build

rebuild:
	docker compose build --no-cache
	$(MAKE) start

restart: stop start

shell:
	docker compose exec dolt bash

mysql:
	docker compose exec dolt mysql -h 127.0.0.1 -P 3307 -u root

logs:
	docker compose exec dolt tail -F /data/.sync/sync.log

sync:
	docker compose exec -T dolt bash -c 'set -o pipefail; gosu dev /usr/local/bin/sync.sh 2>&1 | tee -a /data/.sync/sync.log'

test:
	@ok=0; \
	for i in 1 2 3 4 5 6 7 8 9 10; do \
		if docker compose exec -T dolt mysql --protocol=TCP -h 127.0.0.1 -P 3307 -u root -N --batch -e "SHOW DATABASES" >/dev/null 2>&1; then \
			ok=1; \
			break; \
		fi; \
		sleep 1; \
	done; \
	port=$$(docker compose port dolt 3307 2>/dev/null | sed 's/.*://'); \
	if [ "$$ok" -eq 1 ]; then \
		printf '%s\n' "✅ Dolt is serving on port $${port:-3307}"; \
	else \
		printf '%s\n' "❌ Dolt is not serving on port $${port:-3307}" >&2; \
		exit 1; \
	fi

list:
	@./bin/databases.sh list

issues:
	@./bin/databases.sh issues $(DB)

stats:
	@./bin/databases.sh stats

purge:
	@./bin/databases.sh purge $(DB)

db-rename:
	@./bin/databases.sh rename "$(FROM)" "$(TO)" "$(REPO)"

restore:
	@./bin/databases.sh restore $(DB)
