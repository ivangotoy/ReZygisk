# ReZygisk v1.0.0 (863-4d5453a-release)-ci17

Changes since v1.0.0-839-293a314-release-ci16:
```
- module-ci.sh: hold the version and source note of the zip against the commit
- WebUI: never open an outside page beside ksu
- zygiskd: take an APatch row by its full uid
- module-ci.sh: close the runner's command files to the build user
- loader: detach a vanished file's fd with /dev/null, not close()
- Correct help and comments the code no longer matches
- tests: count every skipped case, and skip prop_get without bash
- module.prop: updateJson names this repository's update.json
- module-ci: redo the update.json commit when main moved before its push
- loader: close leaked fds under their owner's fdsan tag
- Merge remote-tracking branch 'upstream/main'
- The release job really ends what the build left running
- ci: release on the runner without the shared Gradle cache
- module-ci.sh: prop_get reads to the end so sed cannot die of SIGPIPE
- module-ci.sh: read the build description without a pipe reader that quits early
- module-ci: stop calling the script identical in every module repo
- tests: run the no-CHANGES_FILE release case on a conf without the key
- tests: check that the RemoveModule answer goes out before the monitor list
```
