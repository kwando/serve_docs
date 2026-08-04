.PHONY: build install clean release

src/serve_docs.gleam: src/startup_message_template.txt
	gleam run -m cog

serve_docs: src/*
	gleam export escript

build: serve_docs


install: serve_docs
	cp serve_docs ~/.local/bin/serve_docs

clean:
	rm serve_docs

release: build
	gleam run -m gleepack build
