# Test suite

Characterization tests for the Mokuro Reader plugin. Their purpose is to pin
the *current* behavior of the code so it can be refactored safely: if a change
alters observable behavior, a test should fail.

## Running

No dependencies are required beyond the `luajit` that ships with the dev
environment:

```sh
luajit spec/run.lua
```

If you install the standard Lua test runner you can use it instead — the specs
are written against the standard busted/luassert API:

```sh
luarocks install busted
busted
```

## Layout

| Spec | Module under test | Covers |
| --- | --- | --- |
| `mokuroparser_spec.lua` | `mokuroparser.lua` | JSON parsing, page lookup (0/1-indexed), block-text concatenation. |
| `geometry_spec.lua` | `mokuro_geometry.lua` | `clamp`, `round`, `scale_dims`, `adaptive_px`, `clamp_rect`, `point_in_rounded_rect`, `block_containing`. |
| `text_spec.lua` | `mokuro_text.lua` | CJK space stripping, trailing-particle fallback (defaults + `particles.txt`), context calculation, `plain_find`. |
| `image_path_spec.lua` | `mokuro_paths.lua` + `main.lua` | Archive path helpers, and `MokuroReader:_findImageEntry` matching/fallback. |
| `reader_spec.lua` | `main.lua` | `findBlockAtPosition` (single / dual / fit-to-screen branches), `getBlocksInPanel`, Anki context, `onCloseDocument`. |

## How it works

The plugin's `require`s fall into two groups: KOReader-internal modules (logger,
rapidjson, device, the widget tree, `G_reader_settings`, …) that do not exist
outside a running KOReader, and the plugin's own sibling modules (`mokuroparser`,
`mokuro_geometry`, `mokuro_text`, `mokuro_paths`). `spec/support/mocks.lua`
installs lightweight stand-ins for the former, puts the repo root on
`package.path` so the latter resolve, and drops them from `package.loaded`
before each load so every test gets a fresh copy with no leftover state.

The pure helpers live in `mokuro_geometry` / `mokuro_text` / `mokuro_paths` and
are required directly by their specs — no test-only export hatch is needed. The
stateful widget logic stays in `main.lua`; `mocks.load_main()` simply
`require`s it against the installed mocks and returns the `MokuroReader` module.

`mokuro_text` looks for `particles.txt` in its own directory; tests redirect
that search with `mokuro_text.set_particles_dir(dir)` (see the
`spec/fixtures/*` directories) rather than relying on file placement.

`spec/support/busted_shim.lua` is a tiny, dependency-free implementation of the
`describe` / `it` / `assert` subset the specs use, activated only when a real
busted is absent.

## When you refactor

Keep the pure helpers in their own modules and have each spec `require` the
module it covers. If you move a helper between modules, update the corresponding
`require` in its spec; the assertions themselves should not need to change —
that is the signal that the refactor preserved behavior.
