# pg-skip Phase 0 — convenience targets.
#
# Real orchestration lives in scripts/run-test.sh. This Makefile is just shortcuts
# for poking at the running stack from your laptop.

SHELL := /bin/bash

REPO_ROOT := $(shell pwd)
COMPOSE   := docker compose --project-directory $(REPO_ROOT) -f $(REPO_ROOT)/docker-compose.yml

.PHONY: help up down migrate seed-small seed-large psql tail-logs test-smoke clean preflight

help:
	@echo "pg-skip Make targets:"
	@echo "  make preflight     # run scripts/preflight.sh"
	@echo "  make up            # bring up postgres + pgbouncer + app (no loadgen, no collector)"
	@echo "  make down          # docker compose down -v"
	@echo "  make migrate       # apply db/migrations/*.sql against the running postgres"
	@echo "  make seed-small    # seed Design 1 with 1M rows + Design 2 with N=128 / 1M cap"
	@echo "  make seed-large    # seed Design 1 with 100M rows (slow, several minutes)"
	@echo "  make psql          # open a psql shell against the postgres container"
	@echo "  make tail-logs     # docker compose logs -f"
	@echo "  make test-smoke    # 60s @ 100rps, K=10, design=single — end-to-end pipeline test"
	@echo "  make clean         # destroy the entire stack and runs/_adhoc"

preflight:
	$(REPO_ROOT)/scripts/preflight.sh

up:
	$(COMPOSE) up -d postgres pgbouncer app

down:
	$(COMPOSE) down -v --remove-orphans

migrate:
	@for f in $(REPO_ROOT)/db/migrations/V*.sql; do \
	    echo ">>> $$f"; \
	    $(COMPOSE) exec -T -e PGPASSWORD=pgskip postgres \
	        psql -v ON_ERROR_STOP=1 -U pgskip -d pgskip \
	        -f /db/migrations/$$(basename $$f); \
	done

seed-small:
	$(COMPOSE) exec -T -e PGPASSWORD=pgskip postgres \
	    psql -v ON_ERROR_STOP=1 -U pgskip -d pgskip \
	    -v inventory=1000000 -f /db/seed/seed_design1.sql
	$(COMPOSE) exec -T -e PGPASSWORD=pgskip postgres \
	    psql -v ON_ERROR_STOP=1 -U pgskip -d pgskip \
	    -v inventory=1000000 -v partitions=128 -f /db/seed/seed_design2.sql

seed-large:
	$(COMPOSE) exec -T -e PGPASSWORD=pgskip postgres \
	    psql -v ON_ERROR_STOP=1 -U pgskip -d pgskip \
	    -v inventory=100000000 -f /db/seed/seed_design1.sql

psql:
	$(COMPOSE) exec -e PGPASSWORD=pgskip postgres \
	    psql -U pgskip -d pgskip

tail-logs:
	$(COMPOSE) logs -f --tail=100

test-smoke:
	$(REPO_ROOT)/scripts/run-test.sh \
	    --design single \
	    --inventory 1000000 \
	    --rps 100 \
	    --avg-k 10 \
	    --k-distribution constant \
	    --duration 60s \
	    --warmup 10s \
	    --sample-interval 5s

clean:
	$(COMPOSE) down -v --remove-orphans
	rm -rf $(REPO_ROOT)/runs/_adhoc
