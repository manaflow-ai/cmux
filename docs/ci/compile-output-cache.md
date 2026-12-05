# Optional compile-output adapter

`CMUX_COMPILE_CACHE_HELPER` opts the three Release compile entry points into a locally installed adapter. The repository variable of the same name is forwarded by the golden, nightly and PR compile workflows; the detached PR fleet job forwards it with the existing client `--env` option. An unset, relative, missing or nonexecutable helper preserves the ordinary producer. The scripts never download or evaluate adapter code.

The shared `scripts/ci/lib/compile-output-cache.sh` wrapper invokes:

```text
/absolute/installed/helper restore|publish --protocol 1 \
  --recipe next-pr|root-golden|root-nightly --source-root ROOT \
  --output-dir PRODUCTS --required-output RELATIVE_PATH --state-file TICKET \
  -- ORIGINAL_PRODUCER_ARGV...
```

These are literal argument vectors, never shell expressions. The working directory and inherited environment are the producer's. `PRODUCTS` is the selected DerivedData configuration's `Build/Products` directory. Root builds require `cmux.app`; the package compile accepts a nonempty products directory (`.`), because `CmuxNextApp` is a library whose product shape depends on its existing link settings. The adapter must validate its complete expected products independently.

Restore must verify the entire input identity and stored bytes before atomically installing products. A missing or corrupt entry must leave existing incremental products intact and return nonzero. A successful restore returns zero only for a recorded successful producer and complete compatible products. A zero status without the required output is treated as a miss. Archive extraction, link validation, provenance and cache trust belong to the installed adapter; the public wrapper performs no extraction and does not interpret cached bytes as executable adapter code.

The wrapper creates one private temporary state file before restore and removes it at exit. Restore captures the original identity there, even on a miss. Publish must revalidate that the source, toolchain, recipe, generated inputs, environment and embedded metadata still match that initial identity; it must reject changed inputs rather than compute a new publication key. Publish runs only after producer success. Any lookup failure runs the ordinary producer; any publication failure preserves its successful status. Each adapter invocation has a 120-second deadline plus five seconds to terminate; `CMUX_COMPILE_CACHE_TIMEOUT_SECONDS` accepts positive integers up to 999. Cancellation remains cancellation rather than a successful cache miss.

The adapter owns the complete key and storage policy. A source tree hash alone is insufficient: configuration, architectures, SDK/toolchain, command and recipe definitions, generated files, build environment and embedded commit/time metadata can change products. The three recipe names intentionally distinguish the current build definitions. This hook does not declare the package compile interchangeable with the root app, or the golden root recipe interchangeable with the nightly root recipe. Sharing those outputs requires an identical canonical recipe and metadata contract; merely aliasing names is unsafe. No real compiler savings are claimed by the shell fixture tests.

The macOS native and macOS cross-target client producer also uses this protocol with recipe `client-tree` and required output `cmux-tui`. Its destination is an absent child of an owned temporary directory. The producer stages only its final executables and packed dSYMs, verifies the complete set, and exposes that directory after staging succeeds. A restore must include `cmux-tui`, `cmux-tui-hook`, `cmux-tui-host`, `cmux-holder`, `cmux-app-host`, `cmux-relay`, `chatmux-relay`, `acpmux-standalone`, its `acpmux` alias, and `cmux-launch-preread` when that crate exists. Packed debug information requires each executable's dSYM except the alias. The receiving script checks the complete set before copying it to the existing validation and packaging path; an incomplete hit runs the producer. Linux cross-target compilation retains its existing path.

The client workflow forwards `CMUX_COMPILE_CACHE_TOOLCHAIN_MANIFEST` and `CMUX_COMPILE_CACHE_ENVIRONMENT_MANIFEST` from repository variables. The adapter must verify their complete contents, include every producer input and embedded metadata value in its identity, and refuse a hit if either manifest is unavailable. `CMUX_CLIENT_CACHE_OUTPUT_DIR` is the producer's temporary staging destination; it does not change the compiled products and must not create a different action identity for every temporary directory.
