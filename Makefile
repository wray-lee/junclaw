COMPOSE ?= docker compose
BUILDX ?= docker buildx
ifeq ($(origin IMAGE),undefined)
IMAGE := $(if $(JUNCLAW_IMAGE),$(JUNCLAW_IMAGE),$(if $(NULLCLAW_IMAGE),$(NULLCLAW_IMAGE),junclaw:local))
endif
ifeq ($(origin DOCKER_TARGET),undefined)
DOCKER_TARGET := $(if $(JUNCLAW_DOCKER_TARGET),$(JUNCLAW_DOCKER_TARGET),$(if $(NULLCLAW_DOCKER_TARGET),$(NULLCLAW_DOCKER_TARGET),release))
endif
ifeq ($(origin VERSION),undefined)
VERSION := $(if $(JUNCLAW_VERSION),$(JUNCLAW_VERSION),$(if $(NULLCLAW_VERSION),$(NULLCLAW_VERSION),dev))
endif
PROFILE ?= gateway
SERVICE ?= gateway
RUN_ARGS ?=
CONFIG_ARGS ?= --interactive
COMPOSE_BAKE ?= true
ifeq ($(origin JUNCLAW_PORT),undefined)
JUNCLAW_PORT := $(if $(NULLCLAW_PORT),$(NULLCLAW_PORT),3210)
endif
ifeq ($(origin JUNCLAW_BIND),undefined)
JUNCLAW_BIND := $(if $(NULLCLAW_BIND),$(NULLCLAW_BIND),127.0.0.1)
endif
ifeq ($(origin JUNCLAW_UID),undefined)
JUNCLAW_UID := $(if $(NULLCLAW_UID),$(NULLCLAW_UID),$(shell id -u))
endif
ifeq ($(origin JUNCLAW_GID),undefined)
JUNCLAW_GID := $(if $(NULLCLAW_GID),$(NULLCLAW_GID),$(shell id -g))
endif
NULLCLAW_PORT := $(JUNCLAW_PORT)
NULLCLAW_BIND := $(JUNCLAW_BIND)
NULLCLAW_UID := $(JUNCLAW_UID)
NULLCLAW_GID := $(JUNCLAW_GID)

export COMPOSE_BAKE
export JUNCLAW_IMAGE := $(IMAGE)
export JUNCLAW_DOCKER_TARGET := $(DOCKER_TARGET)
export JUNCLAW_VERSION := $(VERSION)
export JUNCLAW_PORT
export JUNCLAW_BIND
export JUNCLAW_UID
export JUNCLAW_GID
export NULLCLAW_IMAGE := $(IMAGE)
export NULLCLAW_DOCKER_TARGET := $(DOCKER_TARGET)
export NULLCLAW_VERSION := $(VERSION)
export NULLCLAW_PORT
export NULLCLAW_BIND
export NULLCLAW_UID
export NULLCLAW_GID

.PHONY: build config up down run agent status shell logs check-buildx

check-buildx:
	$(BUILDX) version >/dev/null

build: check-buildx
	$(COMPOSE) --profile $(PROFILE) build $(SERVICE)

config: check-buildx
	$(COMPOSE) --profile agent run --rm agent onboard $(CONFIG_ARGS)

up: check-buildx
	$(COMPOSE) --profile $(PROFILE) up -d --build $(SERVICE)

down:
	$(COMPOSE) --profile agent --profile gateway down

run:
	$(COMPOSE) --profile agent run --rm agent $(RUN_ARGS)

agent:
	$(COMPOSE) --profile agent run --rm agent agent

status:
	$(COMPOSE) --profile agent run --rm agent status

shell:
	$(COMPOSE) --profile agent run --rm --entrypoint /bin/sh agent

logs:
	$(COMPOSE) --profile $(PROFILE) logs -f $(SERVICE)
