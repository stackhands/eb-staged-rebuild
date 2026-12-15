`run --prepare-arg ARG`, repeatable, passes arguments to the preparation
program before the context path. The journal records them, so a resumed
run calls the program with the same argv.
