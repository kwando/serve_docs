build:
    gleam export escript

install: build
    cp serve_docs ~/.local/bin/serve_docs
