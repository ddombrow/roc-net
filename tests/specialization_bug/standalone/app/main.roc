app [main!] { roc: "0.1.0-RC2", pf: platform "../platform/main.roc" }

import pf.Net
import pf.Out
import pf.Task

main! = |{}| {
	if Out.always_false!({}) {
		# Never runs: helper! only has to be compiled.
		helper!(Net.listen!({})?)?
	}
	listener = Net.listen!({})?
	conn = listener.accept!()?
	handle = Task.spawn!(|| Ok(conn.write!([104, 105])))?
	match handle.join!()? {
		Ok({}) => {
			Out.line!("ok")
			Ok({})
		}
		Err(_) => {
			Out.line!("BUG: the task returned Ok(Ok({})), join! gave Ok(Err(_))")
			Err(Exit(1))
		}
	}
}

# Unannotated, so generic over the listener type. Its task's last
# expression is a write!.
helper! = |listener| {
	_ = Task.spawn!(|| {
		conn = listener.accept!()?
		conn.write!([120])
	})?
	Ok({})
}
