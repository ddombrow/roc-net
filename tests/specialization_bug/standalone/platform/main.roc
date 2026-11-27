## A minimal platform for reproducing a Roc 0.1.0-RC2 miscompile, sharing no
## code with roc-net: a host that stores a boxed closure and hands it back.
platform ""
	requires {
		main! : {} => Try({}, [Exit(I32), ..])
	}
	exposes [IOErr, Net, Out, Task]
	packages { roc: "0.1.0-RC2" }
	provides { "roc_main": main_for_host! }
	hosted {
		"roc_listen": Host.listen!,
		"roc_accept": Host.accept!,
		"roc_socket_write": Host.socket_write!,
		"roc_line": Host.line!,
		"roc_always_false": Host.always_false!,
		"roc_stash": Host.stash!,
		"roc_fetch": Host.fetch!,
	}
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", "libunwind.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64musl: { inputs: ["rcrt1.o", "libhost.a", "libunwind.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
	}

import Host
import Net
import IOErr
import Out
import Task

main_for_host! : {} => I32
main_for_host! = |{}|
	match main!({}) {
		Ok({}) => 0
		Err(Exit(code)) => code
		Err(other) => {
			Host.line!("main! failed: ${Str.inspect(other)}")
			1
		}
	}
