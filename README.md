# How to build this site
This site is built using `mkdocs` and `mkdocs-jupyter`. Source is written in Jupyter Notebooks and in Markdown files. Plugins such as `mathjax` convert `LaTex` code into beautiful equations and math notations. Theming is using `mkdocs-material`.

Dependencies are managed with [uv](https://docs.astral.sh/uv/). The `Makefile` wraps the common commands, so use `make` rather than running the underlying tools directly. Run `make help` to list all targets.

## Useful links
 - https://www.mkdocs.org/getting-started/
 - https://github.com/danielfrg/mkdocs-jupyter
 - https://docs.astral.sh/uv/

## Set up instructions
### Install tooling

```bash
make meta-install
```

This installs `uv` and `direnv` with Homebrew.

### Environment & deps

```bash
make sync
```

This creates `.venv/` and installs the pinned dependencies from `pyproject.toml` and `uv.lock`. Python 3.12 is set in `.python-version`. To add or remove a dependency, use `uv add` or `uv remove` rather than editing `pyproject.toml` by hand.

### Running the dev server
```bash
make start
```

This serves the site at [http://localhost:8000](http://localhost:8000). The server reloads automatically on every save or update.

### Building and deploying
The source code for the site is under `src` folder. The built output is in `docs` folder. This is set up so, to work better with GitHub User pages. So, to build run

```bash
make build
```

Then publish using

```bash
make publish
# or with your own commit message
make publish MSG="add FOSS4G 2026 blog post"
```

The command `make publish` runs `git status`, stages everything with `git add .`, commits, and pushes to `master`. The commit message defaults to "updates committed via makefile" unless you pass `MSG`. Check `git status` first, because it stages every change in the repo. GitHub will take care of the rest.
