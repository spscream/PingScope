.PHONY: app test

VERSION ?= $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo 0.0.0-dev)
BUILD ?= $(shell git rev-list --count HEAD 2>/dev/null || echo 0)

export VERSION BUILD

app:
	bash scripts/make-app.sh

# Универсальный бинарник (Apple Silicon + Intel), как в Release workflow.
app-universal:
	UNIVERSAL=1 bash scripts/make-app.sh

test:
	swift test