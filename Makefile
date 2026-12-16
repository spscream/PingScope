.PHONY: app test

app:
	bash scripts/make-app.sh

test:
	swift test
