This directory intentionally contains **no** `particles.txt`.

`text_spec.lua` points `mokuro_text.set_particles_dir()` here to exercise the
fallback path where the built-in `PARTICLE_DEFAULTS` are used. (This file is
only here so the otherwise-empty directory is tracked by git; the particle
loader ignores everything except a file named `particles.txt`.)
