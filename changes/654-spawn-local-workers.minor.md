- **Tasks in local and `control` runs can use `parallelize`**: the dista workers are the binary started
  again, not forked, so code in `main` before `morca_main` runs in each, and `mojo run` is refused. (#654)
