app [main!] { roc: "0.1.0-RC2", pf: platform "../../platform/main.roc" }

import pf.Stdout

main! : List(Str) => Try({}, [Exit(I32), StdoutErr(Str)])
main! = |_args| {
	Stdout.line!("This example exits with a non-zero exit code")?
	Err(Exit(23))
}
