IMAGE ?= seizu-sandbox:dev
AGENT_IMAGE ?= seizu-sandbox:agent-dev

.PHONY: sync test lint build check build-agent check-agent

sync:
	uv sync --frozen

test: sync
	uv run --frozen --no-sync pytest

lint: sync
	uv run --frozen --no-sync pre-commit run --all-files

# Builds for the host's architecture; AgentCore Runtime runs linux/arm64.
build:
	docker buildx build --load --target sandbox --tag $(IMAGE) .

build-agent:
	docker buildx build --load --target agent --tag $(AGENT_IMAGE) .

check: build
	scripts/check-image.sh $(IMAGE)

check-agent: build-agent
	scripts/check-image.sh $(AGENT_IMAGE)
