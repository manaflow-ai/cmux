Another run or attempt of the same commit may have published its Linux
cmux-tui and cmux-tui-hook to cmux-tui/<sha>/ first (every publisher
builds them fat; cmux-machine-channel.yml's copy goes to
cmux-tui/<sha>/machine/ and never here). Upload those four write-once
first and keep whatever bytes the prefix ends up serving
(scripts/ci/cmux-machine-linux-bytes.sh), so the checksums and manifest
name them and every upload below is identical. A read that fails stops
here, before anything names the bytes.
