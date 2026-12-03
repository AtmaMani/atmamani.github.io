TARGET_MAX_CHAR_NUM=20

all: help

.PHONY: meta-install
## Install development environment tooling
meta-install:
	brew install uv
	brew install direnv

.PHONY: sync
## create or update the project env from pyproject.toml and uv.lock
sync:
	uv sync

.PHONY: start
## build on-the-fly and serve local site
start:
	uv run mkdocs serve

.PHONY: build
## Run build saved files into html
build:
	uv run mkdocs build --site-dir docs

MSG ?= updates committed via makefile
export MSG

.PHONY: publish
## git add, commit, push to origin. Pass a message with MSG="..."
publish:
	git status
	git add .
	git commit -m "$$MSG"
	git push origin master

## Help message
help:
	@echo ''
	@echo 'Usage:'
	@echo '  make <target>'
	@echo ''
	@echo 'Targets:'
	@awk '/^[a-zA-Z\-\_0-9]+:/ { \
		helpMessage = match(lastLine, /^## (.*)/); \
		if (helpMessage) { \
			helpCommand = substr($$1, 0, index($$1, ":")-1); \
			helpMessage = substr(lastLine, RSTART + 3, RLENGTH); \
			printf "  %-$(TARGET_MAX_CHAR_NUM)s %s\n", helpCommand, helpMessage; \
		} \
	} \
	{ lastLine = $$0 }' $(MAKEFILE_LIST)