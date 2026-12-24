verify loads modules through Lmod's python output, and the builders and inuse tests start their children in Zig.
The Lmod double decodes Lua string escapes in a module file, then writes each name, value, module path and module name with Lua `%q` encoding.
Lean 4 and Temporal Logic of Actions checks cover that load, those children and that encoding.
