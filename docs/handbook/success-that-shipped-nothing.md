# A success that shipped nothing

**What a person sees:** a nightly run is green, so the nightly reads as shipped. The feed has not moved.

**The shape:** a workflow run's conclusion comes from the jobs that ran. Skipped jobs count as neither pass nor fail. So
when a gate job decides not to build, every build and publish job is skipped and the run still ends `success`. Any
reader that takes the run's conclusion as "the nightly is fine" reads these no-ops as green.

The rule: a run counts as green for shipping only when its own publish job (`publish-nightly`) succeeded, or, for a
"did it build" check, a build job succeeded. A success where none did is a **no-op**, shown with its reason. The feed
(the appcast's newest item) stays the record of what shipped. A run's conclusion is never that record.
