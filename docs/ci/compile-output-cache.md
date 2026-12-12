# Optional compile-output adapter

`CMUX_COMPILE_CACHE_HELPER` opts the three Release compile entry points into a locally installed adapter. The repository variable of the same name is forwarded by the golden, nightly and PR compile workflows; the detached PR fleet job forwards it with the existing client `--env` option. The managed input manifest paths `CMUX_COMPILE_CACHE_TOOLCHAIN_MANIFEST` and `CMUX_COMPILE_CACHE_ENVIRONMENT_MANIFEST` are forwarded with the helper, including the nightly web-bundle and remote-daemon producer steps. These values are paths to runner-managed input descriptions; the installed adapter defines their validation and completeness contract. An unset, relative, missing or nonexecutable helper preserves the ordinary producer. The scripts never download or evaluate adapter code.

The shared `scripts/ci/lib/compile-output-cache.sh` wrapper invokes:

```text
/absolute/installed/helper restore|publish --protocol 1 \
  --recipe next-pr|root-golden|root-nightly --source-root ROOT \
  --output-dir PRODUCTS --required-output RELATIVE_PATH --state-file TICKET \
  -- ORIGINAL_PRODUCER_ARGV...
```

These are literal argument vectors, never shell expressions. The working directory and inherited environment are the producer's. `PRODUCTS` is the selected DerivedData configuration's `Build/Products` directory. Root builds require `cmux.app`; the package compile accepts a nonempty products directory (`.`), because `CmuxNextApp` is a library whose product shape depends on its existing link settings. The adapter must validate its complete expected products independently.

Restore must verify the entire input identity and stored bytes before atomically installing products. A missing or corrupt entry must leave existing incremental products intact and return nonzero. A successful restore returns zero only for a recorded successful producer and complete compatible products. Before restore the wrapper records the output directory entry's identity and metadata (and its target when it is a symlink). After any result that is not a valid hit, fallback requires this observation to remain unchanged. A timeout or nonzero status can occur after atomic installation; changed, replaced or newly installed products instead return status 70 without running a producer into them. Unchanged preexisting incremental products still permit the ordinary producer. This constant-size directory observation detects ambiguous installation, not arbitrary nested content changes; the adapter remains responsible for leaving products untouched on a miss. Archive extraction, link validation, provenance and cache trust belong to the installed adapter; the public wrapper performs no extraction and does not interpret cached bytes as executable adapter code.

The wrapper creates one private temporary state file before restore and removes it at exit. Restore captures the original identity there, even on a miss. Publish must revalidate that the source, toolchain, recipe, generated inputs, environment and embedded metadata still match that initial identity; it must reject changed inputs rather than compute a new publication key. Publish runs only after producer success. A lookup miss with unchanged products runs the ordinary producer; any publication failure preserves its successful status. Each adapter invocation has a 120-second deadline plus five seconds to terminate; `CMUX_COMPILE_CACHE_TIMEOUT_SECONDS` accepts positive integers up to 999. Cancellation remains cancellation rather than a successful cache miss.

The adapter owns the complete key and storage policy. A source tree hash alone is insufficient: configuration, architectures, SDK/toolchain, command and recipe definitions, generated files, build environment and embedded commit/time metadata can change products. The three recipe names intentionally distinguish the current build definitions. This hook does not declare the package compile interchangeable with the root app, or the golden root recipe interchangeable with the nightly root recipe. Sharing those outputs requires an identical canonical recipe and metadata contract; merely aliasing names is unsafe. No real compiler savings are claimed by the shell fixture tests.

Nightly compile jobs and the first attempt of Changed test files use the checked-in CI scripts. Sync the adapter, its execution verifier, the compile callers and the input routes together from the published `ci-infra/stable` tree. Update `.github/ci-infra.manifest` with the same bytes. The CI copy guard checks those digests, and the changed adapter fixtures exercise the checked-in scripts on the first attempt.

## Exact execution protocol

An owning recipe can additionally set `CMUX_COMPILE_CACHE_EXECUTION_SPEC` to an absolute runner-managed JSON file and `CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS` to an explicit finite positive producer deadline. Without that specification, the wrapper uses protocol 1 above. The specification describes the complete execution environment, literal producer arguments and absolute working directory:

```json
{"schema":1,"cwd":"/managed/source","argv":["/managed/compiler","original","arguments"],"environment":{"PATH":"/managed/bin:/usr/bin:/bin","SOURCE_DATE_EPOCH":"1796428800"}}
```

The adapter must require `cwd` to resolve to the keyed source root and `argv` to equal the original arguments after `--`. `environment` replaces the inherited environment for planning and compilation; it does not add to it. The owning recipe supplies every required value, including home/temp directories, developer tools, locale and language flags. Cache controls cannot be admitted into the producer environment. The adapter can additionally supply its keyed nonsecret `CMUX_COMPILE_EXECUTION_IDENTITY`. An exact environment does not sandbox filesystem access, discover all inputs, relocate paths or constrain tools that read wall-clock time directly.

The wrapper first negotiates `HELPER capabilities --protocol 2`, requiring JSON with integer `protocol: 2`, `operations: ["run"]` and `receipt: "execution-v1"`. Missing support runs the original producer. After successful negotiation, the wrapper allocates fresh empty regular ticket and receipt files in a private directory outside source/products and generates a fresh 32-character lowercase hexadecimal invocation ID. It invokes:

```text
HELPER run --protocol 2 --execution-spec SPEC --receipt-file RECEIPT \
  --invocation-id HEX32 --producer-timeout SECONDS --recipe RECIPE \
  --source-root ROOT --output-dir PRODUCTS --state-file TICKET \
  --required-output RELATIVE_PATH -- ORIGINAL_PRODUCER_ARGV...
```

The adapter must durably write an invocation-bound `started` receipt before attempting producer spawn, and a terminal receipt afterward. Each receipt contains integer `protocol: 2`, the matching `invocation_id`, and a `state`. Only `state: "unavailable"`, explicit boolean `producer_started: false`, and `exit_code: 125` with helper status 125 authorize the original producer fallback. An exit status alone never authorizes another producer: the producer itself can exit 125. Missing, malformed, stale, interrupted or inconsistent receipts fail without a retry (status 70; cancellation status 130/143 is preserved).

A `complete` receipt must have an integer `exit_code` matching the actual helper status. A producer result has `outcome: "producer"`, boolean `producer_started: true` and matching integer `producer_exit`. A hit has `outcome: "hit"`, boolean `producer_started: false`, `producer_exit: null`, exit zero, and complete required products. The installed adapter owns byte verification, durable receipt writes and its producer process-group deadline/cancellation. Cache errors after producer start preserve its status; they never authorize fallback. The wrapper cleans up only its own ticket/receipt files and empty temporary directory.

Capability negotiation retains the cache watchdog. The producer-owning `run` has no 120-second outer cache watchdog: its explicit producer deadline belongs to the adapter, whose cache phases have their own bounds. Protocol 2 does not make current caller recipes interchangeable or establish native product equivalence.
