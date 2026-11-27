import IOErr

Host := [].{
	## A host-side handle for a pretend socket.
	Socket :: U64

	## A pretend listener; always succeeds.
	listen! : {} => Try(Socket, IOErr)

	## A pretend connection from `listener`; always succeeds.
	accept! : Socket => Try(Socket, IOErr)

	## Pretend to write `bytes` to a socket; always succeeds.
	socket_write! : Socket, List(U8) => Try({}, IOErr)

	## Print a line to stdout.
	line! : Str => {}

	## False, but the compiler can't know that.
	always_false! : {} => Bool

	## Keep a boxed closure; returns an id for `fetch!`.
	stash! : Box(() -> a) => U64

	## The boxed closure stashed under `id` (another reference to it).
	fetch! : U64 => Box(() -> a)
}
