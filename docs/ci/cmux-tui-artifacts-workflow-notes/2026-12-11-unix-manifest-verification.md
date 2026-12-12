The first pass's last gate before publish-tree, read from this job's
own copy: the bytes it uploaded, or the earlier publication it kept
(Upload to R2 reads that one from R2 into the same directories). Each
manifest's provenance, required artifacts and digests are checked as
the read-back below checks them, in seconds. The read-back through
files.cmux.com took 143 s of every push's path to its tree
(run 40921878495) and adds nothing publish-tree needs: the attestation
ran before the upload, each prefix's manifest.json was written last,
and publish-tree checks every companion it takes against that
manifest. So in this pass it runs in verify-publish, beside the tree.
