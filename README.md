A subset of the Tint sources extracted from the Dawn repository at:

https://dawn.googlesource.com/dawn

This is specifically for the Sokol shader compiler (https://github.com/floooh/sokol-tools)
and only contains SPIRV reading and WGSL writing features.

To update to the latest Dawn version (needs bash, git and network access):

```
./release.sh
```

This replaces `src/`, `include/`, `dawn.ref` (the Dawn commit) and
`cc_sources.txt` (the .cc files to compile). See `./release.sh --help`
for options.
