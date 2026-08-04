# serve_docs

** NOT publsihed on hex yet **

[![Package Version](https://img.shields.io/hexpm/v/serve_docs)](https://hex.pm/packages/serve_docs)
[![Hex Docs](https://img.shields.io/badge/hex-docs-ffaff3)](https://serve-docs.hexdocs.pm/)

A dev tool that watches `.gleam` and `README.md` files in a Gleam project,
rebuilds `gleam docs build` when files change, and serves the output via HTTP.

```
Listening on http://127.0.0.1:8002
                                        __
     ________  ______   _____      ____/ /___  __________
    / ___/ _ \/ ___/ | / / _ \    / __  / __ \/ ___/ ___/
   (__  )  __/ /   | |/ /  __/   / /_/ / /_/ / /__(__  )
  /____/\___/_/    |___/\___/____\__,_/\____/\___/____/
                           /_____/

    Project Root: /Users/kwando/projects/serve_docs
    Project Name: serve_docs
    Debounce: 3300ms
```

```sh
gleam add --dev serve_docs

# Then you can run it like this
gleam run -m serve_docs -- --port 8080 --debounce 2000 --log-level debug
# Defaults: port 8002, debounce 3000ms, log-level info
```

I found it is most convenient to export this tool as an escript and have it on
my path, then I do not need to polute my project with all the dependencies of
this project.

```sh
git clone git@github.com:kwando/serve_docs.git
cd serve_docs
gleam export escript

# plop the escript in some directory available on your PATH
cp serve_docs ~/.local/bin/

# then you can just run it
cd ~/projects/my_project && serve_docs --port 4782
```
