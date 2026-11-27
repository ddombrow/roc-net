app [main!] { roc: "0.1.0-RC2", pf: platform "../../platform/main.roc" }

# A miscompile in Roc 0.1.0-RC2's default build (`--opt=speed`, which uses
# lambda-set specialization): a successful write's `Ok({})` comes back from
# `Task.join!` as `Err(_)`. See README.md beside this file.
#
# Exits with 1 and prints "BUG" when the miscompile happens, 0 otherwise.

import pf.Stdout
import pf.Task
import pf.Tcp

main! = |args| {
	if List.len(args) > 5 {
		# Never runs: helper! only has to be compiled.
		helper!(Tcp.listen!("127.0.0.1:0")?)?
	}
	listener = Tcp.listen!("127.0.0.1:0")?
	address = listener.local_addr!()?
	handle = Task.spawn!(|| {
		conn = listener.accept!()?
		# A successful write: Ok({}) : Try({}, [TcpErr(IOErr)])
		Ok(conn.write!([104, 105]))
	})?
	_ = Tcp.connect!(address)?
	match handle.join!()? {
		Ok({}) => Stdout.line!("ok")
		Err(_) => {
			Stdout.line!("BUG: the task returned Ok(Ok({})), join! gave Ok(Err(_))")?
			Err(Exit(1))
		}
	}
}

# Unannotated, so generic over the listener type. Its task's last
# expression is a write!, of type Try({}, [TcpErr(IOErr)]).
helper! = |listener| {
	_ = Task.spawn!(|| {
		conn = listener.accept!()?
		conn.write!([120])
	})?
	Ok({})
}
