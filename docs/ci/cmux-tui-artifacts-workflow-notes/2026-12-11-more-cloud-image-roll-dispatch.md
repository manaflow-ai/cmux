The Cloud VM image roll (cloud-vm-image-roll.yml) for this build, as soon as the immutable,
attested commit manifests are published and checked above. It no longer waits for verify-publish's
read-back (about a minute) and a job start of its own: the bake reads the same manifest from
files.cmux.com and installs each pinned binary only if its sha256 and size match
(web/scripts/cmux-vm-image/lock.ts programInstallCommand), and a red read-back still fails the run.
A failed dispatch leaves publish green: request-image-roll then asks once verify-publish passes.
